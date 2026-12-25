package server

import (
	"log"
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/redact"
	"sendcopy-backend/internal/store"
)

func (s *Server) registerClipboardHandlers(sock *socket.Socket, sid string) {
	s.onEvent(sock, "mcp-clipboard-received", func(args []any) {
		payload, _ := splitArgs(args)
		id, _ := getString(payload, "id")
		receipt := s.mcpReceipts[id]
		if receipt == nil || !receipt.pending[sid] {
			return
		}
		delete(receipt.pending, sid)
		if len(receipt.pending) == 0 {
			close(receipt.done)
		}
	})
	s.onEvent(sock, "sync-clipboard", func(args []any) {
		payload, ack := splitArgs(args)
		timestampStr := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "syncClipboard")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for sync-clipboard from %s", timestampStr, sid)
			sock.Emit("error", map[string]any{"message": "Too many clipboard syncs. Please slow down."})
			ackError(ack, "Too many clipboard syncs")
			return
		}
		if !s.isAuthenticated(sid) {
			ackFail(ack, "unauthenticated", "Authentication required")
			return
		}

		senderDevice := s.getAuthenticatedDevice(sid)
		senderName := "unknown"
		if senderDevice != nil && senderDevice.DeviceName != "" {
			senderName = senderDevice.DeviceName
		}

		from := map[string]any{
			"deviceId":   senderDevice.DeviceID,
			"deviceName": senderDevice.DeviceName,
			"platform":   senderDevice.Platform,
		}
		clipboardPayload := map[string]any{"from": from}
		for _, key := range []string{"id", "text", "timestamp"} {
			if v, ok := payload[key]; ok {
				clipboardPayload[key] = v
			}
		}

		targetDeviceID, _ := getString(payload, "targetDeviceId")
		knownDeviceTransfer := getTruthy(payload, "knownDeviceTransfer")

		if knownDeviceTransfer && targetDeviceID != "" {
			log.Printf("[%s] Known device clipboard sync from %s to %s", timestampStr, senderName, targetDeviceID)

			knownDevice, err := s.store.GetKnownDevice(targetDeviceID, senderDevice.DeviceID)
			if err != nil {
				log.Printf("[%s] Failed to look up known device %s: %v", timestampStr, targetDeviceID, err)
				ackError(ack, "Failed to sync clipboard")
				return
			}
			if knownDevice == nil {
				ackError(ack, "You are not saved as a known device by the receiver")
				return
			}
			if knownDevice.Action == "oneTimeCode" || knownDevice.Action == "deny" {
				ackResponse(ack, map[string]any{
					"success":             false,
					"error":               "Receiver requires a one-time code",
					"requiresOneTimeCode": true,
				})
				return
			}
			if knownDevice.TransferType != "both" && knownDevice.TransferType != "clipboard" {
				ackError(ack, "Receiver does not accept clipboard transfers from you")
				return
			}

			receiverRecord, err := s.store.GetDeviceByDeviceID(targetDeviceID)
			if err != nil {
				log.Printf("[%s] Failed to look up target device %s: %v", timestampStr, targetDeviceID, err)
				ackError(ack, "Failed to sync clipboard")
				return
			}
			if receiverRecord == nil || receiverRecord.SocketID == nil || *receiverRecord.SocketID == "" {
				ackError(ack, "Target device not found or offline")
				return
			}
			receiverSocketID := *receiverRecord.SocketID

			if knownDevice.Action == "ask" {
				if s.hasPendingClipboardOfferForSocket(sid) || s.hasPendingClipboardOfferForSocket(receiverSocketID) {
					ackError(ack, "A clipboard approval is already pending")
					return
				}

				clipboardTransferID := newUUID()
				expiresAt := time.Now().Add(s.offerTimeout).UnixMilli()

				offer := &clipboardOffer{
					ClipboardTransferID: clipboardTransferID,
					Payload:             clipboardPayload,
					SenderSocketID:      sid,
					ReceiverSocketID:    receiverSocketID,
					SenderDeviceID:      senderDevice.DeviceID,
					CreatedAt:           time.Now(),
					Receiver: clipboardOfferParty{
						DeviceID:   receiverRecord.DeviceID,
						DeviceName: receiverRecord.DeviceName,
					},
				}
				offer.TimeoutTimer = time.AfterFunc(s.offerTimeout, func() {
					s.mu.Lock()
					defer s.mu.Unlock()
					current, ok := s.pendingClipboardOffers[clipboardTransferID]
					if !ok {
						return
					}
					if current.TimeoutTimer != nil {
						current.TimeoutTimer.Stop()
					}
					delete(s.pendingClipboardOffers, clipboardTransferID)
					s.emitClipboardRejectedLocked(current, "timeout")
				})
				s.pendingClipboardOffers[clipboardTransferID] = offer

				payloadVal, hasPayload := clipboardPayload["id"]
				clipboardIncoming := map[string]any{
					"clipboardTransferId": clipboardTransferID,
					"text":                clipboardPayload["text"],
					"timestamp":           clipboardPayload["timestamp"],
					"from":                clipboardPayload["from"],
					"expiresAt":           expiresAt,
				}
				if hasPayload {
					clipboardIncoming["clipboardId"] = payloadVal
				}
				s.emitTo(receiverSocketID, "clipboard-incoming", clipboardIncoming)

				ackResponse(ack, map[string]any{
					"success":             true,
					"pending":             true,
					"clipboardTransferId": clipboardTransferID,
				})
				return
			}

			s.emitTo(receiverSocketID, "clipboard-update", clipboardPayload)
			s.logText("known", store.PhaseCompleted, clipboardPayload, time.Now(), targetDeviceID)
			ackSuccess(ack)
			return
		}

		pairingCode, member, ok := s.currentGroupMembershipLocked(sid)
		if !ok || member == nil {
			ackError(ack, "Device not paired")
			return
		}
		senderDevice.DeviceID = member.DeviceID
		senderDevice.DeviceName = member.DeviceName
		senderDevice.Platform = member.Platform
		senderName = member.DeviceName
		from["deviceId"] = member.DeviceID
		from["deviceName"] = member.DeviceName
		from["platform"] = member.Platform
		clipboardPayload["from"] = from

		log.Printf("[%s] Clipboard sync from %s to group %s", timestampStr, senderName, redact.Code(pairingCode))

		if targetDeviceID != "" {
			devices, err := s.store.GetDevicesByGroup(pairingCode)
			if err != nil {
				log.Printf("[%s] Failed to look up group devices for %s: %v", timestampStr, redact.Code(pairingCode), err)
				ackError(ack, "Failed to sync clipboard")
				return
			}
			var target *store.GroupDevice
			for i := range devices {
				if devices[i].DeviceID == targetDeviceID {
					target = &devices[i]
					break
				}
			}
			if target == nil || target.SocketID == nil || *target.SocketID == "" {
				ackError(ack, "Target device not found or offline")
				return
			}
			s.emitTo(*target.SocketID, "clipboard-update", clipboardPayload)
			s.logText("paired", store.PhaseCompleted, clipboardPayload, time.Now(), target.DeviceID)
		} else {
			devices, err := s.store.GetDevicesByGroup(pairingCode)
			if err != nil {
				log.Printf("[%s] Failed to look up group devices for %s: %v", timestampStr, redact.Code(pairingCode), err)
				ackError(ack, "Failed to sync clipboard")
				return
			}
			var receivers []string
			for _, d := range devices {
				if d.DeviceID == senderDevice.DeviceID {
					continue
				}
				if d.SocketID == nil || *d.SocketID == "" {
					continue
				}
				s.emitTo(*d.SocketID, "clipboard-update", clipboardPayload)
				receivers = append(receivers, d.DeviceID)
			}
			s.logText("paired", store.PhaseCompleted, clipboardPayload, time.Now(), receivers...)
		}
		ackSuccess(ack)
	})

	s.onEvent(sock, "clipboard-accept", func(args []any) {
		payload, ack := splitArgs(args)
		if rateCheck := s.rate.CheckSocketRateLimit(sid, "clipboardAccept"); !rateCheck.Allowed {
			ackRateLimited(ack, rateCheck)
			return
		}
		clipboardTransferID, _ := getString(payload, "clipboardTransferId")
		offer, role := s.getClipboardOfferAndRole(clipboardTransferID, sid)
		if offer == nil {
			ackError(ack, "Clipboard offer not found")
			return
		}
		if role != "receiver" {
			ackError(ack, "Only receiver can accept clipboard")
			return
		}
		if !s.clipboardOfferStillValid(offer) {
			s.cleanupPendingClipboardOffer(clipboardTransferID)
			s.emitClipboardRejectedLocked(offer, "unavailable")
			ackError(ack, "Clipboard offer is no longer valid")
			return
		}

		s.emitTo(offer.ReceiverSocketID, "clipboard-update", offer.Payload)
		s.logOffer(offer, store.PhaseCompleted)
		s.emitTo(offer.SenderSocketID, "clipboard-accepted", map[string]any{
			"clipboardTransferId": clipboardTransferID,
			"receiverDeviceId":    offer.Receiver.DeviceID,
			"receiverDeviceName":  offer.Receiver.DeviceName,
		})
		s.cleanupPendingClipboardOffer(clipboardTransferID)
		ackSuccess(ack)
	})

	s.onEvent(sock, "clipboard-reject", func(args []any) {
		payload, ack := splitArgs(args)
		if rateCheck := s.rate.CheckSocketRateLimit(sid, "clipboardReject"); !rateCheck.Allowed {
			ackRateLimited(ack, rateCheck)
			return
		}
		clipboardTransferID, _ := getString(payload, "clipboardTransferId")
		offer, role := s.getClipboardOfferAndRole(clipboardTransferID, sid)
		if offer == nil {
			ackError(ack, "Clipboard offer not found")
			return
		}
		if role != "receiver" {
			ackError(ack, "Only receiver can reject clipboard")
			return
		}
		if !s.clipboardOfferStillValid(offer) {
			s.cleanupPendingClipboardOffer(clipboardTransferID)
			s.emitClipboardRejectedLocked(offer, "unavailable")
			ackError(ack, "Clipboard offer is no longer valid")
			return
		}
		s.emitClipboardRejectedLocked(offer, "declined")
		s.cleanupPendingClipboardOffer(clipboardTransferID)
		ackSuccess(ack)
	})

	s.onEvent(sock, "delete-clipboard-item", func(args []any) {
		payload, ack := splitArgs(args)
		timestampStr := isoNow()

		rateCheck := s.rate.CheckSocketRateLimit(sid, "deleteClipboardItem")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for delete-clipboard-item from %s", timestampStr, sid)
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

		var id any
		if v, ok := payload["id"]; ok {
			id = v
		}
		log.Printf("[%s] Deleting clipboard item %v in group %s", timestampStr, id, redact.Code(pairingCode))
		s.emitToGroupLocked(pairingCode, sid, "clipboard-item-deleted", map[string]any{"id": id})
		ackSuccess(ack)
	})
}

// clipboardOfferStillValid revalidates that both offer participants are still
// authenticated on their recorded sockets and the receiver's current
// known-device policy still requires approval for this sender.
func (s *Server) clipboardOfferStillValid(offer *clipboardOffer) bool {
	if offer == nil {
		return false
	}
	sender := s.getAuthenticatedDevice(offer.SenderSocketID)
	if sender == nil || sender.DeviceID != offer.SenderDeviceID {
		return false
	}
	receiver := s.getAuthenticatedDevice(offer.ReceiverSocketID)
	if receiver == nil || receiver.DeviceID != offer.Receiver.DeviceID {
		return false
	}
	policy, err := s.store.GetKnownDevice(offer.Receiver.DeviceID, offer.SenderDeviceID)
	if err != nil || policy == nil {
		return false
	}
	if policy.TransferType != "both" && policy.TransferType != "clipboard" {
		return false
	}
	return policy.Action == "ask"
}

// logText logs a text by its length. The text itself never reaches the store.
func (s *Server) logText(route, outcome string, payload map[string]any, started time.Time, receivers ...string) {
	from, _ := getMap(payload, "from")
	sender, _ := getString(from, "deviceId")
	text, _ := getString(payload, "text")
	s.store.LogText(route, outcome, sender, receivers, len(text), started)
}

// logOffer logs a text that needed the answer of its receiver.
func (s *Server) logOffer(offer *clipboardOffer, outcome string) {
	s.logText("known", outcome, offer.Payload, offer.CreatedAt, offer.Receiver.DeviceID)
}

func (s *Server) getClipboardOfferAndRole(clipboardTransferID, sid string) (*clipboardOffer, string) {
	offer, ok := s.pendingClipboardOffers[clipboardTransferID]
	if !ok {
		return nil, ""
	}
	if offer.SenderSocketID == sid {
		return offer, "sender"
	}
	if offer.ReceiverSocketID == sid {
		return offer, "receiver"
	}
	return offer, ""
}

func (s *Server) hasPendingClipboardOfferForSocket(socketID string) bool {
	for _, offer := range s.pendingClipboardOffers {
		if offer.SenderSocketID == socketID || offer.ReceiverSocketID == socketID {
			return true
		}
	}
	return false
}

func (s *Server) cleanupPendingClipboardOffer(clipboardTransferID string) *clipboardOffer {
	offer, ok := s.pendingClipboardOffers[clipboardTransferID]
	if !ok {
		return nil
	}
	if offer.TimeoutTimer != nil {
		offer.TimeoutTimer.Stop()
	}
	delete(s.pendingClipboardOffers, clipboardTransferID)
	return offer
}

func (s *Server) emitClipboardRejectedLocked(offer *clipboardOffer, reason string) {
	if offer == nil || offer.SenderSocketID == "" {
		return
	}
	outcome := store.PhaseCancelled
	switch reason {
	case "declined":
		outcome = store.PhaseRejected
	case "timeout":
		outcome = store.PhaseExpired
	}
	s.logOffer(offer, outcome)
	s.emitTo(offer.SenderSocketID, "clipboard-rejected", map[string]any{
		"clipboardTransferId": offer.ClipboardTransferID,
		"reason":              reason,
		"receiverDeviceId":    offer.Receiver.DeviceID,
		"receiverDeviceName":  offer.Receiver.DeviceName,
	})
}
