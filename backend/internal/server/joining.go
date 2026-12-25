package server

import (
	"log"
	"strings"
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/redact"
	"sendcopy-backend/internal/store"
)

// joinRequestsChanged tells the members of a group to read its join requests
// again. The event carries no data: a member that misses it reads the list
// after reconnecting. The caller must hold s.mu.
func (s *Server) joinRequestsChanged(code string) {
	s.emitToGroupLocked(code, "", "join-requests-changed", map[string]any{})
}

// requestJoin saves the wish of a device to enter a group and asks the members.
// The device repeats pair-device when it hears that a member approved it.
func (s *Server) requestJoin(ack socket.Ack, device *authenticatedDevice, code, name, platform string) {
	previous, err := s.store.JoinState(code, device.DeviceID)
	if err == nil && previous == "none" {
		var other string
		if other, err = s.store.EndJoin(device.DeviceID); err == nil && other != "" {
			s.joinRequestsChanged(other)
		}
	}
	if err != nil {
		log.Printf("[%s] Failed to read join request: %v", isoNow(), err)
		ackError(ack, "Failed to pair device")
		return
	}
	saved, err := s.store.RequestJoin(code, store.JoinRequest{
		DeviceID: device.DeviceID, DeviceName: name, Platform: platform, Fingerprint: device.Fingerprint,
	}, time.Now().Add(config.JoinRequestValidity), config.MaxJoinRequestsPerGroup)
	if err != nil {
		log.Printf("[%s] Failed to save join request: %v", isoNow(), err)
		ackError(ack, "Failed to pair device")
		return
	}
	if !saved {
		ackFail(ack, "busy", "Too many devices wait for this group. Try again later.")
		return
	}
	log.Printf("[%s] Device %s asks to join group %s", isoNow(), device.DeviceID, redact.Code(code))
	ackFail(ack, "approval_required", "Accept this device on any device of the group.")
	s.joinRequestsChanged(code)
}

func (s *Server) registerJoinHandlers(sock *socket.Socket, sid string) {
	handle := func(event, limit string, fn func(map[string]any, socket.Ack, *authenticatedDevice)) {
		s.onEvent(sock, event, func(args []any) {
			payload, ack := splitArgs(args)
			if rc := s.rate.CheckSocketRateLimit(sid, limit); !rc.Allowed {
				ackRateLimited(ack, rc)
				return
			}
			device := s.getAuthenticatedDevice(sid)
			if device == nil {
				ackFail(ack, "unauthenticated", "Authentication required")
				return
			}
			fn(payload, ack, device)
		})
	}

	handle("get-join-requests", "getJoinRequests", func(_ map[string]any, ack socket.Ack, _ *authenticatedDevice) {
		code, member, ok := s.currentGroupMembershipLocked(sid)
		if !ok || member == nil {
			ackError(ack, "Device not paired")
			return
		}
		requests, err := s.store.JoinRequests(code)
		if err != nil {
			ackFail(ack, "storage", "Failed to read join requests")
			return
		}
		ackResponse(ack, map[string]any{"success": true, "requests": requests})
	})

	handle("answer-join-request", "answerJoinRequest", func(payload map[string]any, ack socket.Ack, device *authenticatedDevice) {
		code, member, ok := s.currentGroupMembershipLocked(sid)
		if !ok || member == nil {
			ackError(ack, "Device not paired")
			return
		}
		target, _ := getString(payload, "deviceId")
		accept, valid := payload["accept"].(bool)
		if target == "" || !valid {
			ackFail(ack, "invalid", "Invalid answer")
			return
		}
		if accept {
			members, err := s.store.GetDevicesByGroup(code)
			if err != nil {
				ackFail(ack, "storage", "Failed to read group")
				return
			}
			limit := config.DeviceLimitsByType[config.DefaultSubscriptionType].GroupDevices
			if len(members) >= limit {
				ackError(ack, groupFullMessage())
				return
			}
			accepted, err := s.store.OpenApprovals(code)
			if err != nil {
				ackFail(ack, "storage", "Failed to read group")
				return
			}
			if len(members)+accepted >= limit {
				ackError(ack, "The last place belongs to a device that was already accepted. It has one hour to join.")
				return
			}
		}
		answered, err := s.store.AnswerJoin(code, target, accept, time.Now().Add(config.JoinRequestValidity))
		if err != nil {
			ackFail(ack, "storage", "Failed to answer")
			return
		}
		if !answered {
			ackFail(ack, "unavailable", "This device no longer waits for an answer.")
			return
		}
		log.Printf("[%s] Device %s answered the join request of %s in group %s: %t", isoNow(), device.DeviceID, target, redact.Code(code), accept)
		ackSuccess(ack)
		for other := range s.socketIDsForDeviceLocked(target) {
			s.emitTo(other, "join-answered", map[string]any{"pairingCode": code, "accepted": accept})
		}
		s.joinRequestsChanged(code)
	})

	handle("get-join-state", "getJoinState", func(payload map[string]any, ack socket.Ack, device *authenticatedDevice) {
		code, _ := getString(payload, "pairingCode")
		state, err := s.store.JoinState(strings.ToLower(code), device.DeviceID)
		if err != nil {
			ackFail(ack, "storage", "Failed to read join request")
			return
		}
		ackResponse(ack, map[string]any{"success": true, "state": state})
	})

	handle("cancel-join-request", "cancelJoinRequest", func(_ map[string]any, ack socket.Ack, device *authenticatedDevice) {
		code, err := s.store.EndJoin(device.DeviceID)
		if err != nil {
			ackFail(ack, "storage", "Failed to cancel")
			return
		}
		ackSuccess(ack)
		if code != "" {
			s.joinRequestsChanged(code)
		}
	})
}
