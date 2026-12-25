package server

import (
	"log"
	"strconv"
	"strings"
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/pairing"
	"sendcopy-backend/internal/redact"
	"sendcopy-backend/internal/store"
)

func (s *Server) registerPairingHandlers(sock *socket.Socket, sid string) {
	// With approval set, the group stays closed: every further device has to be
	// accepted by a member, and nobody has to open the group for it.
	s.onEvent(sock, "generate-pairing-code", func(args []any) {
		payload, ack := splitArgs(args)
		rateCheck := s.rate.CheckSocketRateLimit(sid, "generatePairingCode")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for generate-pairing-code from %s", isoNow(), sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}

		var code string
		attempts := 0
		maxAttempts := config.MaxCodeGenerationAttempts
		for {
			generated, err := pairing.GeneratePairingCode()
			if err != nil {
				log.Printf("[%s] Failed to generate pairing code: %v", isoNow(), err)
				ackError(ack, "Failed to generate unique code")
				return
			}
			code = generated
			attempts++
			group, err := s.store.GetGroup(code)
			if err != nil {
				log.Printf("[%s] Failed to check existing pairing code %s: %v", isoNow(), redact.Code(code), err)
				ackError(ack, "Failed to generate unique code")
				return
			}
			if group == nil || attempts >= maxAttempts {
				break
			}
		}
		if attempts >= maxAttempts {
			log.Printf("[%s] Failed to generate unique pairing code after %d attempts", isoNow(), maxAttempts)
			ackError(ack, "Failed to generate unique code")
			return
		}

		if _, err := s.store.CreateGroup(code); err != nil {
			log.Printf("[%s] Failed to create group %s: %v", isoNow(), redact.Code(code), err)
			ackError(ack, "Failed to generate unique code")
			return
		}
		log.Printf("[%s] Generated and created group with pairing code: %s", isoNow(), redact.Code(code))
		if getTruthy(payload, "approval") {
			ackResponse(ack, map[string]any{"success": true, "pairingCode": code})
			return
		}
		s.ackOpenGroup(ack, code)
	})

	s.onEvent(sock, "open-pairing", func(args []any) {
		_, ack := splitArgs(args)
		if rateCheck := s.rate.CheckSocketRateLimit(sid, "openPairing"); !rateCheck.Allowed {
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		code, member, ok := s.currentGroupMembershipLocked(sid)
		if !ok || member == nil {
			ackError(ack, "Device not paired")
			return
		}
		s.ackOpenGroup(ack, code)
	})

	s.onEvent(sock, "pair-device", func(args []any) {
		payload, ack := splitArgs(args)
		rateCheck := s.rate.CheckSocketRateLimit(sid, "pairDevice")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for pair-device from %s", isoNow(), sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			log.Printf("[%s] Unauthenticated pair-device attempt from %s", isoNow(), sid)
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}

		pairingCodeRaw, ok := getString(payload, "pairingCode")
		if !ok || pairingCodeRaw == "" {
			ackError(ack, "Invalid pairing code")
			return
		}
		deviceInfo, ok := getMap(payload, "deviceInfo")
		if !ok || deviceInfo == nil {
			ackError(ack, "Invalid device info")
			return
		}

		authDevice := s.getAuthenticatedDevice(sid)
		code := strings.ToLower(pairingCodeRaw)

		if !pairing.ValidatePairingCode(code) {
			log.Printf("[%s] Invalid pairing code format: %s", isoNow(), redact.Code(code))
			ackError(ack, "Invalid pairing code format")
			return
		}
		group, err := s.store.GetGroup(code)
		if err != nil {
			log.Printf("[%s] Group lookup failed: %v", isoNow(), err)
			ackError(ack, "Group not found. Please use a valid pairing code.")
			return
		}
		if group == nil {
			log.Printf("[%s] Attempted to join non-existent group: %s", isoNow(), redact.Code(code))
			ackError(ack, "Group not found. Please use a valid pairing code.")
			return
		}
		deviceName, _ := getString(deviceInfo, "deviceName")
		platform, _ := getString(deviceInfo, "platform")
		if !validDeviceInfo(deviceName, platform) {
			ackError(ack, "Invalid device info")
			return
		}
		admission, err := s.store.AdmitDevice(code, authDevice.DeviceID)
		if err != nil {
			log.Printf("[%s] Failed to check admission: %v", isoNow(), err)
			ackFail(ack, "storage", "Failed to pair device")
			return
		}
		if admission != store.AdmissionGranted {
			s.requestJoin(ack, authDevice, code, deviceName, platform)
			return
		}

		defer s.sweepV2()
		if oldCode := s.getPairingCode(sid); oldCode != "" && oldCode != code {
			// A stale socket must not remove a membership now owned by a
			// replacement connection.
			members, err := s.store.GetDevicesByGroup(oldCode)
			if err != nil {
				ackFail(ack, "storage", "Failed to read old group")
				return
			}
			for _, member := range members {
				if member.DeviceID == authDevice.DeviceID && member.SocketID != nil && *member.SocketID == sid {
					if _, err := s.store.RemoveDeviceByDeviceID(authDevice.DeviceID, oldCode); err != nil {
						ackFail(ack, "storage", "Failed to leave old group")
						return
					}
					break
				}
			}
			sock.Leave(socket.Room(oldCode))
			s.setPairingCode(sid, "")
			s.cancelClipboardOffersForSocketsLocked(map[string]bool{sid: true}, "Device switched groups")
		}
		// A device belongs to at most one group; drop stale memberships and
		// evict any other sockets of this device bound to old groups.
		if _, err := s.store.RemoveDeviceFromOtherGroups(authDevice.DeviceID, code); err != nil {
			log.Printf("[%s] Failed cleaning old group memberships: %v", isoNow(), err)
			ackFail(ack, "storage", "Failed to pair device")
			return
		}
		s.evictDeviceSocketsLocked(authDevice.DeviceID, sid, nil, "Device joined another group")

		existingDevices, err := s.store.GetDevicesByGroup(code)
		if err != nil {
			log.Printf("[%s] Failed reading group devices: %v", isoNow(), err)
			ackFail(ack, "storage", "Failed to pair device")
			return
		}
		subscriptionType := config.DefaultSubscriptionType
		deviceLimit := config.DeviceLimitsByType[subscriptionType].GroupDevices
		isExistingDevice := false
		for _, d := range existingDevices {
			if d.DeviceID == authDevice.DeviceID {
				isExistingDevice = true
				break
			}
		}
		if !isExistingDevice && len(existingDevices) >= deviceLimit {
			log.Printf("[%s] Device limit reached for group %s (%d/%d)", isoNow(), redact.Code(code), len(existingDevices), deviceLimit)
			ackError(ack, groupFullMessage())
			return
		}

		_, err = s.store.AddDevice(code, store.DeviceInfoInput{
			SocketID:    sid,
			DeviceID:    authDevice.DeviceID,
			DeviceName:  deviceName,
			Platform:    platform,
			PublicKey:   stringPtr(authDevice.PublicKey),
			Fingerprint: stringPtr(authDevice.Fingerprint),
		})
		if err != nil {
			log.Printf("[%s] Failed to pair device %s: %v", isoNow(), authDevice.DeviceID, err)
			if strings.Contains(err.Error(), "Public key mismatch") {
				ackError(ack, "Device identity mismatch")
			} else {
				ackFail(ack, "storage", "Failed to pair device")
			}
			return
		}
		sock.Join(socket.Room(code))
		s.setPairingCode(sid, code)
		// The device is in, so neither its request nor an earlier removal counts.
		if _, err := s.store.EndJoin(authDevice.DeviceID); err != nil {
			log.Printf("[%s] Failed to end join request: %v", isoNow(), err)
		}
		if err := s.store.ForgetRemoval(authDevice.DeviceID, code); err != nil {
			log.Printf("[%s] Failed to forget removal: %v", isoNow(), err)
		}

		log.Printf("[%s] Verified device '%s' (%s) paired as OWNED using code %s", isoNow(), deviceName, authDevice.Fingerprint, redact.Code(code))
		log.Printf("[%s] Broadcasting device list update to group %s", isoNow(), redact.Code(code))
		s.emitDevicesUpdatedForGroup(code)

		devices, _ := s.store.GetDevicesByGroup(code)
		sock.Emit("device-paired", map[string]any{
			"success":          true,
			"pairingCode":      code,
			"deviceCount":      len(devices),
			"verifiedDeviceId": authDevice.DeviceID,
		})
		ackResponse(ack, map[string]any{
			"success":          true,
			"pairingCode":      code,
			"deviceCount":      len(devices),
			"verifiedDeviceId": authDevice.DeviceID,
			"subscriptionType": subscriptionType,
		})
	})

	s.onEvent(sock, "leave-group", func(args []any) {
		_, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "leaveGroup")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for leave-group from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			log.Printf("[%s] Unauthenticated leave-group attempt from %s", timestamp, sid)
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		pairingCode, member, ok := s.currentGroupMembershipLocked(sid)
		if !ok || member == nil {
			log.Printf("[%s] Device not paired, cannot leave group", timestamp)
			ackError(ack, "Device not paired")
			return
		}

		authDevice := s.getAuthenticatedDevice(sid)
		members, err := s.store.GetDevicesByGroup(pairingCode)
		if err != nil {
			ackError(ack, "Failed to read group")
			return
		}
		requesterPresent := false
		for _, member := range members {
			if member.DeviceID == authDevice.DeviceID && member.SocketID != nil && *member.SocketID == sid {
				requesterPresent = true
				break
			}
		}
		if !requesterPresent {
			ackError(ack, "Device not paired")
			return
		}
		log.Printf("[%s] DEVICE LEAVING GROUP - Device: %s, Group: %s", timestamp, authDevice.DeviceName, redact.Code(pairingCode))

		removed, err := s.store.RemoveDeviceByDeviceID(authDevice.DeviceID, pairingCode)
		if err != nil {
			log.Printf("[%s] Remove device failed: %v", timestamp, err)
			ackError(ack, "Failed to leave group")
			return
		}
		if removed == nil {
			log.Printf("[%s] Device not found in database", timestamp)
			ackError(ack, "Device not found in group")
			return
		}

		sock.Leave(socket.Room(pairingCode))
		s.setPairingCode(sid, "")
		ackSuccess(ack)
		s.sweepV2()
		removedBy := map[string]any{
			"deviceId":   authDevice.DeviceID,
			"deviceName": authDevice.DeviceName,
		}
		s.evictDeviceSocketsLocked(authDevice.DeviceID, sid, removedBy, "Device left group")
		s.cancelClipboardOffersForSocketsLocked(s.socketIDsForDeviceLocked(authDevice.DeviceID), "Device left group")

		remaining, err := s.store.GetDevicesByGroup(pairingCode)
		if err != nil {
			log.Printf("[%s] Failed reading remaining group members: %v", timestamp, err)
			return
		}
		if len(remaining) == 0 {
			if _, err := s.store.DeleteGroup(pairingCode); err != nil {
				log.Printf("[%s] Failed deleting empty group %s: %v", timestamp, redact.Code(pairingCode), err)
			}
			log.Printf("[%s] Group %s deleted (last device left)", timestamp, redact.Code(pairingCode))
		} else {
			s.emitToGroupLocked(pairingCode, sid, "device-left", map[string]any{
				"leftDevice": map[string]any{
					"deviceId":   removed.DeviceID,
					"deviceName": removed.DeviceName,
					"platform":   removed.Platform,
				},
			})
			s.emitDevicesUpdatedForGroup(pairingCode)
			log.Printf("[%s] Notified %d remaining devices", timestamp, len(remaining))
		}
		log.Printf("[%s] Device successfully left group", timestamp)
	})

	s.onEvent(sock, "remove-device", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "removeDevice")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for remove-device from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			log.Printf("[%s] Unauthenticated remove-device attempt from %s", timestamp, sid)
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		pairingCode, member, ok := s.currentGroupMembershipLocked(sid)
		if !ok || member == nil {
			log.Printf("[%s] Device not paired, cannot remove device", timestamp)
			ackError(ack, "Device not paired")
			return
		}
		targetDeviceID, _ := getString(payload, "targetDeviceId")
		if targetDeviceID == "" {
			ackError(ack, "Target device ID required")
			return
		}

		authDevice := s.getAuthenticatedDevice(sid)
		if targetDeviceID == authDevice.DeviceID {
			ackError(ack, "Cannot remove yourself. Use leave group instead.")
			return
		}
		if member.SocketID == nil || *member.SocketID != sid {
			ackError(ack, "Device not paired")
			return
		}

		targetDevice, err := s.store.GetDeviceInGroup(targetDeviceID, pairingCode)
		if err != nil {
			ackError(ack, "Failed to remove device")
			return
		}
		if targetDevice == nil {
			ackError(ack, "Device not found in your group")
			return
		}

		log.Printf("[%s] REMOVING DEVICE FROM GROUP - Requester: %s, Target: %s, Group: %s", timestamp, authDevice.DeviceName, targetDevice.DeviceName, redact.Code(pairingCode))

		removed, err := s.store.RemoveDeviceByDeviceID(targetDeviceID, pairingCode)
		if err != nil {
			log.Printf("[%s] Failed to remove target device: %v", timestamp, err)
			ackError(ack, "Failed to remove device")
			return
		}
		if removed == nil {
			log.Printf("[%s] Target device not found in database", timestamp)
			ackError(ack, "Device not found in group")
			return
		}

		if err := s.store.RecordRemovedDevice(targetDeviceID, pairingCode); err != nil {
			log.Printf("[%s] Failed to record removed device %s: %v", timestamp, targetDeviceID, err)
		}
		// Membership is committed. Clear the removed socket's group state before
		// acknowledging, then send best-effort notifications after the ACK.
		var targetSock *socket.Socket
		if targetDevice.SocketID != nil && *targetDevice.SocketID != "" {
			targetSID := *targetDevice.SocketID
			if s.getPairingCode(targetSID) == pairingCode {
				s.setPairingCode(targetSID, "")
				targetSock = s.socketByID(targetSID)
				if targetSock != nil {
					targetSock.Leave(socket.Room(pairingCode))
				}
			}
		}
		s.evictDeviceSocketsLocked(targetDeviceID, "", nil, "Device was removed from group")

		s.sweepV2()
		// A requester already reconciles the removal by ACK/status. Do not
		// broadcast unsolicited device-left/updated events back to that socket
		// while it may be sending its next correlated command.
		ackSuccess(ack)
		log.Printf("[%s] Device '%s' removed from group by '%s'", timestamp, removed.DeviceName, authDevice.DeviceName)
		removedByID, removedByName := authDevice.DeviceID, authDevice.DeviceName
		go func() {
			defer func() {
				if r := recover(); r != nil {
					log.Printf("[%s] Removal notification failed: %v", isoNow(), r)
				}
			}()
			remaining, err := s.store.GetDevicesByGroup(pairingCode)
			if err != nil {
				return
			}
			for _, member := range remaining {
				if member.DeviceID == targetDeviceID {
					// The device was explicitly paired again; avoid stale removal notices.
					return
				}
			}
			if targetSock != nil {
				targetSock.Emit("device-removed", map[string]any{
					"pairingCode": pairingCode,
					"removedBy":   map[string]any{"deviceId": removedByID, "deviceName": removedByName},
				})
			}
			for _, member := range remaining {
				if member.SocketID == nil || *member.SocketID == "" || *member.SocketID == sid {
					continue
				}
				s.emitTo(*member.SocketID, "device-left", map[string]any{
					"leftDevice": map[string]any{"deviceId": removed.DeviceID, "deviceName": removed.DeviceName, "platform": removed.Platform},
				})
			}
			s.emitDevicesUpdatedForGroupExcept(pairingCode, true, sid)
		}()
	})

	// A lost ACK does not mean the mutation failed. This read-only query lets
	// callers reconcile it without repeating a potentially destructive removal.
	s.onEvent(sock, "remove-device-status", func(args []any) {
		payload, ack := splitArgs(args)
		if !s.rate.CheckSocketRateLimit(sid, "removeDeviceStatus").Allowed {
			ackError(ack, "Too many requests. Please wait.")
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		code, _ := getString(payload, "pairingCode")
		code = strings.ToLower(code)
		if code == "" || code != s.getPairingCode(sid) {
			ackError(ack, "Device not paired in requested group")
			return
		}
		auth := s.getAuthenticatedDevice(sid)
		targetID, _ := getString(payload, "targetDeviceId")
		if targetID == "" || targetID == auth.DeviceID {
			ackError(ack, "Invalid target device ID")
			return
		}
		devices, err := s.store.GetDevicesByGroup(code)
		if err != nil {
			ackError(ack, "Failed to read group membership")
			return
		}
		requesterPresent, targetPresent := false, false
		for _, device := range devices {
			if device.DeviceID == auth.DeviceID && device.SocketID != nil && *device.SocketID == sid {
				requesterPresent = true
			}
			if device.DeviceID == targetID {
				targetPresent = true
			}
		}
		if !requesterPresent {
			ackError(ack, "Device not paired")
			return
		}
		ackResponse(ack, map[string]any{"success": true, "removed": !targetPresent})
	})

	s.onEvent(sock, "update-device-info", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "updateDeviceInfo")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for update-device-info from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		deviceInfo, ok := getMap(payload, "deviceInfo")
		if !ok || deviceInfo == nil {
			ackError(ack, "Invalid device info")
			return
		}
		deviceName, _ := getString(deviceInfo, "deviceName")
		platform, _ := getString(deviceInfo, "platform")
		if !validDeviceInfo(deviceName, platform) {
			ackError(ack, "Invalid device info")
			return
		}
		// A device can have a new name without being in a group.
		device := s.getAuthenticatedDevice(sid)
		if _, err := s.store.RenameDevice(device.DeviceID, deviceName, platform); err != nil {
			log.Printf("[%s] Update device info failed: %v", timestamp, err)
			ackError(ack, "Failed to update device info")
			return
		}
		device.DeviceName, device.Platform = deviceName, platform
		ackSuccess(ack)
		if pairingCode, member, ok := s.currentGroupMembershipLocked(sid); ok && member != nil {
			s.emitDevicesUpdatedForGroup(pairingCode)
		}
		s.knownDevicesChangedLocked(device.DeviceID)
	})
}

func validDeviceInfo(name, platform string) bool {
	return strings.TrimSpace(name) != "" && len(name) <= 255 && strings.TrimSpace(platform) != "" && len(platform) <= 64
}

func groupFullMessage() string {
	limit := config.DeviceLimitsByType[config.DefaultSubscriptionType].GroupDevices
	return "Device limit reached. Free accounts can have up to " + strconv.Itoa(limit) + " devices per group."
}

// ackOpenGroup opens the group for new devices and answers with its code.
func (s *Server) ackOpenGroup(ack socket.Ack, code string) {
	if err := s.store.OpenGroup(code, time.Now().Add(s.joinWindow)); err != nil {
		log.Printf("[%s] Failed to open group %s: %v", isoNow(), redact.Code(code), err)
		ackError(ack, "Failed to open the group")
		return
	}
	ackResponse(ack, map[string]any{
		"success": true, "pairingCode": code, "validitySeconds": int(s.joinWindow.Seconds()),
	})
}
