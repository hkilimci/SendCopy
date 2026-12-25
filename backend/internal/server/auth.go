package server

import (
	"log"
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	authcrypto "sendcopy-backend/internal/crypto"
)

func (s *Server) registerAuthHandlers(sock *socket.Socket, sid string) {
	// Clients may re-read the same pending challenge if its push event was
	// lost. Never generate a new challenge or extend expiry on this request.
	s.onEvent(sock, "get-auth-challenge", func(args []any) {
		_, ack := splitArgs(args)
		if !s.rate.CheckSocketRateLimit(sid, "authChallenge").Allowed {
			ackError(ack, "Too many authentication attempts. Please wait.")
			return
		}
		pending, ok := s.pendingAuth[sid]
		if !ok || time.Now().After(pending.ExpiresAt) {
			ackError(ack, "No pending authentication")
			return
		}
		ackResponse(ack, map[string]any{"success": true, "challenge": pending.Challenge})
	})
	s.onEvent(sock, "auth-response", func(args []any) {
		payload, ack := splitArgs(args)
		rateCheck := s.rate.CheckSocketRateLimit(sid, "authResponse")
		if !rateCheck.Allowed {
			log.Printf("[%s] Rate limit exceeded for auth-response from %s", isoNow(), sid)
			ackRateLimited(ack, rateCheck)
			return
		}

		pending, ok := s.pendingAuth[sid]
		if !ok {
			log.Printf("[%s] No pending auth for %s", isoNow(), sid)
			ackError(ack, "No pending authentication")
			return
		}

		if time.Now().After(pending.ExpiresAt) {
			log.Printf("[%s] Auth challenge expired for %s", isoNow(), sid)
			delete(s.pendingAuth, sid)
			ackError(ack, "Challenge expired")
			return
		}

		deviceID, _ := getString(payload, "deviceId")
		if len(deviceID) == 0 || len(deviceID) > 128 {
			log.Printf("[%s] Invalid device ID from %s", isoNow(), sid)
			ackError(ack, "Invalid device ID")
			return
		}

		publicKey, ok := getString(payload, "publicKey")
		if !ok || publicKey == "" || !authcrypto.IsCorrectPublicKeyLength(publicKey) {
			log.Printf("[%s] Invalid public key from %s", isoNow(), sid)
			ackError(ack, "Invalid public key")
			return
		}

		signature, _ := getString(payload, "signature")
		if !authcrypto.VerifySignature(pending.Challenge, signature, publicKey) {
			log.Printf("[%s] Signature verification FAILED for device %s", isoNow(), deviceID)
			delete(s.pendingAuth, sid)
			ackError(ack, "Signature verification failed")
			return
		}

		canonicalPublicKey := normalizePublicKey(publicKey)

		identityBound, err := s.store.BindDeviceIdentity(deviceID, canonicalPublicKey)
		if err != nil {
			log.Printf("[%s] Device identity binding error for %s: %v", isoNow(), deviceID, err)
			identityBound = false
		}
		if !identityBound {
			log.Printf("[%s] Device identity mismatch for %s from %s", isoNow(), deviceID, sid)
			delete(s.pendingAuth, sid)
			ackError(ack, "Device identity mismatch")
			return
		}

		fingerprint := authcrypto.CreateDeviceFingerprint(deviceID, canonicalPublicKey)

		deviceName, platform := "", ""
		if deviceInfo, ok := getMap(payload, "deviceInfo"); ok {
			if v, ok := getString(deviceInfo, "deviceName"); ok {
				deviceName = v
			}
			if v, ok := getString(deviceInfo, "platform"); ok {
				platform = v
			}
		}
		// Other devices save these texts, so a device with invalid ones has no name.
		named := validDeviceInfo(deviceName, platform)
		if !named {
			deviceName, platform = "", ""
		}

		log.Printf("[%s] Device %s authenticated successfully", isoNow(), deviceID)
		log.Printf("[%s]    Fingerprint: %s", isoNow(), fingerprint)
		displayName := deviceName
		if displayName == "" {
			displayName = "Unknown"
		}
		log.Printf("[%s]    Device Name: %s", isoNow(), displayName)

		s.authenticatedSockets[sid] = &authenticatedDevice{
			DeviceID:    deviceID,
			PublicKey:   canonicalPublicKey,
			Fingerprint: fingerprint,
			DeviceName:  deviceName,
			Platform:    platform,
		}
		// The user may have renamed the device while it was offline.
		if named {
			if _, err := s.store.RenameDevice(deviceID, deviceName, platform); err != nil {
				log.Printf("[%s] Failed to update the name of %s: %v", isoNow(), deviceID, err)
			}
		}
		s.rate.RegisterSocketIdentity(sid, deviceID)
		s.evictDeviceSocketsLocked(deviceID, sid, nil, "Device authenticated on another connection")
		delete(s.pendingAuth, sid)
		delete(s.pendingAuthIP, sid)

		ackResponse(ack, map[string]any{"success": true, "fingerprint": fingerprint})
		sock.Emit("auth-success", map[string]any{
			"fingerprint": fingerprint,
			"message":     "Device authenticated successfully",
		})
		s.knownDevicesChangedLocked(deviceID)
	})
}
