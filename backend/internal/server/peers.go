package server

import (
	"log"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
)

// peersChanged tells everybody who may send to a device to read its peers
// again. The event is only a hint and carries no data: a device that misses it
// reads the list after connecting.
func (s *Server) peersChanged(deviceID string) {
	companions, err := s.store.Companions(deviceID)
	var allowed []string
	if err == nil {
		allowed, err = s.store.AllowedSenders(deviceID)
	}
	if err != nil {
		log.Printf("[%s] Failed to read who sees %s: %v", isoNow(), deviceID, err)
		return
	}
	for _, watcher := range companions {
		s.emitToDevice(watcher, "peers-changed", map[string]any{})
	}
	s.tellInterested(allowed, deviceID)
}

// tellInterested tells devices about an owner that they want to send to. A
// device that does not care hears nothing, so strangers cannot disturb it.
func (s *Server) tellInterested(devices []string, owner string) {
	for _, id := range devices {
		if device := s.online[id]; device != nil && device.interests[owner] {
			s.emitTo(device.SID, "peers-changed", map[string]any{})
		}
	}
}

// deviceIDs reads a list of devices that a client may choose freely.
func deviceIDs(p map[string]any) ([]string, bool) {
	raw, isList := p["deviceIds"].([]any)
	if !isList || len(raw) > config.KnownDevices {
		return nil, false
	}
	ids := make([]string, len(raw))
	for i, value := range raw {
		id, isString := value.(string)
		if !isString || !v2IDPattern.MatchString(id) {
			return nil, false
		}
		ids[i] = id
	}
	return ids, true
}

func (s *Server) registerPeerHandlers(sock *socket.Socket, sid string) {
	// Everybody that this device may send to, with the card of each and the
	// session key of those that are connected. It names the devices that it knows
	// without a group.
	s.handle(sock, sid, "get-peers", "peers", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		asked, ok := deviceIDs(p)
		if !ok {
			ackFail(ack, "invalid", "Invalid list of devices")
			return
		}
		d.interests = map[string]bool{}
		for _, id := range asked {
			d.interests[id] = true
		}
		peers, err := s.store.Peers(d.DeviceID, asked)
		if err != nil {
			ackStorage(ack, err)
			return
		}
		list := []any{}
		for _, peer := range peers {
			entry := map[string]any{"card": b64(peer.Card), "session": nil}
			if device := s.online[peer.DeviceID]; device != nil {
				entry["session"] = b64(device.Session.Bytes)
			}
			list = append(list, entry)
		}
		ackResponse(ack, map[string]any{"success": true, "peers": list})
	})

	// The whole list of devices that may send to this one without a group. It
	// only stops strangers early; the device itself decides.
	s.handle(sock, sid, "allow-senders", "allowSenders", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		senders, ok := deviceIDs(p)
		if !ok {
			ackFail(ack, "invalid", "Invalid list of devices")
			return
		}
		changed, err := s.store.SetAllowedSenders(d.DeviceID, senders)
		if err != nil {
			ackStorage(ack, err)
			return
		}
		ackSuccess(ack)
		s.tellInterested(changed, d.DeviceID)
		if len(changed) > 0 {
			s.sweepV2()
		}
	})
}
