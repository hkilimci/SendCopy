package server

import (
	"log"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/e2e"
)

// originsFromEnv reads the addresses under which devices know this relay. The
// signature of a sign-in names the address, so another relay cannot use it
// here. Without the setting only programs on the same computer can sign in.
func originsFromEnv() []string {
	var origins []string
	for _, address := range strings.Split(os.Getenv("RELAY_ORIGINS"), ",") {
		address = strings.TrimRight(strings.ToLower(strings.TrimSpace(address)), "/")
		if address == "" {
			continue
		}
		if _, host, hasScheme := strings.Cut(address, "://"); hasScheme {
			address = host
		}
		origins = append(origins, "wss://"+strings.TrimSuffix(address, ":443"))
	}
	if len(origins) == 0 {
		log.Printf("[%s] RELAY_ORIGINS is not set, so only devices on this computer can sign in", isoNow())
		return []string{"loopback"}
	}
	return origins
}

func (s *Server) registerAuthHandlers(sock *socket.Socket, sid string) {
	// Clients may re-read the same pending challenge if its push event was
	// lost. Never generate a new challenge or extend expiry on this request.
	s.onEvent(sock, "get-auth-challenge", func(args []any) {
		_, ack := splitArgs(args)
		if rc := s.rate.CheckSocketRateLimit(sid, "authChallenge"); !rc.Allowed {
			ackRateLimited(ack, rc)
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
		if rc := s.rate.CheckSocketRateLimit(sid, "authResponse"); !rc.Allowed {
			ackRateLimited(ack, rc)
			return
		}
		pending, ok := s.pendingAuth[sid]
		if !ok || time.Now().After(pending.ExpiresAt) {
			ackError(ack, "No pending authentication")
			return
		}
		origin, _ := getString(payload, "origin")
		if !slices.Contains(s.origins, origin) {
			ackFail(ack, "wrong_origin", "This relay does not know its address "+origin+". Its operator has to add it to RELAY_ORIGINS.")
			return
		}
		card, session, valid := readAnnouncement(payload)
		signature, _ := getBytes(payload, "signature", 64)
		if !valid || card.Key.VerifyLogin(origin, pending.Challenge, signature) != nil {
			log.Printf("[%s] Sign-in FAILED for %s", isoNow(), sid)
			delete(s.pendingAuth, sid)
			ackError(ack, "The signature of the device is wrong")
			// Nobody may keep a connection without a sign-in.
			time.AfterFunc(time.Second, func() { sock.Disconnect(true) })
			return
		}
		if err := s.store.SaveCard(card); err != nil {
			ackStorage(ack, err)
			return
		}
		deviceID := card.Key.DeviceID()
		log.Printf("[%s] Device %s signed in", isoNow(), deviceID)
		// A device has one connection. The old one is dead or an old program.
		if old := s.online[deviceID]; old != nil {
			s.signOutLocked(old.SID)
			if socket := s.socketByID(old.SID); socket != nil {
				go socket.Disconnect(true)
			}
		}
		delete(s.pendingAuth, sid)
		delete(s.pendingAuthIP, sid)
		device := &authenticatedDevice{SID: sid, IP: clientIPFromSocket(sock), DeviceID: deviceID, Key: card.Key, Card: card, Session: session}
		if meter, ok := s.meters.Load(sock.Handshake().Address); ok {
			device.meter = meter.(*connMeter)
		}
		s.authenticatedSockets[sid], s.online[deviceID] = device, device
		s.rate.RegisterSocketIdentity(sid, deviceID)
		ackResponse(ack, map[string]any{"success": true, "deviceId": deviceID})
		s.announced(deviceID)
	})

	// A device has a new name or a new session key.
	s.handle(sock, sid, "announce", "announce", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		card, session, valid := readAnnouncement(p)
		if !valid || card.Key != d.Key {
			ackFail(ack, "invalid", "Invalid announcement")
			return
		}
		if card.Version >= d.Card.Version {
			if err := s.store.SaveCard(card); err != nil {
				ackStorage(ack, err)
				return
			}
			d.Card = card
		}
		if session.Counter > d.Session.Counter {
			d.Session = session
		}
		ackSuccess(ack)
		s.announced(d.DeviceID)
	})
}

// readAnnouncement reads the card and the session of one device.
func readAnnouncement(p map[string]any) (*e2e.Card, *e2e.Announcement, bool) {
	cardBytes, hasCard := getBytes(p, "card", config.MaxCardLength)
	sessionBytes, hasSession := getBytes(p, "session", config.MaxCardLength)
	if !hasCard || !hasSession {
		return nil, nil, false
	}
	card, cardErr := e2e.OpenCard(cardBytes)
	session, sessionErr := e2e.OpenAnnouncement(sessionBytes)
	return card, session, cardErr == nil && sessionErr == nil && card.Key == session.Key
}

// announced tells the others about the new key of a device. Offers that wait
// for it have to be sealed again.
func (s *Server) announced(deviceID string) {
	s.peersChanged(deviceID)
	offers, err := s.store.PendingResumableOffers(deviceID)
	if err != nil {
		log.Printf("[%s] Failed to read offers: %v", isoNow(), err)
	}
	for i := range offers {
		s.v2Changed(&offers[i])
	}
}
