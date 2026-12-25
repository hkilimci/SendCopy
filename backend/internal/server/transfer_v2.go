package server

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"log"
	"regexp"
	"strings"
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

// v2LANOffer holds ephemeral LAN credentials. They are never persisted: after
// a relay restart the transfer continues over the relay.
type v2LANOffer struct {
	addresses    []any
	token, lease string
}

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

func v2Length(size, index int64) int64 {
	if index < 0 || index >= v2Count(size) {
		return 0
	}
	if index == v2Count(size)-1 {
		return size - index*config.ChunkSize
	}
	return config.ChunkSize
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

type v2Membership struct{ group, sender, receiver int64 }

// v2Group resolves stable, authenticated paired identities, not socket IDs.
// A disconnect preserves membership, whereas removal or leaving blocks future
// data. Known-device policies do not apply: a group is what lets its devices
// send to each other without a question.
func (s *Server) v2Group(senderID, receiverID string) (v2Membership, bool) {
	if senderID == receiverID || senderID == "" || receiverID == "" {
		return v2Membership{}, false
	}
	a, err := s.store.GetDeviceByDeviceID(senderID)
	if err != nil || a == nil || a.PublicKey == nil || *a.PublicKey == "" {
		return v2Membership{}, false
	}
	b, err := s.store.GetDeviceByDeviceID(receiverID)
	if err != nil || b == nil || b.PublicKey == nil || *b.PublicKey == "" || a.GroupID != b.GroupID {
		return v2Membership{}, false
	}
	return v2Membership{group: a.GroupID, sender: a.ID, receiver: b.ID}, true
}

// v2Role re-checks the original authorization on every action.
func (s *Server) v2Role(t *store.ResumableTransfer, id string) string {
	if t == nil || (id != t.SenderID && id != t.ReceiverID) {
		return ""
	}
	switch t.Route {
	case "paired":
		group, ok := s.v2Group(t.SenderID, t.ReceiverID)
		if !ok || group.group != t.GroupID || group.sender != t.SenderMembershipID || group.receiver != t.ReceiverMembershipID {
			return ""
		}
	case "known":
		auth, err := s.store.KnownFileAuthorization(t.SenderID, t.ReceiverID)
		if err != nil || auth == 0 || auth != t.AuthorizationID {
			return ""
		}
	case "one-time":
		// The code is consumed with the transfer, but both participants may
		// still read the terminal receipt.
		if t.Open() {
			valid, err := s.store.OneTimeFileAuthorization(t.AuthorizationID, t.SenderID, t.ReceiverID)
			if err != nil || !valid {
				return ""
			}
		}
	default:
		return ""
	}
	if id == t.SenderID {
		return "sender"
	}
	return "receiver"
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
	blocked := s.v2Blocked(t)
	epoch := fmt.Sprintf("%s.%d", s.v2Boot, evictions)
	state := map[string]any{
		"success": true, "transferId": t.ID, "phase": t.Phase,
		"senderDeviceId": t.SenderID, "senderDeviceName": t.SenderName, "receiverDeviceId": t.ReceiverID,
		"fileName": t.FileName, "fileSize": t.Size, "sha256": t.SHA256,
		"route": t.Route, "transport": t.Transport,
		"nextChunk": t.NextChunk, "window": config.TransferWindow, "expiresAt": t.ExpiresAt,
		"lanActive": lanActive, "epoch": epoch,
		"version": fmt.Sprintf("%s:%s:%d:%s:%s", epoch, t.Phase, t.NextChunk, lease, blocked),
	}
	if blocked != "" {
		state["blocked"], state["blockedText"] = blocked, s.quota.explain(blocked)
	}
	if lanActive && role == "receiver" {
		state["lan"] = map[string]any{"transferId": t.ID, "addresses": live.lan.addresses,
			"token": live.lan.token, "sha256": t.SHA256, "lease": live.lan.lease}
	}
	return state
}

// v2NeedsApproval reports whether the receiver has to be asked before it takes
// an offer. Its group and the devices that it always allows need no question.
func (s *Server) v2NeedsApproval(t *store.ResumableTransfer) bool {
	switch t.Route {
	case "paired":
		return false
	case "known":
		known, err := s.store.GetKnownDevice(t.ReceiverID, t.SenderID)
		return err != nil || known == nil || known.Action != "allow"
	}
	return true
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
			if live.served+size > 2*t.Size+config.TransferWindow*config.ChunkSize {
				ackFail(w.ack, "capacity", "This transfer has used too much relay traffic")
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
	for sid := range s.socketIDsForDeviceLocked(receiverID) {
		if sock := s.socketByID(sid); sock != nil {
			sock.Emit("transfer-v2-offers", map[string]any{})
		}
	}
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

// v2Renew moves the idle deadline of a transfer that is making progress.
func (s *Server) v2Renew(t *store.ResumableTransfer) {
	idle, lifetime := s.transferTimeout, config.TransferMaxLifetime
	if t.Size > config.MaxRelayFileSize || s.v2Blocked(t) != "" {
		idle, lifetime = config.DirectTransferTimeout, config.DirectMaxLifetime
	} else if t.NextChunk == v2Count(t.Size) {
		idle += time.Duration(t.Size/config.VerifyRate) * time.Second
	}
	deadline := time.Now().Add(idle).UnixMilli()
	if limit := t.CreatedAt + lifetime.Milliseconds(); deadline > limit {
		deadline = limit
	}
	t.ExpiresAt = deadline
}

func (s *Server) v2Finish(ack socket.Ack, t *store.ResumableTransfer, phase string) bool {
	next := *t
	next.Phase = phase
	next.ExpiresAt = time.Now().Add(config.TransferReceiptRetention).UnixMilli()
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
		s.onEvent(sock, "transfer-v2-"+op, func(args []any) {
			p, ack := splitArgs(args)
			if rc := s.rate.CheckSocketRateLimit(sid, limit); !rc.Allowed {
				ackRateLimited(ack, rc)
				return
			}
			device := s.getAuthenticatedDevice(sid)
			if device == nil {
				ackFail(ack, "unauthenticated", "Authentication required")
				return
			}
			fn(p, ack, device)
		})
	}

	// Reattach an existing membership only; unlike pair-device this cannot
	// re-add a device removed by another member during a disconnect.
	handle("reattach", "v2Control", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		code, _ := getString(p, "pairingCode")
		record, err := s.store.GetDeviceByDeviceID(d.DeviceID)
		if err != nil {
			ackFail(ack, "storage", "Cannot restore membership")
			return
		}
		if record == nil || record.PairingCode != strings.ToLower(code) || record.PublicKey == nil || *record.PublicKey != d.PublicKey {
			ackFail(ack, "membership_unavailable", "Existing membership unavailable")
			return
		}
		if existing := s.getPairingCode(sid); existing != "" && existing != record.PairingCode {
			ackFail(ack, "conflict", "Socket belongs to another group")
			return
		}
		attached, err := s.store.ReattachResumableMembership(*record, sid, d.PublicKey)
		if err != nil || !attached {
			ackFail(ack, "storage", "Cannot restore membership")
			return
		}
		sock.Join(socket.Room(record.PairingCode))
		s.setPairingCode(sid, record.PairingCode)
		ackSuccess(ack)
		s.emitDevicesUpdatedForGroup(record.PairingCode)
	})

	handle("offer", "v2Offer", func(p map[string]any, ack socket.Ack, d *authenticatedDevice) {
		s.v2Offer(p, ack, d, clientIPFromSocket(sock))
	})

	handle("list", "v2List", func(_ map[string]any, ack socket.Ack, d *authenticatedDevice) {
		pending, err := s.store.PendingResumableOffers(d.DeviceID)
		if err != nil {
			ackFail(ack, "storage", "Transfer storage unavailable")
			return
		}
		offers := []any{}
		for i := range pending {
			if s.v2Role(&pending[i], d.DeviceID) == "receiver" {
				offer := s.v2State(&pending[i], "receiver")
				offer["needsApproval"] = s.v2NeedsApproval(&pending[i])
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

func (s *Server) v2Offer(p map[string]any, ack socket.Ack, d *authenticatedDevice, ip string) {
	id, _ := getString(p, "transferId")
	target, _ := getString(p, "targetDeviceId")
	name, _ := getString(p, "fileName")
	digest, _ := getString(p, "sha256")
	size, ok := toSafeInt(p["fileSize"])
	if !v2IDPattern.MatchString(id) || len(name) == 0 || len(name) > 255 || !ok || size <= 0 || size > config.MaxFileSize || !isValidSha256Hex(digest) {
		ackFail(ack, "invalid", "Invalid transfer offer")
		return
	}
	digest = strings.ToLower(digest)
	route, _ := getString(p, "route")
	old, err := s.store.GetResumableTransfer(id)
	if err != nil {
		ackFail(ack, "storage", "Transfer storage unavailable")
		return
	}
	if old != nil {
		if s.v2Role(old, d.DeviceID) != "sender" || old.ReceiverID != target || old.Route != route || old.FileName != name || old.Size != size || old.SHA256 != digest {
			ackFail(ack, "conflict", "Transfer ID conflict")
			return
		}
		ackResponse(ack, s.v2State(old, "sender"))
		return
	}
	if target == "" || target == d.DeviceID {
		ackFail(ack, "invalid", "Invalid transfer target")
		return
	}
	now := time.Now()
	t := store.ResumableTransfer{ID: id, SenderID: d.DeviceID, ReceiverID: target, SenderName: d.DeviceName,
		FileName: name, Size: size, SHA256: digest, Phase: store.PhaseOffered, Route: route, Transport: "relay",
		CreatedAt: now.UnixMilli(), ExpiresAt: now.Add(s.offerTimeout).UnixMilli()}
	if len(t.SenderName) > 255 {
		t.SenderName = t.SenderID
	}
	switch route {
	case "paired":
		group, allowed := s.v2Group(d.DeviceID, target)
		if !allowed {
			ackFail(ack, "not_authorized", "Paired target not authorized")
			return
		}
		t.GroupID, t.SenderMembershipID, t.ReceiverMembershipID = group.group, group.sender, group.receiver
	case "known":
		t.AuthorizationID, err = s.store.KnownFileAuthorization(d.DeviceID, target)
		if err != nil || t.AuthorizationID == 0 {
			ackFail(ack, "not_authorized", "Known target not authorized")
			return
		}
	case "one-time":
		code, _ := getString(p, "oneTimeCode")
		claim, err := s.store.GetOneTimeTransfer(code)
		if err != nil || claim == nil || claim.CreatorDeviceID != d.DeviceID {
			ackFail(ack, string(store.OfferClaimInvalid), "One-time code claim unavailable")
			return
		}
		// The store checks claimant, name and size atomically.
		t.AuthorizationID = claim.ID
	default:
		ackFail(ack, "invalid", "Invalid transfer route")
		return
	}
	open := 0
	for _, live := range s.v2Live {
		if live.senderIP == ip {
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
	s.v2LiveFor(id).senderIP = ip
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

func (s *Server) v2Complete(p map[string]any, ack socket.Ack, t *store.ResumableTransfer, role string) bool {
	hash, _ := getString(p, "sha256")
	if role != "receiver" || hash != t.SHA256 || t.NextChunk != v2Count(t.Size) || (t.Phase != store.PhaseAccepted && t.Phase != store.PhaseCompleted) {
		ackFail(ack, "state", "Transfer not ready for completion")
		return false
	}
	return t.Phase == store.PhaseCompleted || s.v2Finish(ack, t, store.PhaseCompleted)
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
	if existing := live.chunks[index]; existing != nil {
		if !bytes.Equal(existing.data, data) {
			ackFail(ack, "conflict", "Chunk content changed")
			return false
		}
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
	token, _ := getString(p, "token")
	lease, _ := getString(p, "lease")
	addresses, _ := p["addresses"].([]any)
	valid := role == "sender" && len(addresses) >= 1 && len(addresses) <= 8 && isValidTransferToken(token) && v2IDPattern.MatchString(lease)
	for _, raw := range addresses {
		address, isString := raw.(string)
		valid = valid && isString && isValidPrivateIPv4Port(address)
	}
	if !valid {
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
	live.lan = &v2LANOffer{addresses: addresses, token: token, lease: lease}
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
