package server

import (
	"errors"
	"log"
	"strconv"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/e2e"
	"sendcopy-backend/internal/store"
)

func (s *Server) registerGroupHandlers(sock *socket.Socket, sid string) {
	s.handle(sock, sid, "group-read", "groupRead", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		hash, ok := groupHash(p)
		from, isNumber := toSafeInt(p["from"])
		if !ok || !isNumber || from < 0 {
			ackFail(ack, "invalid", "Invalid group")
			return
		}
		page, err := s.store.ReadGroup(hash, d.Key, uint64(from))
		if err != nil {
			ackStorage(ack, err)
			return
		}
		if page == nil {
			ackFail(ack, "unknown_group", "The relay does not know this device in this group")
			return
		}
		records := make([]string, len(page.Records))
		for i, record := range page.Records {
			records[i] = b64(record)
		}
		answer := map[string]any{"success": true, "records": records, "length": page.Length}
		if page.IsMember {
			answer["pairingCode"] = page.Code
		}
		ackResponse(ack, answer)
		s.takesPart(d, page.Joined)
	})

	// Everybody may bring records, because only their signatures count. So the
	// members can also bring back what the relay has lost.
	s.handle(sock, sid, "group-append", "groupAppend", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		hash, ok := groupHash(p)
		from, isNumber := toSafeInt(p["from"])
		raw, isList := p["records"].([]any)
		if !ok || !isNumber || from < 0 || !isList || len(raw) == 0 || len(raw) > config.GroupUploadRecords {
			ackFail(ack, "invalid", "Invalid records")
			return
		}
		records := make([][]byte, len(raw))
		for i := range raw {
			if records[i], ok = getBytes(map[string]any{"record": raw[i]}, "record", 1024); !ok {
				ackFail(ack, "invalid", "Invalid records")
				return
			}
		}
		before := s.membersOf(hash)
		var wait int64
		result, err := s.store.AppendRecords(hash, d.Key, uint64(from), records, func(group int64) bool {
			limited := s.adds.Check(strconv.FormatInt(group, 10))
			if group == 0 {
				limited = s.rate.CheckSocketRateLimit(sid, "groupCreate")
			}
			wait = limited.RetryAfterMs
			return limited.Allowed
		})
		if result != nil && result.Added > 0 {
			log.Printf("[%s] Device %s changed group %d", isoNow(), d.DeviceID, result.ID)
			s.groupChanged(hash, before)
		}
		if result != nil {
			s.takesPart(d, result.Joined)
		}
		switch {
		case errors.Is(err, e2e.ErrConflict):
			ackFail(ack, "conflict", "The group has changed meanwhile")
		case errors.Is(err, e2e.ErrRule), errors.Is(err, e2e.ErrMalformed):
			ackFail(ack, "log_rule", "This change of the group is not allowed")
		case errors.Is(err, store.ErrTooManyAdds):
			ackRetry(ack, "rate_limited", "Too many devices were added to this group. Please wait.", wait)
		case err != nil:
			ackStorage(ack, err)
		case result.IsMember:
			ackResponse(ack, map[string]any{"success": true, "pairingCode": result.Code})
		default:
			ackSuccess(ack)
		}
	})
}

// takesPart tells everybody concerned that a device is active in another group
// than before: the new group, the old one and the device itself.
func (s *Server) takesPart(d *authenticatedDevice, joined *store.Joined) {
	if joined == nil {
		return
	}
	s.peersChanged(d.DeviceID)
	for _, mate := range joined.Left {
		s.emitToDevice(mate, "peers-changed", map[string]any{})
	}
	s.emitToDevice(d.DeviceID, "peers-changed", map[string]any{})
	s.meetRequestsHint(d.DeviceID)
	s.sweepV2()
}

func groupHash(p map[string]any) (e2e.Hash, bool) {
	b, ok := getBytes(p, "groupId", 32)
	if !ok || len(b) != 32 {
		return e2e.Hash{}, false
	}
	return e2e.Hash(b), true
}

func (s *Server) membersOf(hash e2e.Hash) []string {
	members, err := s.store.MembersOf(hash)
	if err != nil {
		log.Printf("[%s] Failed to read a group: %v", isoNow(), err)
	}
	return members
}

// groupChanged tells everybody who takes part to read the log again. Who is no
// member any more loses its open transfers. A new member reads by itself.
func (s *Server) groupChanged(hash e2e.Hash, before []string) {
	told := map[string]bool{}
	for _, device := range append(before, s.membersOf(hash)...) {
		if !told[device] {
			told[device] = true
			s.emitToDevice(device, "group-changed", map[string]any{"groupId": b64(hash[:])})
			s.emitToDevice(device, "peers-changed", map[string]any{})
		}
	}
	s.sweepV2()
}
