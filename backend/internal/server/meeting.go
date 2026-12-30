package server

import (
	"log"
	"slices"
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/pairing"
	"sendcopy-backend/internal/redact"
)

// meeting carries the messages of two devices that learn each other's key. The
// relay finds the host by the code and only forwards what the two say. All of
// it is in memory: a meeting ends with the connection of either device.
type meeting struct {
	id, purpose, code string
	guest             string
	group             int64  // whose members may answer, or 0
	to                string // the only device that may answer, or ""
	asked             string // the first message of the guest
	host              string // who has answered
	expires           time.Time
}

func (m *meeting) other(device string) string {
	switch device {
	case m.guest:
		return m.host
	case m.host:
		return m.guest
	}
	return ""
}

// waits reports whether this device could answer the guest now. A member that
// was removed since the request cannot.
func (s *Server) waits(m *meeting, device string) bool {
	return m.host == "" && time.Now().Before(m.expires) && slices.Contains(s.hosts(m), device)
}

func (s *Server) hosts(m *meeting) []string {
	if m.group == 0 {
		return []string{m.to}
	}
	members, err := s.store.GroupMembers(m.group)
	if err != nil {
		log.Printf("[%s] Failed to read a group: %v", isoNow(), err)
	}
	return slices.DeleteFunc(members, func(id string) bool { return m.to != "" && id != m.to })
}

func (s *Server) meetRequestsHint(device string) {
	s.emitToDevice(device, "meet-requests-changed", map[string]any{})
}

func (s *Server) meetRequestsChanged(m *meeting) {
	for _, host := range s.hosts(m) {
		s.meetRequestsHint(host)
	}
}

// endMeeting forgets a meeting and tells everybody except the one who knows.
func (s *Server) endMeeting(m *meeting, except, reason string) {
	delete(s.meetings, m.id)
	for _, device := range []string{m.guest, m.host} {
		if device != "" && device != except {
			s.emitToDevice(device, "meet-ended", map[string]any{"meetingId": m.id, "reason": reason})
		}
	}
	if m.host == "" {
		s.meetRequestsChanged(m)
	}
}

func (s *Server) endMeetingsOf(device string) {
	for _, m := range s.meetings {
		if m.guest == device || m.host == device {
			s.endMeeting(m, device, "offline")
		}
	}
}

func (s *Server) sweepMeetings() {
	for _, m := range s.meetings {
		if time.Now().After(m.expires) {
			s.endMeeting(m, "", "timeout")
		}
	}
}

func (s *Server) registerMeetingHandlers(sock *socket.Socket, sid string) {
	s.handle(sock, sid, "create-one-time-code", "createCode", func(_ map[string]any, ack socket.Ack, d *authenticatedDevice) {
		code, expires, err := s.store.CreateOneTimeCode(d.DeviceID)
		if err != nil {
			ackStorage(ack, err)
			return
		}
		ackResponse(ack, map[string]any{"success": true, "code": code, "expiresAt": expires, "validitySeconds": int(config.OneTimeTransferValidity.Seconds())})
	})

	// A guest wants to meet the device behind a code. A code of four words leads
	// to every member of the group, or with a QR code only to the one that shows
	// it. A one-time code leads to its creator and is used up by this.
	s.handle(sock, sid, "meet-ask", "meetAsk", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		id, validID := getBytes(p, "meetingId", 16)
		asked, validMessage := getBytes(p, "message", config.MaxMeetingMessage)
		code, _ := getString(p, "code")
		purpose, _ := getString(p, "purpose")
		if !validID || len(id) != 16 || !validMessage {
			ackFail(ack, "invalid", "Invalid request")
			return
		}
		m := &meeting{id: b64(id), purpose: purpose, code: code, guest: d.DeviceID, asked: b64(asked)}
		if old := s.meetings[m.id]; old != nil && old.guest != d.DeviceID {
			ackFail(ack, "invalid", "Invalid request")
			return
		}
		s.endMeetingsOf(d.DeviceID)
		var ok bool
		switch purpose {
		case "join":
			host, _ := getString(p, "hostId")
			ok = s.findGroup(ack, m, host)
		case "transfer":
			ok = s.claimCode(ack, m, d, sock)
		default:
			ackFail(ack, "invalid", "Invalid request")
		}
		if !ok {
			return
		}
		s.meetings[m.id] = m
		ackSuccess(ack)
		s.meetRequestsChanged(m)
	})

	s.handle(sock, sid, "get-meet-requests", "meetRequests", func(_ map[string]any, ack socket.Ack, d *authenticatedDevice) {
		waiting := []*meeting{}
		for _, m := range s.meetings {
			if s.waits(m, d.DeviceID) {
				waiting = append(waiting, m)
			}
		}
		// The newest ones first, because the older ones may know only old words.
		slices.SortFunc(waiting, func(a, b *meeting) int { return b.expires.Compare(a.expires) })
		requests := []any{}
		for _, m := range waiting[:min(len(waiting), config.MaxListedRequests)] {
			requests = append(requests, map[string]any{
				"meetingId": m.id, "purpose": m.purpose, "code": m.code, "message": m.asked, "expiresAt": m.expires.UnixMilli(),
			})
		}
		ackResponse(ack, map[string]any{"success": true, "requests": requests})
	})

	// The first answer decides who the host is.
	s.handle(sock, sid, "meet-answer", "meetMessage", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		m, message, ok := s.meetingMessage(p, ack)
		if !ok {
			return
		}
		if !s.waits(m, d.DeviceID) {
			ackFail(ack, "answered", "Another device has answered this request already")
			return
		}
		m.host, m.expires = d.DeviceID, time.Now().Add(s.meetingTimeout)
		ackSuccess(ack)
		s.emitToDevice(m.guest, "meet-message", map[string]any{"meetingId": m.id, "message": message})
		s.meetRequestsChanged(m)
	})

	s.handle(sock, sid, "meet-message", "meetMessage", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		m, message, ok := s.meetingMessage(p, ack)
		if !ok {
			return
		}
		if other := m.other(d.DeviceID); other == "" || !s.emitToDevice(other, "meet-message", map[string]any{"meetingId": m.id, "message": message}) {
			ackFail(ack, "unavailable", "The other device is not there any more")
			return
		}
		ackSuccess(ack)
	})

	// Either device ends the meeting, or a possible host declines the request.
	s.handle(sock, sid, "meet-end", "meetMessage", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		id, _ := getString(p, "meetingId")
		if m := s.meetings[id]; m != nil {
			if s.waits(m, d.DeviceID) {
				s.endMeeting(m, "", "declined")
			} else if d.DeviceID == m.guest || d.DeviceID == m.host {
				s.endMeeting(m, d.DeviceID, "cancelled")
			}
		}
		// It is over in any case, which is what the device wants.
		ackSuccess(ack)
	})
}

func (s *Server) meetingMessage(p map[string]any, ack socket.Ack) (*meeting, string, bool) {
	id, _ := getString(p, "meetingId")
	message, ok := getBytes(p, "message", config.MaxMeetingMessage)
	if !ok {
		ackFail(ack, "invalid", "Invalid message")
		return nil, "", false
	}
	m := s.meetings[id]
	if m == nil || time.Now().After(m.expires) {
		ackFail(ack, "unavailable", "This request is over")
		return nil, "", false
	}
	return m, b64(message), true
}

func (s *Server) findGroup(ack socket.Ack, m *meeting, host string) bool {
	if !pairing.ValidatePairingCode(m.code) {
		ackFail(ack, "invalid", "Invalid code")
		return false
	}
	group, err := s.store.GroupByCode(m.code)
	if err != nil {
		ackStorage(ack, err)
		return false
	}
	var members []string
	if group != nil {
		if members, err = s.store.GroupMembers(group.ID); err != nil {
			ackStorage(ack, err)
			return false
		}
	}
	if len(members) == 0 {
		ackFail(ack, "unknown_code", "There is no group with this code")
		return false
	}
	m.group, m.to = group.ID, host
	if host != "" {
		m.expires = time.Now().Add(s.meetingTimeout)
		if !slices.Contains(members, host) || s.online[host] == nil {
			ackFail(ack, "unavailable", "The device that showed the code is not connected")
			return false
		}
	} else {
		m.expires = time.Now().Add(config.JoinRequestValidity)
	}
	// Those who know only the words from before a removal take no place.
	waiting, most := 0, config.MaxJoinRequestsPerGroup
	if host != "" {
		most = config.MaxQRRequestsPerDevice
	}
	for _, other := range s.meetings {
		if other.host == "" && other.to == m.to && other.code == m.code {
			waiting++
		}
	}
	if waiting >= most {
		ackFail(ack, "busy", "Too many devices wait for this group. Try again later.")
		return false
	}
	log.Printf("[%s] Device %s asks to join group %s", isoNow(), m.guest, redact.Code(m.code))
	return true
}

func (s *Server) claimCode(ack socket.Ack, m *meeting, d *authenticatedDevice, sock *socket.Socket) bool {
	if rc := s.rate.CheckSocketRateLimit(d.SID, "claimCode"); !rc.Allowed {
		ackRateLimited(ack, rc)
		return false
	}
	if rc := s.rate.CheckClaimIdentityRateLimit(clientIPFromSocket(sock), d.DeviceID); !rc.Allowed {
		ackRateLimited(ack, rc)
		return false
	}
	if rc := s.rate.CheckGlobalClaimBudget(); !rc.Allowed {
		ackRateLimited(ack, rc)
		return false
	}
	if len(m.code) != config.OneTimeTransferCodeLength {
		ackFail(ack, "invalid", "Invalid code")
		return false
	}
	code, err := s.store.ReadyOneTimeCode(m.code)
	if err != nil {
		ackStorage(ack, err)
		return false
	}
	if code == nil || code.Creator == d.DeviceID {
		s.rate.RecordGlobalClaimFailure()
		ackFail(ack, "unknown_code", "This code does not exist or is over")
		return false
	}
	if s.online[code.Creator] == nil {
		ackFail(ack, "sender_offline", "Sender is offline. Ask them to open SendCopy and try again.")
		return false
	}
	claimed, err := s.store.ClaimOneTimeCode(code.ID, d.DeviceID)
	if err != nil {
		ackStorage(ack, err)
		return false
	}
	if !claimed {
		ackFail(ack, "unknown_code", "This code does not exist or is over")
		return false
	}
	m.to, m.expires = code.Creator, time.Now().Add(s.meetingTimeout)
	return true
}
