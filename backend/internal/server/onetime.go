package server

import (
	"log"
	"strings"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/store"
)

func retrySeconds(ms int64) int64 {
	if ms <= 0 {
		return 0
	}
	return (ms + 999) / 1000
}

// allowOneTimeLookup applies per-identity and global budgets before a code
// lookup or claim.
func (s *Server) allowOneTimeLookup(sock *socket.Socket, device *authenticatedDevice) bool {
	identity := device.PublicKey
	if identity == "" {
		identity = device.DeviceID
	}
	if rc := s.rate.CheckClaimIdentityRateLimit(clientIPFromSocket(sock), identity); !rc.Allowed {
		return false
	}
	return s.rate.CheckGlobalClaimBudget().Allowed
}

// recordOneTimeFailure counts a failed lookup/claim globally and on the code.
func (s *Server) recordOneTimeFailure(code string) {
	s.rate.RecordGlobalClaimFailure()
	if code != "" {
		s.store.RecordFailedClaimAttempt(code)
	}
}

// oneTimeDevice finds a one-time participant. Group members have a device row;
// other devices are found through their live authenticated connection, which is
// safe because authentication binds a device ID to one public key and keeps a
// single connection per device. The caller must hold s.mu.
func (s *Server) oneTimeDevice(deviceID string) (*store.DeviceRecord, error) {
	record, err := s.store.GetDeviceByDeviceID(deviceID)
	if err != nil || (record != nil && record.SocketID != nil && *record.SocketID != "") {
		return record, err
	}
	for sid := range s.socketIDsForDeviceLocked(deviceID) {
		if s.socketByID(sid) == nil {
			continue
		}
		live := s.authenticatedSockets[sid]
		return &store.DeviceRecord{SocketID: &sid, DeviceID: live.DeviceID, DeviceName: live.DeviceName, Platform: live.Platform}, nil
	}
	return record, nil
}

// recordContact lets both participants of a code save each other as known
// devices. A failure only costs that offer, so the claim goes on.
func (s *Server) recordContact(creator *store.DeviceRecord, claimer *authenticatedDevice) {
	sender := store.Contact{DeviceID: creator.DeviceID, DeviceName: creator.DeviceName, Platform: creator.Platform}
	for sid := range s.socketIDsForDeviceLocked(creator.DeviceID) {
		sender.Fingerprint = s.authenticatedSockets[sid].Fingerprint
	}
	receiver := store.Contact{DeviceID: claimer.DeviceID, DeviceName: claimer.DeviceName, Platform: claimer.Platform, Fingerprint: claimer.Fingerprint}
	if err := s.store.RecordContact(sender, receiver); err != nil {
		log.Printf("[%s] Failed to record contact: %v", isoNow(), err)
		return
	}
	s.knownDevicesChangedForLocked(creator.DeviceID)
	s.knownDevicesChangedForLocked(claimer.DeviceID)
}

func (s *Server) registerOneTimeHandlers(sock *socket.Socket, sid string) {
	s.onEvent(sock, "create-one-time-file", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "createOneTimeFile")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for create-one-time-file from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			log.Printf("[%s] Unauthenticated one-time file attempt", timestamp)
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)

		fileName, _ := getString(payload, "fileName")
		fileSize, sizeOK := toSafeInt(payload["fileSize"])
		invalid := len(fileName) == 0 || len(fileName) > 255 || !sizeOK || fileSize <= 0 || fileSize > config.MaxFileSize
		var mimeType *string
		if raw, exists := payload["mimeType"]; exists && raw != nil {
			str, ok := raw.(string)
			if !ok || len(str) > 255 {
				invalid = true
			} else {
				mimeType = &str
			}
		}
		if invalid {
			ackError(ack, "Invalid file parameters")
			return
		}

		result, err := s.store.CreateOneTimeFileTransfer(device.DeviceID, fileName, fileSize, mimeType)
		if err != nil {
			log.Printf("[%s] Failed to create one-time file: %v", timestamp, err)
			ackError(ack, "Failed to create transfer")
			return
		}
		log.Printf("[%s] ONE-TIME FILE TRANSFER CREATED - Creator: %s (%d bytes)", timestamp, device.DeviceName, fileSize)
		ackResponse(ack, map[string]any{
			"success":         true,
			"code":            result.Code,
			"fileName":        result.FileName,
			"fileSize":        result.FileSize,
			"expiresAt":       result.ExpiresAt,
			"validitySeconds": result.ValiditySeconds,
		})
	})

	// Claiming is idempotent for the same device: a client that lost the reply
	// repeats the command, which also reminds the creator to send the file.
	s.onEvent(sock, "claim-one-time-transfer", func(args []any) {
		payload, ack := splitArgs(args)
		timestamp := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "claimOneTimeTransfer")
		if !rateCheck.Allowed {
			log.Printf("[%s] RATE LIMIT: claim-one-time-transfer blocked from %s", timestamp, sid)
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		claimer := s.getAuthenticatedDevice(sid)
		if !s.allowOneTimeLookup(sock, claimer) {
			log.Printf("[%s] Claim budget exceeded for %s", timestamp, claimer.DeviceID)
			ackRetry(ack, "rate_limited", "Too many attempts. Please wait.", 60_000)
			return
		}
		code, isString := getString(payload, "code")
		if !isString || len(code) != config.OneTimeTransferCodeLength {
			ackFail(ack, "invalid", "Invalid code format")
			return
		}

		pending, err := s.store.GetOneTimeTransfer(code)
		if err != nil {
			log.Printf("[%s] Failed to claim one-time transfer: %v", timestamp, err)
			ackFail(ack, "storage", "Failed to claim transfer")
			return
		}
		// A file is sent by its creator, who must be online. Stored text is
		// delivered by the relay itself.
		var creator *store.DeviceRecord
		var creatorSocket *socket.Socket
		if pending != nil {
			creator, err = s.oneTimeDevice(pending.CreatorDeviceID)
			if err != nil {
				log.Printf("[%s] Failed to claim one-time transfer: %v", timestamp, err)
				ackFail(ack, "storage", "Failed to claim transfer")
				return
			}
			if creator != nil && creator.SocketID != nil && *creator.SocketID != "" {
				creatorSocket = s.socketByID(*creator.SocketID)
			}
			if pending.TransferType == "FILE" && creatorSocket == nil {
				ackFail(ack, "sender_offline", "Sender is offline. Ask them to open SendCopy and try again.")
				return
			}
		}

		result, err := s.store.ClaimOneTimeTransfer(code, claimer.DeviceID)
		if err != nil {
			log.Printf("[%s] Failed to claim one-time transfer: %v", timestamp, err)
			ackFail(ack, "storage", "Failed to claim transfer")
			return
		}
		if !result.Success {
			s.recordOneTimeFailure(code)
			log.Printf("[%s] Failed to claim one-time transfer: %s", timestamp, result.Error)
			ackFail(ack, "claim_unavailable", result.Error)
			return
		}

		transfer := result.Transfer
		log.Printf("[%s] One-time transfer claimed (%s) by %s", timestamp, transfer.TransferType, claimer.DeviceID)
		if creator != nil {
			s.recordContact(creator, claimer)
		}
		reply := oneTimeState(transfer)
		reply["senderDeviceName"], reply["creatorDevicePlatform"] = "Unknown", "unknown"
		if creator != nil {
			if creator.DeviceName != "" {
				reply["senderDeviceName"] = creator.DeviceName
			}
			if creator.Platform != "" {
				reply["creatorDevicePlatform"] = creator.Platform
			}
		}
		if transfer.TransferType == "CLIPBOARD" {
			// The code stays claimable by this device until it confirms the
			// text with one-time-received.
			reply["text"] = nullableStringValue(transfer.Content)
			ackResponse(ack, reply)
			return
		}
		ackResponse(ack, reply)
		creatorSocket.Emit("one-time-file-ready-to-send", map[string]any{
			"code":               code,
			"fileName":           nullableStringValue(transfer.FileName),
			"fileSize":           nullableIntValue(transfer.FileSize),
			"receiverDeviceId":   claimer.DeviceID,
			"receiverDeviceName": claimer.DeviceName,
		})
	})

	// Receipt for stored text. Files are confirmed by the transfer itself.
	s.onEvent(sock, "one-time-received", func(args []any) {
		payload, ack := splitArgs(args)
		rateCheck := s.rate.CheckSocketRateLimit(sid, "oneTimeStatus")
		if !rateCheck.Allowed {
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)
		code, _ := getString(payload, "code")
		done, err := s.store.CompleteOneTimeText(code, device.DeviceID)
		if err != nil {
			ackFail(ack, "storage", "Failed to confirm transfer")
			return
		}
		if !done {
			ackFail(ack, "unavailable", "Transfer not found or expired")
			return
		}
		ackSuccess(ack)
	})

	// Either participant can read the claim state again, so a lost event or
	// reply never leaves a code in an unknown state. Everyone else gets the
	// same answer as for a code that does not exist.
	s.onEvent(sock, "one-time-status", func(args []any) {
		payload, ack := splitArgs(args)
		rateCheck := s.rate.CheckSocketRateLimit(sid, "oneTimeStatus")
		if !rateCheck.Allowed {
			ackRateLimited(ack, rateCheck)
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}
		device := s.getAuthenticatedDevice(sid)
		code, _ := getString(payload, "code")
		transfer, err := s.store.GetOneTimeTransfer(code)
		if err != nil {
			ackFail(ack, "storage", "Failed to read transfer")
			return
		}
		claimed := transfer != nil && transfer.ClaimedByDeviceID != nil
		if transfer == nil || (transfer.CreatorDeviceID != device.DeviceID && (!claimed || *transfer.ClaimedByDeviceID != device.DeviceID)) {
			ackFail(ack, "unavailable", "Transfer not found or expired")
			return
		}
		state := oneTimeState(transfer)
		if claimed {
			state["receiverDeviceId"] = *transfer.ClaimedByDeviceID
			if receiver, err := s.oneTimeDevice(*transfer.ClaimedByDeviceID); err == nil && receiver != nil {
				state["receiverDeviceName"] = receiver.DeviceName
			}
		}
		ackResponse(ack, state)
	})
}

func oneTimeState(transfer *store.OneTimeTransfer) map[string]any {
	return map[string]any{
		"success":         true,
		"code":            transfer.Code,
		"transferType":    transfer.TransferType,
		"status":          strings.ToLower(transfer.Status),
		"expiresAt":       transfer.ExpiresAt,
		"creatorDeviceId": transfer.CreatorDeviceID,
		"fileName":        nullableStringValue(transfer.FileName),
		"fileSize":        nullableIntValue(transfer.FileSize),
		"mimeType":        nullableStringValue(transfer.MimeType),
	}
}

func nullableIntValue(v *int64) any {
	if v == nil {
		return nil
	}
	return *v
}
