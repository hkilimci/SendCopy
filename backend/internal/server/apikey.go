package server

import (
	"log"

	"github.com/zishang520/socket.io/v2/socket"
)

func (s *Server) registerAPIKeyHandlers(sock *socket.Socket, sid string) {
	s.onEvent(sock, "generate-api-key", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "generateApiKey")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for generate-api-key from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		pairingCode, _, ok := s.currentGroupMembershipLocked(sid)
		if !ok {
			ackError(ack, "Device not paired")
			return
		}
		device := s.getAuthenticatedDevice(sid)
		name, _ := getString(payload, "name")
		if name == "" {
			name = "MCP"
		}
		if len(name) > 255 {
			ackError(ack, "The name is too long")
			return
		}

		existingKeys, err := s.store.GetApiKeysByDevice(device.DeviceID)
		if err != nil {
			log.Printf("[%s] Failed to generate API key: %v", timestamp, err)
			ackError(ack, "Failed to generate API key")
			return
		}
		for _, existing := range existingKeys {
			if _, err := s.store.DeleteApiKey(existing.ID, device.DeviceID); err != nil {
				log.Printf("[%s] Failed to generate API key: %v", timestamp, err)
				ackError(ack, "Failed to generate API key")
				return
			}
		}

		result, err := s.store.CreateApiKey(device.DeviceID, pairingCode, name)
		if err != nil {
			log.Printf("[%s] Failed to generate API key: %v", timestamp, err)
			ackError(ack, "Failed to generate API key")
			return
		}
		log.Printf("[%s] API key '%s' generated for device %s", timestamp, result.Name, device.DeviceName)
		ackResponse(ack, map[string]any{
			"success": true,
			"apiKey":  result.Key,
			"name":    result.Name,
		})
	})

	s.onEvent(sock, "has-api-key", func(args []any) {
		_, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "listApiKeys")
		if !rateCheck.Allowed {
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)
		keys, err := s.store.GetApiKeysByDevice(device.DeviceID)
		if err != nil {
			log.Printf("[%s] Failed to check API key: %v", timestamp, err)
			ackError(ack, "Failed to check API key")
			return
		}
		ackResponse(ack, map[string]any{
			"success":   true,
			"hasApiKey": len(keys) > 0,
		})
	})

	s.onEvent(sock, "revoke-api-key", func(args []any) {
		_, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "deleteApiKey")
		if !rateCheck.Allowed {
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)
		keys, err := s.store.GetApiKeysByDevice(device.DeviceID)
		if err != nil {
			log.Printf("[%s] Failed to revoke API key: %v", timestamp, err)
			ackError(ack, "Failed to revoke API key")
			return
		}
		for _, key := range keys {
			if _, err := s.store.DeleteApiKey(key.ID, device.DeviceID); err != nil {
				log.Printf("[%s] Failed to revoke API key: %v", timestamp, err)
				ackError(ack, "Failed to revoke API key")
				return
			}
		}
		ackSuccess(ack)
	})
}
