package server

import (
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
)

func (s *Server) registerMessageHandlers(sock *socket.Socket, sid string) {
	// A sealed message for one device. The relay cannot read it and keeps
	// nothing of it: a device that is offline gets nothing.
	s.handle(sock, sid, "message", "message", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		target, _ := getString(p, "to")
		sealed, ok := extractChunkBytes(p["chunk"])
		isAnswer, _ := p["answer"].(bool)
		if !ok || len(sealed) == 0 || target == "" {
			ackFail(ack, "invalid", "Invalid message")
			return
		}
		route, err := s.store.Route(d.DeviceID, target)
		if err != nil {
			ackStorage(ack, err)
			return
		}
		if sent, ok := s.answers[[2]string{target, d.DeviceID}]; route == "" && isAnswer && ok && time.Since(sent) < config.AnswerValidity {
			route = "answer"
		}
		if route == "" {
			ackFail(ack, "not_authorized", "The other device does not accept content from this one")
			return
		}
		receiver := s.online[target]
		if receiver == nil {
			ackFail(ack, "offline", "The other device is not connected")
			return
		}
		if session, _ := getString(p, "session"); session != receiver.sessionName() {
			ackFail(ack, "stale_session", "The other device has a new key")
			return
		}
		// The receiver may not see the sender among its peers, but it needs the key
		// of the sender for its answer.
		if receiver.meter.waiting() > config.MostUnsent {
			ackRetry(ack, "capacity", "The other device has a slow connection", 1000)
			return
		}
		s.emitTo(receiver.SID, "message", map[string]any{"chunk": sealed, "card": b64(d.Card.Bytes), "session": b64(d.Session.Bytes)})
		if !isAnswer {
			s.answers[[2]string{d.DeviceID, target}] = time.Now()
			s.store.LogText(route, d.DeviceID, target, len(sealed))
		}
		ackSuccess(ack)
	})
}

// sessionName names the key that a device wants content sealed to now.
func (d *authenticatedDevice) sessionName() string { return b64(d.Session.Session[:]) }
