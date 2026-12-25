package server

import (
	"log"
	"strconv"
	"strings"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/store"
)

func optionalString(m map[string]any, key string) *string {
	v, ok := m[key]
	if !ok || v == nil {
		return nil
	}
	if s, ok := v.(string); ok {
		return &s
	}
	return nil
}

func normalizeTag(v any) *string {
	s, ok := v.(string)
	if !ok {
		return nil
	}
	trimmed := strings.TrimSpace(s)
	if trimmed == "" {
		return nil
	}
	return &trimmed
}

// maxTagLength has room for the 40 characters that the clients allow, also when
// they are emoji of many parts.
const maxTagLength = 1024

// validKnownDevice limits what an entry stores, because the client sends all of
// it and it stays in the database.
func validKnownDevice(info store.KnownDeviceInfoInput, tag *string) bool {
	return len(info.DeviceID) <= 128 && validDeviceInfo(info.DeviceName, info.Platform) &&
		(info.Fingerprint == nil || len(*info.Fingerprint) <= 255) && (tag == nil || len(*tag) <= maxTagLength)
}

func (s *Server) notifyRemoteActionChangedLocked(targetDeviceID, setByDeviceID string, action any) {
	for socketID, data := range s.authenticatedSockets {
		if data.DeviceID == targetDeviceID {
			s.emitTo(socketID, "known-device-remote-action-updated", map[string]any{
				"deviceId":     setByDeviceID,
				"remoteAction": action,
			})
			return
		}
	}
}

// knownDevicesChangedForLocked tells a device to read its known devices and
// contacts again. The event is only a hint and carries no data.
func (s *Server) knownDevicesChangedForLocked(deviceID string) {
	for sid := range s.socketIDsForDeviceLocked(deviceID) {
		s.emitTo(sid, "known-devices-changed", map[string]any{})
	}
}

// knownDevicesChangedLocked tells everyone who sees this device as a mutual
// known device that its name or presence changed.
func (s *Server) knownDevicesChangedLocked(deviceID string) {
	owners, err := s.store.MutualOwners(deviceID)
	if err != nil {
		log.Printf("[%s] Failed to read owners of %s: %v", isoNow(), deviceID, err)
		return
	}
	for _, owner := range owners {
		s.knownDevicesChangedForLocked(owner)
	}
}

// saveBackLocked lets the owner reach a known device that it met through a
// one-time code: the other device gets an entry for the owner that asks before
// each transfer. An entry that the other device already has is never changed.
func (s *Server) saveBackLocked(owner *authenticatedDevice, knownDeviceID string) error {
	met, err := s.store.HasContact(owner.DeviceID, knownDeviceID)
	if err != nil || !met {
		return err
	}
	existing, err := s.store.GetKnownDevice(knownDeviceID, owner.DeviceID)
	if err != nil || existing != nil {
		return err
	}
	saved, err := s.store.GetKnownDevices(knownDeviceID)
	if err != nil || len(saved) >= config.DeviceLimitsByType[config.DefaultSubscriptionType].KnownDevices {
		return err
	}
	_, err = s.store.AddKnownDevice(knownDeviceID, store.KnownDeviceInfoInput{
		DeviceID: owner.DeviceID, DeviceName: owner.DeviceName, Platform: owner.Platform, Fingerprint: stringPtr(owner.Fingerprint),
	}, "both", "ask", nil)
	return err
}

func (s *Server) registerKnownDeviceHandlers(sock *socket.Socket, sid string) {
	s.onEvent(sock, "add-known-device", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "addKnownDevice")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for add-known-device from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			log.Printf("[%s] Unauthenticated add-known-device attempt", timestamp)
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)

		infoMap, ok := getMap(payload, "knownDeviceInfo")
		if !ok || infoMap == nil {
			ackError(ack, "Invalid device info")
			return
		}
		knownDeviceID, ok := getString(infoMap, "deviceId")
		if !ok || knownDeviceID == "" {
			ackError(ack, "Invalid device info")
			return
		}
		deviceName, _ := getString(infoMap, "deviceName")
		platform, _ := getString(infoMap, "platform")
		info := store.KnownDeviceInfoInput{
			DeviceID:    knownDeviceID,
			DeviceName:  deviceName,
			Platform:    platform,
			Fingerprint: optionalString(infoMap, "fingerprint"),
		}

		settingsMap, _ := getMap(payload, "settings")
		if settingsMap == nil {
			settingsMap = map[string]any{}
		}
		transferType := "both"
		if raw, exists := settingsMap["transferType"]; exists {
			str, ok := raw.(string)
			if !ok {
				ackError(ack, "Failed to add known device")
				return
			}
			transferType = str
		}
		action := "ask"
		if raw, exists := settingsMap["action"]; exists {
			str, ok := raw.(string)
			if !ok {
				ackError(ack, "Failed to add known device")
				return
			}
			action = str
		}
		var tag *string
		if raw, exists := settingsMap["tag"]; exists {
			tag = normalizeTag(raw)
		}
		if !validKnownDevice(info, tag) {
			ackError(ack, "Invalid device info")
			return
		}

		existingKnownDevices, err := s.store.GetKnownDevices(device.DeviceID)
		if err != nil {
			log.Printf("[%s] Failed to add known device: %v", timestamp, err)
			ackError(ack, "Failed to add known device")
			return
		}
		subscriptionType := config.DefaultSubscriptionType
		knownDeviceLimit := config.DeviceLimitsByType[subscriptionType].KnownDevices
		isExistingKnownDevice := false
		for _, d := range existingKnownDevices {
			if d.KnownDeviceID == knownDeviceID {
				isExistingKnownDevice = true
				break
			}
		}
		if !isExistingKnownDevice && len(existingKnownDevices) >= knownDeviceLimit {
			log.Printf("[%s] Known device limit reached for %s (%d/%d)", timestamp, device.DeviceID, len(existingKnownDevices), knownDeviceLimit)
			ackError(ack, "Known device limit reached. Free accounts can save up to "+strconv.Itoa(knownDeviceLimit)+" devices.")
			return
		}

		result, err := s.store.AddKnownDevice(device.DeviceID, info, transferType, action, tag)
		if err != nil {
			log.Printf("[%s] Failed to add known device: %v", timestamp, err)
			ackError(ack, "Failed to add known device")
			return
		}
		log.Printf("[%s] Added known device: %s (Owner: %s, Settings: %s, %s)", timestamp, deviceName, device.DeviceName, result.TransferType, result.Action)

		if err := s.saveBackLocked(device, knownDeviceID); err != nil {
			log.Printf("[%s] Failed to save %s back: %v", timestamp, device.DeviceID, err)
		}

		s.emitDevicesUpdatedForGroup(s.getPairingCode(sid))
		s.notifyRemoteActionChangedLocked(info.DeviceID, device.DeviceID, result.Action)

		ackResponse(ack, map[string]any{"success": true, "knownDevice": result})
		s.knownDevicesChangedForLocked(knownDeviceID)
	})

	s.onEvent(sock, "get-known-devices", func(args []any) {
		_, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "getKnownDevices")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for get-known-devices from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			log.Printf("[%s] Unauthenticated get-known-devices attempt", timestamp)
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}

		device := s.getAuthenticatedDevice(sid)
		knownDevices, err := s.store.GetKnownDevicesWithRemoteAction(device.DeviceID)
		if err != nil {
			log.Printf("[%s] Failed to get known devices: %v", timestamp, err)
			ackError(ack, "Failed to get known devices")
			return
		}
		for i := range knownDevices {
			// Only devices that saved each other see whether the other is online.
			if known := &knownDevices[i]; known.RemoteAction != nil {
				known.IsConnected = len(s.socketIDsForDeviceLocked(known.KnownDeviceID)) > 0
			}
		}
		log.Printf("[%s] Retrieved %d known devices for %s", timestamp, len(knownDevices), device.DeviceName)
		ackResponse(ack, map[string]any{"success": true, "knownDevices": knownDevices})
	})

	s.onEvent(sock, "get-contacts", func(args []any) {
		_, ack := splitArgs(args)
		if rateCheck := s.rate.CheckSocketRateLimit(sid, "getContacts"); !rateCheck.Allowed {
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		contacts, err := s.store.UnsavedContacts(s.getAuthenticatedDevice(sid).DeviceID)
		if err != nil {
			ackFail(ack, "storage", "Failed to read contacts")
			return
		}
		ackResponse(ack, map[string]any{"success": true, "contacts": contacts})
	})

	s.onEvent(sock, "update-known-device-settings", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "updateKnownDeviceSettings")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for update-known-device-settings from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			log.Printf("[%s] Unauthenticated update-known-device-settings attempt", timestamp)
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)

		knownDeviceID, _ := getString(payload, "knownDeviceId")
		settingsMap, ok := getMap(payload, "settings")
		if knownDeviceID == "" || !ok || settingsMap == nil {
			ackError(ack, "Missing device ID or settings")
			return
		}

		var update store.KnownDeviceSettingsUpdate
		stringField := func(key string) (store.NullableStringField, bool) {
			raw, exists := settingsMap[key]
			if !exists {
				return store.NullableStringField{}, true
			}
			if raw == nil {
				return store.NullableStringField{Set: true, Value: nil}, true
			}
			str, ok := raw.(string)
			if !ok {
				return store.NullableStringField{}, false
			}
			return store.NullableStringField{Set: true, Value: &str}, true
		}
		if field, ok := stringField("deviceName"); ok {
			update.DeviceName = field
		} else {
			ackError(ack, "Failed to update settings")
			return
		}
		if field, ok := stringField("transferType"); ok {
			update.TransferType = field
		} else {
			ackError(ack, "Failed to update settings")
			return
		}
		if field, ok := stringField("action"); ok {
			update.Action = field
		} else {
			ackError(ack, "Failed to update settings")
			return
		}
		if raw, exists := settingsMap["tag"]; exists {
			update.Tag = store.NullableStringField{Set: true, Value: normalizeTag(raw)}
		}
		if name, tag := update.DeviceName.Value, update.Tag.Value; (name != nil && len(*name) > 255) || (tag != nil && len(*tag) > maxTagLength) {
			ackError(ack, "The name or the tag is too long")
			return
		}

		updated, err := s.store.UpdateKnownDeviceSettings(device.DeviceID, knownDeviceID, update)
		if err != nil {
			log.Printf("[%s] Failed to update known device settings: %v", timestamp, err)
			ackError(ack, "Failed to update settings")
			return
		}
		if !updated {
			ackError(ack, "Known device not found")
			return
		}
		log.Printf("[%s] Updated known device settings: %s", timestamp, knownDeviceID)
		s.cancelClipboardOffersBetweenDevicesLocked(device.DeviceID, knownDeviceID, "Known device policy changed")
		s.sweepV2()
		s.emitDevicesUpdatedForGroup(s.getPairingCode(sid))
		if rawAction, exists := settingsMap["action"]; exists {
			s.notifyRemoteActionChangedLocked(knownDeviceID, device.DeviceID, rawAction)
			s.knownDevicesChangedForLocked(knownDeviceID)
		}
		ackSuccess(ack)
	})

	s.onEvent(sock, "delete-known-device", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "deleteKnownDevice")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for delete-known-device from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			log.Printf("[%s] Unauthenticated delete-known-device attempt", timestamp)
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)
		knownDeviceID, _ := getString(payload, "knownDeviceId")
		if knownDeviceID == "" {
			ackError(ack, "Missing device ID")
			return
		}

		deleted, err := s.store.DeleteKnownDevice(device.DeviceID, knownDeviceID)
		if err != nil {
			log.Printf("[%s] Failed to delete known device: %v", timestamp, err)
			ackError(ack, "Failed to delete known device")
			return
		}
		if !deleted {
			ackError(ack, "Known device not found")
			return
		}
		log.Printf("[%s] Deleted known device: %s", timestamp, knownDeviceID)
		if err := s.store.ForgetContact(device.DeviceID, knownDeviceID); err != nil {
			log.Printf("[%s] Failed to forget contact: %v", timestamp, err)
		}
		s.cancelClipboardOffersBetweenDevicesLocked(device.DeviceID, knownDeviceID, "Known device removed")
		s.sweepV2()
		s.emitDevicesUpdatedForGroup(s.getPairingCode(sid))
		s.notifyRemoteActionChangedLocked(knownDeviceID, device.DeviceID, nil)
		s.knownDevicesChangedForLocked(knownDeviceID)
		ackSuccess(ack)
	})

	s.onEvent(sock, "check-known-device", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "checkKnownDevice")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for check-known-device from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)
		targetDeviceID, _ := getString(payload, "targetDeviceId")

		knownDevice, err := s.store.GetKnownDevice(device.DeviceID, targetDeviceID)
		if err != nil {
			log.Printf("[%s] Failed to check known device: %v", timestamp, err)
			ackError(ack, "Failed to check known device")
			return
		}
		ackResponse(ack, map[string]any{
			"success":     true,
			"isKnown":     knownDevice != nil,
			"knownDevice": knownDevice,
		})
	})
}
