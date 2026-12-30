package server

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"log"
	"regexp"
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/store"
)

var v2IDPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// v2IdleChunk is how long a staged chunk may wait before another transfer may
// take its memory.
const v2IdleChunk = 30 * time.Second

// v2Chunk is one staged chunk. It stays until the receiver reports it as
// durable, so a receiver that restarts can pull it again.
type v2Chunk struct {
	data   []byte
	staged time.Time
}

// v2LANOffer is a direct offer that only the receiver can read. It is never
// persisted: after a relay restart the transfer continues over the relay.
type v2LANOffer struct{ sealed, lease string }

// v2Waiter is a parked request, answered when the transfer changes.
type v2Waiter struct {
	device, socket string
	ack            socket.Ack
	index          int64  // awaited chunk, or -1 for a status request
	version        string // state the client already knows
	timer          *time.Timer
	done           bool
}

// v2Live is the volatile part of an open transfer.
type v2Live struct {
	chunks    map[int64]*v2Chunk
	moved     time.Time // last new chunk or receipt
	evictions int
	lan       *v2LANOffer
	senderIP  string
	blocked   string // why the relay refused to carry the file
	// Bytes that went out to the receiver, and how many of them are not in
	// the usage of the sender yet.
	sender            string
	served, uncounted int64
	waiters           []*v2Waiter
}

func newV2Boot() string {
	b := make([]byte, 6)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return hex.EncodeToString(b)
}

func v2Count(size int64) int64 { return (size + config.ChunkSize - 1) / config.ChunkSize }

// v2Length is the length of an encrypted chunk, or 0 behind the end.
func v2Length(size, index int64) int64 {
	if index < 0 || index >= v2Count(size) {
		return 0
	}
	if index == v2Count(size)-1 {
		return size - index*config.ChunkSize + config.ChunkOverhead
	}
	return config.ChunkSize + config.ChunkOverhead
}

// v2Rest is how much the relay has to carry for the rest of a file.
func v2Rest(t *store.ResumableTransfer) int64 {
	return t.Size - t.Confirmed() + (v2Count(t.Size)-t.NextChunk)*config.ChunkOverhead
}

func (s *Server) v2LiveFor(id string) *v2Live {
	live := s.v2Live[id]
	if live == nil {
		live = &v2Live{chunks: map[int64]*v2Chunk{}}
		s.v2Live[id] = live
	}
	return live
}

func (s *Server) v2DropChunk(live *v2Live, index int64) {
	if chunk := live.chunks[index]; chunk != nil {
		s.v2Buffered -= int64(len(chunk.data))
		delete(live.chunks, index)
	}
}

// v2Release frees everything volatile once a transfer is no longer open.
// Parked requests must be answered first.
func (s *Server) v2Release(id string) {
	live := s.v2Live[id]
	if live == nil {
		return
	}
	s.v2SaveUsage(live)
	for index := range live.chunks {
		s.v2DropChunk(live, index)
	}
	delete(s.v2Live, id)
}

// v2Role re-checks the original authorization on every action. It resolves
// stable identities, not connections: a disconnect changes nothing, whereas a
// removal ends the transfer. How a transfer ended may be read without it.
func (s *Server) v2Role(t *store.ResumableTransfer, id string) string {
	if t == nil || (id != t.SenderID && id != t.ReceiverID) {
		return ""
	}
	if t.Open() {
		var err error
		valid := false
		switch t.Route {
		case "paired":
			var group, sender, receiver int64
			group, sender, receiver, err = s.store.SharedGroup(t.SenderID, t.ReceiverID)
			valid = group == t.GroupID && sender == t.SenderMembershipID && receiver == t.ReceiverMembershipID
		case "known":
			var entry int64
			entry, err = s.store.KnownAuthorization(t.SenderID, t.ReceiverID)
			valid = entry == t.AuthorizationID
		case "one-time":
			valid, err = s.store.OneTimeAuthorization(t.AuthorizationID, t.SenderID, t.ReceiverID)
		}
		if err != nil || !valid {
			return ""
		}
	}
	if id == t.SenderID {
		return "sender"
	}
	return "receiver"
}

// v2Stale reports whether the receiver can no longer open an offer, because it
// has started again since.
func (s *Server) v2Stale(t *store.ResumableTransfer) bool {
	receiver := s.online[t.ReceiverID]
	return t.Phase == store.PhaseOffered && receiver != nil && receiver.sessionName() != t.Session
}

// v2State is the snapshot every transfer command answers with. epoch changes
// when the relay lost staged chunks, so the sender must stage them again.
// version changes whenever a parked status request would be answered.
func (s *Server) v2State(t *store.ResumableTransfer, role string) map[string]any {
	live := s.v2Live[t.ID]
	evictions, lanActive, lease := 0, false, ""
	if live != nil {
		evictions = live.evictions
		lanActive = live.lan != nil && t.Phase == store.PhaseAccepted
	}
	if lanActive {
		lease = live.lan.lease
	}
	blocked, stale := s.v2Blocked(t), s.v2Stale(t)
	epoch := fmt.Sprintf("%s.%d", s.v2Boot, evictions)
	state := map[string]any{
		"success": true, "transferId": t.ID, "phase": t.Phase,
		"senderDeviceId": t.SenderID, "receiverDeviceId": t.ReceiverID, "fileSize": t.Size,
		"route": t.Route, "transport": t.Transport,
		"nextChunk": t.NextChunk, "window": config.TransferWindow, "expiresAt": t.ExpiresAt,
		"lanActive": lanActive, "epoch": epoch, "stale": stale,
		"version": fmt.Sprintf("%s:%s:%d:%s:%s:%t", epoch, t.Phase, t.NextChunk, lease, blocked, stale),
	}
	if blocked != "" {
		state["blocked"], state["blockedText"] = blocked, s.quota.explain(blocked)
	}
	if lanActive && role == "receiver" {
		state["lan"] = map[string]any{"lease": live.lan.lease, "sealed": live.lan.sealed}
	}
	if role == "sender" && len(t.Receipt) > 0 {
		state["receipt"] = b64(t.Receipt)
	}
	return state
}

// v2Answer replies to a parked request if the current state satisfies it, or
// unconditionally when force is set.
func (s *Server) v2Answer(t *store.ResumableTransfer, role string, w *v2Waiter, force bool) bool {
	if role == "" {
		ackFail(w.ack, "unavailable", "Transfer unavailable")
		return true
	}
	state := s.v2State(t, role)
	if w.index < 0 {
		if force || state["version"] != w.version {
			ackResponse(w.ack, state)
			return true
		}
		return false
	}
	if live := s.v2Live[t.ID]; live != nil && t.Phase == store.PhaseAccepted {
		if chunk := live.chunks[w.index]; chunk != nil {
			size := int64(len(chunk.data))
			// Repeating a pull is only meant for an interruption.
			if live.served+size > 2*(t.Size+v2Count(t.Size)*config.ChunkOverhead)+config.TransferWindow*(config.ChunkSize+config.ChunkOverhead) {
				ackFail(w.ack, "capacity", "This transfer has used too much relay traffic")
				return true
			}
			// Requests that were parked together can ask for a lot at once.
			if receiver := s.online[t.ReceiverID]; receiver != nil && receiver.meter.waiting() > config.MostUnsent {
				ackRetry(w.ack, "capacity", "This connection is too slow for so many answers", 1000)
				return true
			}
			s.v2Served(t, live, size)
			state["chunkIndex"] = w.index
			state["chunk"] = chunk.data
			ackResponse(w.ack, state)
			return true
		}
	}
	if force || t.Phase != store.PhaseAccepted || w.index < t.NextChunk || state["lanActive"] == true {
		ackResponse(w.ack, state)
		return true
	}
	return false
}

// v2Park answers now or keeps the request until the transfer changes.
func (s *Server) v2Park(t *store.ResumableTransfer, role string, w *v2Waiter, wait time.Duration) {
	if s.v2Answer(t, role, w, wait <= 0 || !t.Open()) {
		return
	}
	live := s.v2LiveFor(t.ID)
	if len(live.waiters) >= 4*config.TransferWindow {
		s.v2Answer(t, role, w, true)
		return
	}
	live.waiters = append(live.waiters, w)
	id := t.ID
	w.timer = time.AfterFunc(wait, func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if w.done {
			return
		}
		w.done = true
		if live := s.v2Live[id]; live != nil {
			live.waiters = withoutDone(live.waiters)
		}
		current, err := s.store.GetResumableTransfer(id)
		if err != nil {
			ackFail(w.ack, "storage", "Transfer storage unavailable")
			return
		}
		s.v2Answer(current, s.v2Role(current, w.device), w, true)
	})
}

func withoutDone(waiters []*v2Waiter) []*v2Waiter {
	var kept []*v2Waiter
	for _, w := range waiters {
		if !w.done {
			kept = append(kept, w)
		}
	}
	return kept
}

// v2Changed answers parked requests after any change and releases a transfer
// that is no longer open.
func (s *Server) v2Changed(t *store.ResumableTransfer) {
	live := s.v2Live[t.ID]
	if live == nil {
		return
	}
	roles := map[string]string{}
	for _, w := range live.waiters {
		role, known := roles[w.device]
		if !known {
			role = s.v2Role(t, w.device)
			roles[w.device] = role
		}
		if s.v2Answer(t, role, w, !t.Open()) {
			w.done = true
			w.timer.Stop()
		}
	}
	live.waiters = withoutDone(live.waiters)
	if !t.Open() {
		s.v2Release(t.ID)
	}
}

// v2DropSocket forgets the parked requests of a closed connection.
func (s *Server) v2DropSocket(sid string) {
	for _, live := range s.v2Live {
		for _, w := range live.waiters {
			if w.socket == sid {
				w.done = true
				w.timer.Stop()
			}
		}
		live.waiters = withoutDone(live.waiters)
	}
}

// v2OffersChanged tells a receiver to read its pending offers again. The event
// carries no data: a client that misses it reads the list after reconnecting.
func (s *Server) v2OffersChanged(receiverID string) {
	s.emitToDevice(receiverID, "transfer-v2-offers", map[string]any{})
}

// v2DropIdle frees the chunks of transfers that stand still. The new epoch
// tells a sender that is still there to stage them again.
func (s *Server) v2DropIdle() {
	limit := time.Now().Add(-config.TransferIdleBuffer)
	for id, live := range s.v2Live {
		if len(live.chunks) == 0 || live.moved.After(limit) {
			continue
		}
		for index := range live.chunks {
			s.v2DropChunk(live, index)
		}
		live.evictions++
		if t, err := s.store.GetResumableTransfer(id); err == nil && t != nil {
			s.v2Changed(t)
		}
	}
}

// sweepV2 applies expiry and revocation, and frees idle memory. It runs
// periodically and after every membership or policy change.
func (s *Server) sweepV2() {
	closed, err := s.store.SweepResumableTransfers()
	if err != nil {
		log.Printf("[%s] Transfer sweep failed: %v", isoNow(), err)
	}
	for i := range closed {
		before := closed[i]
		if after, err := s.store.GetResumableTransfer(before.ID); err == nil && after != nil {
			s.v2Changed(after)
		}
		s.v2Release(before.ID)
		if before.Phase == store.PhaseOffered {
			s.v2OffersChanged(before.ReceiverID)
		}
	}
	s.v2DropIdle()
}

func (s *Server) saveV2(ack socket.Ack, current *store.ResumableTransfer, next store.ResumableTransfer) bool {
	ok, err := s.store.UpdateResumableTransfer(*current, next)
	if err != nil || !ok {
		ackFail(ack, "storage", "Transfer state changed or storage unavailable")
		return false
	}
	*current = next
	return true
}

// v2Renew moves the idle deadline of a transfer that is making progress. It
// never comes earlier than it was: the transfer could be over at once.
func (s *Server) v2Renew(t *store.ResumableTransfer) {
	idle := s.transferTimeout
	if t.Size > config.MaxRelayFileSize || s.v2Blocked(t) != "" {
		idle = config.DirectTransferTimeout
	} else if t.NextChunk == v2Count(t.Size) {
		idle += time.Duration(t.Size/config.VerifyRate) * time.Second
	}
	deadline := min(time.Now().Add(idle).UnixMilli(), t.CreatedAt+config.TransferMaxLifetime.Milliseconds())
	if t.Phase == store.PhaseAccepted && t.NextChunk > 0 {
		deadline = max(deadline, t.ExpiresAt)
	}
	t.ExpiresAt = deadline
}

func (s *Server) v2Finish(ack socket.Ack, t *store.ResumableTransfer, phase string) bool {
	next := *t
	next.Phase = phase
	keep := config.TransferReceiptRetention
	if len(next.Receipt) > 0 {
		keep = config.SignedReceiptRetention
	}
	next.ExpiresAt, next.Sealed = time.Now().Add(keep).UnixMilli(), nil
	if !s.saveV2(ack, t, next) {
		return false
	}
	s.v2Changed(t)
	return true
}

// v2MakeRoom frees memory for one more chunk of the given transfer. Idle
// chunks go first. A transfer without buffered chunks may also take one from
// the largest holder, so a full buffer never blocks it completely.
func (s *Server) v2MakeRoom(id string, size int64) bool {
	for s.v2Buffered+size > s.v2Budget {
		var victim *v2Live
		var victimID string
		index, oldest := int64(-1), time.Now().Add(-v2IdleChunk)
		for other, live := range s.v2Live {
			if other == id {
				continue
			}
			for i, chunk := range live.chunks {
				if chunk.staged.Before(oldest) {
					victim, victimID, index, oldest = live, other, i, chunk.staged
				}
			}
		}
		if victim == nil {
			if len(s.v2LiveFor(id).chunks) > 0 {
				return false
			}
			for other, live := range s.v2Live {
				if other != id && len(live.chunks) > 1 && (victim == nil || len(live.chunks) > len(victim.chunks)) {
					victim, victimID = live, other
				}
			}
			if victim == nil {
				return false
			}
			for i := range victim.chunks {
				if i > index {
					index = i
				}
			}
		}
		s.v2DropChunk(victim, index)
		victim.evictions++
		if t, err := s.store.GetResumableTransfer(victimID); err == nil && t != nil {
			s.v2Changed(t)
		}
	}
	return true
}

func v2Wait(p map[string]any) time.Duration {
	ms, ok := toSafeInt(p["waitMs"])
	if !ok || ms <= 0 {
		return 0
	}
	if ms > config.TransferMaxWait.Milliseconds() {
		return config.TransferMaxWait
	}
	return time.Duration(ms) * time.Millisecond
}

func (s *Server) registerTransferV2(sock *socket.Socket, sid string) {
	handle := func(op, limit string, fn func(map[string]any, socket.Ack, *authenticatedDevice)) {
		s.handle(sock, sid, "transfer-v2-"+op, limit, fn)
	}

	handle("offer", "v2Offer", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		s.v2Offer(p, ack, d)
	})

	handle("list", "v2List", func(_ map[string]any, ack socket.Ack, d *authenticatedDevice) {
		pending, err := s.store.PendingResumableOffers(d.DeviceID)
		if err != nil {
			ackFail(ack, "storage", "Transfer storage unavailable")
			return
		}
		offers := []any{}
		for i := range pending {
			// The sender seals a stale one again as soon as it hears about it.
			if s.v2Role(&pending[i], d.DeviceID) == "receiver" && !s.v2Stale(&pending[i]) {
				offer := s.v2State(&pending[i], "receiver")
				offer["sealed"] = b64(pending[i].Sealed)
				if sender := s.online[pending[i].SenderID]; sender != nil {
					offer["card"] = b64(sender.Card.Bytes)
				}
				offers = append(offers, offer)
			}
		}
		ackResponse(ack, map[string]any{"success": true, "offers": offers})
	})

	handle("usage", "v2usage", func(_ map[string]any, ack socket.Ack, d *authenticatedDevice) {
		s.handleRelayUsage(ack, d)
	})

	operations := map[string]struct {
		limit string
		run   func(p map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool
	}{
		"accept":       {"v2Control", s.v2Accept},
		"reject":       {"v2Control", s.v2Reject},
		"cancel":       {"v2Control", s.v2Cancel},
		"finish":       {"v2Control", s.v2Complete},
		"receipt-ack":  {"v2Control", s.v2ReceiptAck},
		"put":          {"v2put", s.v2Put},
		"ack":          {"v2ack", s.v2Ack},
		"lan-start":    {"v2Control", s.v2LANStart},
		"lan-fallback": {"v2Control", s.v2LANFallback},
		"lan-ack":      {"v2ack", s.v2LANAck},
		"relay-start":  {"v2Control", s.v2RelayStart},
	}
	load := func(p map[string]any, ack socket.Ack, d *authenticatedDevice) (*store.ResumableTransfer, string) {
		id, _ := getString(p, "transferId")
		if !v2IDPattern.MatchString(id) {
			ackFail(ack, "invalid", "Invalid transfer ID")
			return nil, ""
		}
		t, err := s.store.GetResumableTransfer(id)
		if err != nil {
			ackFail(ack, "storage", "Transfer storage unavailable")
			return nil, ""
		}
		role := s.v2Role(t, d.DeviceID)
		if role == "" {
			ackFail(ack, "unavailable", "Transfer unavailable")
		}
		return t, role
	}
	for name, operation := range operations {
		handle(name, operation.limit, func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
			if t, role := load(p, ack, d); role != "" && operation.run(p, ack, t, role) {
				ackResponse(ack, s.v2State(t, role))
			}
		})
	}

	// status and pull may be parked: the relay answers as soon as there is
	// something new instead of being polled.
	handle("status", "v2status", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		t, role := load(p, ack, d)
		if role == "" {
			return
		}
		// While the devices look for each other there is no progress. The
		// receiver's status request then keeps the transfer alive.
		if live := s.v2Live[t.ID]; role == "receiver" && live != nil && live.lan != nil && t.Phase == store.PhaseAccepted {
			next := *t
			s.v2Renew(&next)
			if next.ExpiresAt-t.ExpiresAt > time.Minute.Milliseconds() && !s.saveV2(ack, t, next) {
				return
			}
		}
		version, known := getString(p, "version")
		wait := v2Wait(p)
		if !known {
			wait = 0
		}
		s.v2Park(t, role, &v2Waiter{device: d.DeviceID, socket: sid, ack: ack, index: -1, version: version}, wait)
	})
	handle("pull", "v2pull", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		t, role := load(p, ack, d)
		if role == "" {
			return
		}
		index, ok := toSafeInt(p["chunkIndex"])
		if role != "receiver" || t.Phase == store.PhaseOffered || !ok || v2Length(t.Size, index) == 0 || index >= t.NextChunk+config.TransferWindow {
			ackFail(ack, "invalid", "Cannot pull this chunk")
			return
		}
		s.v2Park(t, role, &v2Waiter{device: d.DeviceID, socket: sid, ack: ack, index: index}, v2Wait(p))
	})
}

// v2Offer stores an offer that only its receiver can read. The sender repeats
// it with the same ID to seal it for a new key of the receiver.
func (s *Server) v2Offer(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
	id, _ := getString(p, "transferId")
	target, _ := getString(p, "targetDeviceId")
	route, _ := getString(p, "route")
	session, _ := getString(p, "session")
	size, ok := toSafeInt(p["fileSize"])
	sealed, hasOffer := getBytes(p, "sealed", config.MaxSealedOffer)
	if !v2IDPattern.MatchString(id) || !ok || size <= 0 || size > config.MaxFileSize || !hasOffer || len(session) > 64 {
		ackFail(ack, "invalid", "Invalid transfer offer")
		return
	}
	old, err := s.store.GetResumableTransfer(id)
	if err != nil {
		ackStorage(ack, err)
		return
	}
	if old != nil && (s.v2Role(old, d.DeviceID) != "sender" || old.ReceiverID != target || old.Route != route || old.Size != size) {
		ackFail(ack, "conflict", "Transfer ID conflict")
		return
	}
	if receiver := s.online[target]; receiver != nil && receiver.sessionName() != session && (old == nil || old.Phase == store.PhaseOffered) {
		ackFail(ack, "stale_session", "The other device has a new key")
		return
	}
	if old != nil {
		if old.Phase == store.PhaseOffered && old.Session != session {
			changed, err := s.store.ResealOffer(id, sealed, session)
			if err != nil {
				ackStorage(ack, err)
				return
			}
			if changed {
				old.Sealed, old.Session = sealed, session
				s.v2Changed(old)
				s.v2OffersChanged(target)
			}
		}
		ackResponse(ack, s.v2State(old, "sender"))
		return
	}
	if target == "" || target == d.DeviceID {
		ackFail(ack, "invalid", "Invalid transfer target")
		return
	}
	now := time.Now()
	t := store.ResumableTransfer{ID: id, SenderID: d.DeviceID, ReceiverID: target, Size: size, Sealed: sealed, Session: session,
		Phase: store.PhaseOffered, Route: route, Transport: "relay", CreatedAt: now.UnixMilli(), ExpiresAt: now.Add(s.offerTimeout).UnixMilli()}
	switch route {
	case "paired":
		t.GroupID, t.SenderMembershipID, t.ReceiverMembershipID, err = s.store.SharedGroup(d.DeviceID, target)
		if err != nil || t.GroupID == 0 {
			ackFail(ack, "not_authorized", "The other device is not in the group")
			return
		}
	case "known":
		t.AuthorizationID, err = s.store.KnownAuthorization(d.DeviceID, target)
		if err != nil || t.AuthorizationID == 0 {
			ackFail(ack, "not_authorized", "The other device has not saved this one")
			return
		}
	case "one-time":
		code, _ := getString(p, "oneTimeCode")
		claim, err := s.store.ClaimedOneTimeCode(code, d.DeviceID, target)
		if err != nil || claim == nil {
			ackFail(ack, string(store.OfferClaimInvalid), "The one-time code is over")
			return
		}
		t.AuthorizationID = claim.ID
	default:
		ackFail(ack, "invalid", "Invalid transfer route")
		return
	}
	open := 0
	for _, live := range s.v2Live {
		if live.senderIP == d.IP {
			open++
		}
	}
	if open >= config.TransferMaxOpenPerIP {
		ackFail(ack, string(store.OfferSenderBusy), "Too many open transfers from this network")
		return
	}
	result, err := s.store.CreateResumableTransfer(t)
	if err != nil {
		log.Printf("[%s] Cannot store transfer offer: %v", isoNow(), err)
		ackFail(ack, "storage", "Transfer storage unavailable")
		return
	}
	switch result {
	case store.OfferCreated:
	case store.OfferSenderBusy:
		ackFail(ack, string(result), "Too many open transfers")
		return
	case store.OfferReceiverBusy:
		ackFail(ack, string(result), "The receiver has too many unanswered offers")
		return
	case store.OfferClaimInvalid:
		ackFail(ack, string(result), "One-time code claim unavailable")
		return
	default:
		ackFail(ack, string(result), "The relay is at capacity")
		return
	}
	s.v2LiveFor(id).senderIP = d.IP
	ackResponse(ack, s.v2State(&t, "sender"))
	s.v2OffersChanged(target)
}

func (s *Server) v2Accept(_ map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	if role != "receiver" || !t.Open() {
		ackFail(ack, "state", "Cannot accept a transfer that is "+t.Phase)
		return false
	}
	if t.Phase == store.PhaseOffered {
		next := *t
		next.Phase = store.PhaseAccepted
		s.v2Renew(&next)
		if !s.saveV2(ack, t, next) {
			return false
		}
		s.v2Changed(t)
	}
	return true
}

func (s *Server) v2Reject(_ map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	if role != "receiver" || t.Phase == store.PhaseAccepted || t.Phase == store.PhaseCompleted {
		ackFail(ack, "state", "Cannot reject a transfer that is "+t.Phase)
		return false
	}
	// Rejecting an offer that is already gone is what the caller wanted.
	return t.Phase != store.PhaseOffered || s.v2Finish(ack, t, store.PhaseRejected)
}

func (s *Server) v2Cancel(_ map[string]any, ack socket.Ack, t *store.ResumableTransfer, _ string) bool {
	if t.Phase == store.PhaseCompleted {
		ackFail(ack, "state", "Transfer already completed")
		return false
	}
	if !t.Open() {
		return true
	}
	offered := t.Phase == store.PhaseOffered
	if !s.v2Finish(ack, t, store.PhaseCancelled) {
		return false
	}
	if offered {
		s.v2OffersChanged(t.ReceiverID)
	}
	return true
}

// v2Complete takes the last word of the receiver. The relay cannot check the
// signed receipt, so it keeps it for the sender.
func (s *Server) v2Complete(p map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	receipt, ok := getBytes(p, "receipt", 1024)
	failed, _ := p["failed"].(bool)
	if role != "receiver" || !ok {
		ackFail(ack, "invalid", "Invalid receipt")
		return false
	}
	if t.Phase == store.PhaseCompleted {
		return true
	}
	if t.Phase != store.PhaseAccepted || t.NextChunk != v2Count(t.Size) {
		ackFail(ack, "state", "Transfer not ready for completion")
		return false
	}
	t.Receipt = receipt
	if failed {
		return s.v2Finish(ack, t, store.PhaseCancelled)
	}
	return s.v2Finish(ack, t, store.PhaseCompleted)
}

// v2ReceiptAck deletes a receipt after the sender has checked and stored it.
func (s *Server) v2ReceiptAck(_ map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	if role != "sender" || t.Open() {
		ackFail(ack, "state", "There is no receipt")
		return false
	}
	if len(t.Receipt) == 0 {
		return true
	}
	next := *t
	next.Receipt, next.ExpiresAt = []byte{}, time.Now().Add(config.TransferReceiptRetention).UnixMilli()
	return s.saveV2(ack, t, next)
}

func (s *Server) v2Put(p map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	index, ok := toSafeInt(p["chunkIndex"])
	data, valid := extractChunkBytes(p["chunk"])
	if role != "sender" || !ok || !valid || v2Length(t.Size, index) == 0 || int64(len(data)) != v2Length(t.Size, index) {
		ackFail(ack, "invalid", "Invalid chunk")
		return false
	}
	// The receiver already has this chunk, or the transfer ended: the state
	// tells the sender.
	if t.Phase != store.PhaseOffered && (t.Phase != store.PhaseAccepted || index < t.NextChunk) {
		return true
	}
	live := s.v2LiveFor(t.ID)
	if t.Phase != store.PhaseAccepted || live.lan != nil || index >= t.NextChunk+config.TransferWindow {
		ackFail(ack, "state", "Cannot stage this chunk now")
		return false
	}
	if !s.v2Admit(ack, t) {
		return false
	}
	// The first bytes stay. A repetition has another nonce, so it looks new.
	if live.chunks[index] != nil {
		return true
	}
	if !s.v2MakeRoom(t.ID, int64(len(data))) {
		ackRetry(ack, "capacity", "Relay buffer is full", 500)
		return false
	}
	live.moved = time.Now()
	live.chunks[index] = &v2Chunk{data: append([]byte(nil), data...), staged: live.moved}
	s.v2Buffered += int64(len(data))
	s.v2Changed(t)
	return true
}

// v2Ack records how many chunks the receiver has written and synced. The
// receiver is the only authority on that, so a cursor also stands when the
// relay restarted and no longer holds the chunks.
func (s *Server) v2Ack(p map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	cursor, ok := toSafeInt(p["nextChunk"])
	if role != "receiver" || !ok || cursor < 0 || cursor > v2Count(t.Size) || cursor > t.NextChunk+config.TransferWindow {
		ackFail(ack, "invalid", "Invalid receipt")
		return false
	}
	if t.Phase == store.PhaseOffered {
		ackFail(ack, "state", "Transfer is not accepted")
		return false
	}
	if t.Phase != store.PhaseAccepted || cursor <= t.NextChunk {
		return true
	}
	next := *t
	next.NextChunk = cursor
	return s.v2Advance(ack, t, next)
}

// v2Advance stores a new receipt of the receiver and frees what it covers.
func (s *Server) v2Advance(ack socket.Ack, t *store.ResumableTransfer, next store.ResumableTransfer) bool {
	s.v2Renew(&next)
	if !s.saveV2(ack, t, next) {
		return false
	}
	live := s.v2LiveFor(t.ID)
	live.moved = time.Now()
	for index := range live.chunks {
		if index < t.NextChunk {
			s.v2DropChunk(live, index)
		}
	}
	if t.NextChunk == v2Count(t.Size) {
		live.lan = nil
	}
	s.v2Changed(t)
	return true
}

func (s *Server) v2LANStart(p map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	lease, _ := getString(p, "lease")
	sealed, ok := getBytes(p, "sealed", 1024)
	if role != "sender" || !ok || len(lease) == 0 || len(lease) > 64 {
		ackFail(ack, "invalid", "Invalid LAN negotiation")
		return false
	}
	if t.Phase != store.PhaseAccepted || t.NextChunk == v2Count(t.Size) {
		ackFail(ack, "state", "Nothing is left to send directly")
		return false
	}
	live := s.v2LiveFor(t.ID)
	if live.lan != nil && live.lan.lease == lease {
		return true
	}
	// The sender decides on the way. What it staged before is not needed.
	if len(live.chunks) > 0 {
		for index := range live.chunks {
			s.v2DropChunk(live, index)
		}
		live.evictions++
	}
	live.lan = &v2LANOffer{sealed: b64(sealed), lease: lease}
	s.v2Changed(t)
	return true
}

func (s *Server) v2LANFallback(p map[string]any, ack socket.Ack, t *store.ResumableTransfer, _ string) bool {
	lease, _ := getString(p, "lease")
	if live := s.v2Live[t.ID]; live != nil && live.lan != nil {
		// A newer attempt of the sender goes on.
		if live.lan.lease == lease {
			live.lan = nil
			s.v2Changed(t)
		}
	}
	return true
}

// v2LANAck records how much of the file the receiver has written and synced
// from a direct connection. The transfer continues there after an
// interruption, on either way. The receipt stands even if a relay restart
// forgot the direct attempt. These bytes never count as relay traffic.
func (s *Server) v2LANAck(p map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	cursor, ok := toSafeInt(p["nextChunk"])
	if role != "receiver" || !ok || cursor < 0 || cursor > v2Count(t.Size) || t.Phase == store.PhaseOffered {
		ackFail(ack, "invalid", "Invalid LAN receipt")
		return false
	}
	if t.Phase != store.PhaseAccepted || cursor <= t.NextChunk {
		return true
	}
	next := *t
	next.NextChunk = cursor
	next.Direct += next.Confirmed() - t.Confirmed()
	if cursor == v2Count(t.Size) {
		next.Transport = "lan"
	}
	return s.v2Advance(ack, t, next)
}

// v2RelayStart asks for the relay before the sender uploads anything.
func (s *Server) v2RelayStart(_ map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	if live := s.v2Live[t.ID]; role != "sender" || t.Phase != store.PhaseAccepted || (live != nil && live.lan != nil) {
		ackFail(ack, "state", "Cannot use the relay now")
		return false
	}
	return s.v2Admit(ack, t)
}
