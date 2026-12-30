package server

import (
	"bytes"
	"fmt"
	"testing"
	"time"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/e2e"
	"sendcopy-backend/internal/e2e/e2etest"
)

// v2Pair is a sender and a receiver in one group, with helpers for commands
// that must succeed or fail with a given code.
type v2Pair struct {
	t     *testing.T
	env   *testEnv
	a, b  *testClient
	group *testGroup
	code  string
}

func newV2Pair(t *testing.T) *v2Pair {
	t.Helper()
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("Sender", "macos"), b: env.connectDevice("Receiver", "windows")}
	p.group = env.group(p.a)
	p.code = p.group.change(p.a, "add", p.b, e2etest.Meeting())["pairingCode"].(string)
	return p
}

func (p *v2Pair) ok(got map[string]any) map[string]any {
	p.t.Helper()
	return p.a.ok(got)
}

func (p *v2Pair) bad(code string, got map[string]any) {
	p.t.Helper()
	p.a.bad(code, got)
}

// v2OfferFor offers data to a device. Nothing in it tells the relay the name.
func v2OfferFor(target *testClient, data []byte) map[string]any {
	return map[string]any{"transferId": newUUID(), "targetDeviceId": target.deviceID, "route": "paired",
		"fileSize": len(data), "session": b64(target.session[:]), "sealed": b64([]byte("only for the receiver"))}
}

func v2Finish(id map[string]any) map[string]any {
	return with(id, "receipt", b64([]byte("signed by the receiver")))
}

func with(base map[string]any, pairs ...any) map[string]any {
	out := map[string]any{}
	for k, v := range base {
		out[k] = v
	}
	for i := 0; i < len(pairs); i += 2 {
		out[pairs[i].(string)] = pairs[i+1]
	}
	return out
}

func v2ID(offer map[string]any) map[string]any {
	return map[string]any{"transferId": offer["transferId"]}
}

func v2Data(chunks int, extra int) []byte {
	data := make([]byte, chunks*config.ChunkSize+extra)
	for i := range data {
		data[i] = byte(i / 251)
	}
	return data
}

// v2ChunkOf has the length of an encrypted chunk.
func v2ChunkOf(data []byte, index int) []byte {
	return append(make([]byte, config.ChunkOverhead), data[index*config.ChunkSize:min(len(data), (index+1)*config.ChunkSize)]...)
}

func TestV2WindowedTransfer(t *testing.T) {
	p := newV2Pair(t)
	outsider := p.env.connectDevice("Outsider", "linux")
	data := v2Data(config.TransferWindow+3, 11)
	total := config.TransferWindow + 4
	offers := p.b.on("transfer-v2-offers")
	offer := v2OfferFor(p.b, data)
	id := v2ID(offer)

	state := p.ok(p.a.emitAck("transfer-v2-offer", offer))
	waitChan(t, offers, "offer event")
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.bad("conflict", p.a.emitAck("transfer-v2-offer", with(offer, "fileSize", 5)))
	p.bad("unavailable", outsider.emitAck("transfer-v2-status", id))
	p.bad("state", p.a.emitAck("transfer-v2-accept", id))
	list, _ := p.ok(p.b.emitAck("transfer-v2-list", nil))["offers"].([]any)
	if len(list) != 1 || list[0].(map[string]any)["transferId"] != id["transferId"] || list[0].(map[string]any)["sealed"] != offer["sealed"] {
		t.Fatalf("wrong offers: %#v", list)
	}
	put := func(index int) map[string]any {
		return with(id, "chunkIndex", index, "chunk", v2ChunkOf(data, index))
	}
	p.bad("state", p.a.emitAck("transfer-v2-put", put(0)))

	// The sender's status request is parked until the receiver accepts.
	parked := p.a.send("transfer-v2-status", with(id, "version", state["version"], "waitMs", 20000))
	waitNoEvent(t, parked, 150*time.Millisecond, "early status")
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	if got := p.a.wait("status", parked); got["phase"] != "accepted" {
		t.Fatalf("unexpected state: %#v", got)
	}
	p.bad("state", p.b.emitAck("transfer-v2-finish", v2Finish(id)))

	// Pulls are parked as well, and chunks may arrive in any order.
	first := p.b.send("transfer-v2-pull", with(id, "chunkIndex", 0, "waitMs", 20000))
	second := p.b.send("transfer-v2-pull", with(id, "chunkIndex", 1, "waitMs", 20000))
	p.ok(p.a.emitAck("transfer-v2-put", put(1)))
	if got := p.b.wait("pull", second); !bytes.Equal(got["chunk"].([]byte), v2ChunkOf(data, 1)) {
		t.Fatal("wrong bytes for chunk 1")
	}
	waitNoEvent(t, first, 100*time.Millisecond, "chunk 0")
	p.ok(p.a.emitAck("transfer-v2-put", put(0)))
	p.ok(p.a.emitAck("transfer-v2-put", put(0)))
	if got := p.b.wait("pull", first); !bytes.Equal(got["chunk"].([]byte), v2ChunkOf(data, 0)) {
		t.Fatal("wrong bytes for chunk 0")
	}
	// The same part looks different after it was encrypted again. The first bytes stay.
	p.ok(p.a.emitAck("transfer-v2-put", with(put(0), "chunk", make([]byte, config.ChunkSize+config.ChunkOverhead))))
	p.bad("invalid", p.a.emitAck("transfer-v2-put", with(put(2), "chunk", make([]byte, config.ChunkSize))))
	p.bad("invalid", p.a.emitAck("transfer-v2-put", with(put(2), "chunk", []byte("short"))))
	p.bad("invalid", p.b.emitAck("transfer-v2-put", put(2)))
	// A receiver that starts over can pull a staged chunk again.
	if got := p.ok(p.b.emitAck("transfer-v2-pull", with(id, "chunkIndex", 0))); !bytes.Equal(got["chunk"].([]byte), v2ChunkOf(data, 0)) {
		t.Fatal("staged chunk was not served again")
	}

	// The window bounds both sides until the receiver confirms durable data.
	p.bad("state", p.a.emitAck("transfer-v2-put", put(config.TransferWindow)))
	p.bad("invalid", p.b.emitAck("transfer-v2-pull", with(id, "chunkIndex", config.TransferWindow)))
	p.bad("invalid", p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", config.TransferWindow+1)))
	if got := p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", 2))); got["nextChunk"] != float64(2) {
		t.Fatalf("unexpected cursor: %#v", got)
	}
	if got := p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", 1))); got["nextChunk"] != float64(2) {
		t.Fatalf("cursor moved back: %#v", got)
	}
	for index := 2; index < total; index++ {
		p.ok(p.a.emitAck("transfer-v2-put", put(index)))
		if got := p.ok(p.b.emitAck("transfer-v2-pull", with(id, "chunkIndex", index))); !bytes.Equal(got["chunk"].([]byte), v2ChunkOf(data, index)) {
			t.Fatalf("wrong bytes for chunk %d", index)
		}
		p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", index+1)))
	}
	p.bad("invalid", p.b.emitAck("transfer-v2-finish", id))
	p.bad("invalid", p.a.emitAck("transfer-v2-finish", v2Finish(id)))
	for range 2 {
		p.ok(p.b.emitAck("transfer-v2-finish", v2Finish(id)))
	}
	// The receipt waits until the sender has it.
	if got := p.ok(p.a.emitAck("transfer-v2-status", id)); got["phase"] != "completed" || got["receipt"] != v2Finish(id)["receipt"] {
		t.Fatalf("not completed: %#v", got)
	}
	if got := p.ok(p.b.emitAck("transfer-v2-status", id)); got["receipt"] != nil {
		t.Fatalf("the receiver gets its own receipt: %#v", got)
	}
	p.bad("state", p.b.emitAck("transfer-v2-receipt-ack", id))
	for range 2 {
		if got := p.ok(p.a.emitAck("transfer-v2-receipt-ack", id)); got["phase"] != "completed" || got["receipt"] != nil {
			t.Fatalf("the receipt is still there: %#v", got)
		}
	}
	p.bad("state", p.a.emitAck("transfer-v2-cancel", id))
	p.env.server.mu.Lock()
	defer p.env.server.mu.Unlock()
	if len(p.env.server.v2Live) != 0 || p.env.server.v2Buffered != 0 {
		t.Fatalf("volatile state leaked: %d transfers, %d bytes", len(p.env.server.v2Live), p.env.server.v2Buffered)
	}
}

// Waiting offers must not block the devices, in either direction.
func TestV2OffersDoNotBlockDevices(t *testing.T) {
	p := newV2Pair(t)
	data := []byte("small")
	var sent []map[string]any
	for range config.TransferMaxOffersPerReceiver {
		offer := v2OfferFor(p.b, data)
		p.ok(p.a.emitAck("transfer-v2-offer", offer))
		sent = append(sent, offer)
	}
	p.bad("sender_busy", p.a.emitAck("transfer-v2-offer", v2OfferFor(p.b, data)))
	back := v2OfferFor(p.a, data)
	p.ok(p.b.emitAck("transfer-v2-offer", back))
	p.ok(p.a.emitAck("transfer-v2-accept", v2ID(back)))
	p.ok(p.b.emitAck("transfer-v2-accept", v2ID(sent[1])))
	p.ok(p.b.emitAck("transfer-v2-reject", v2ID(sent[2])))
	p.ok(p.b.emitAck("transfer-v2-reject", v2ID(sent[2])))
	p.bad("state", p.b.emitAck("transfer-v2-reject", v2ID(sent[1])))

	// The receiver hears that an offer was withdrawn.
	changed := p.b.on("transfer-v2-offers")
	p.ok(p.a.emitAck("transfer-v2-cancel", v2ID(sent[0])))
	waitChan(t, changed, "withdrawn offer event")
	list := p.ok(p.b.emitAck("transfer-v2-list", nil))["offers"].([]any)
	if len(list) != len(sent)-3 || list[0].(map[string]any)["transferId"] != sent[3]["transferId"] {
		t.Fatalf("unexpected remaining offers: %d", len(list))
	}
}

func TestV2ExpiryFollowsProgress(t *testing.T) {
	p := newV2Pair(t)
	s := p.env.server
	s.offerTimeout, s.transferTimeout = 300*time.Millisecond, 700*time.Millisecond
	data := v2Data(3, 0)

	abandoned := v2OfferFor(p.b, data)
	state := p.ok(p.a.emitAck("transfer-v2-offer", abandoned))
	parked := p.a.send("transfer-v2-status", with(v2ID(abandoned), "version", state["version"], "waitMs", 20000))
	changed := p.b.on("transfer-v2-offers")
	time.Sleep(350 * time.Millisecond)
	s.mu.Lock()
	s.sweepV2()
	s.mu.Unlock()
	if got := p.a.wait("expired status", parked); got["phase"] != "expired" {
		t.Fatalf("offer did not expire: %#v", got)
	}
	waitChan(t, changed, "expired offer event")
	p.ok(p.a.emitAck("transfer-v2-cancel", v2ID(abandoned)))

	// Each receipt renews the deadline, so the whole transfer may take longer
	// than one idle period.
	offer := v2OfferFor(p.b, data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	for index := range 3 {
		time.Sleep(400 * time.Millisecond)
		p.ok(p.a.emitAck("transfer-v2-put", with(id, "chunkIndex", index, "chunk", v2ChunkOf(data, index))))
		p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", index+1)))
	}
	p.ok(p.b.emitAck("transfer-v2-finish", v2Finish(id)))
}

func TestV2BufferBudgetEvictsOtherTransfers(t *testing.T) {
	p := newV2Pair(t)
	p.env.server.v2Budget = 3 * (config.ChunkSize + config.ChunkOverhead)
	data := v2Data(4, 0)
	first, second := v2OfferFor(p.b, data), v2OfferFor(p.b, data)
	put := func(offer map[string]any, index int) map[string]any {
		return p.a.emitAck("transfer-v2-put", with(v2ID(offer), "chunkIndex", index, "chunk", v2ChunkOf(data, index)))
	}
	for _, offer := range []map[string]any{first, second} {
		p.ok(p.a.emitAck("transfer-v2-offer", offer))
		p.ok(p.b.emitAck("transfer-v2-accept", v2ID(offer)))
	}
	var before map[string]any
	for index := range 3 {
		before = p.ok(put(first, index))
	}
	full := put(first, 3)
	p.bad("capacity", full)
	if full["retryAfterMs"] == nil {
		t.Fatalf("no retry hint: %#v", full)
	}
	// Another transfer still gets its first chunk; the largest holder loses its
	// newest one and learns that from the epoch.
	p.ok(put(second, 0))
	after := p.ok(p.a.emitAck("transfer-v2-status", v2ID(first)))
	if after["epoch"] == before["epoch"] || after["version"] == before["version"] {
		t.Fatalf("eviction is not visible: %#v", after)
	}
	if got := p.ok(p.b.emitAck("transfer-v2-pull", with(v2ID(first), "chunkIndex", 0))); got["chunk"] == nil {
		t.Fatal("the oldest chunk was evicted")
	}
	if got := p.ok(p.b.emitAck("transfer-v2-pull", with(v2ID(first), "chunkIndex", 2))); got["chunk"] != nil {
		t.Fatal("no chunk was evicted")
	}
}

func TestV2IdleTransferFreesItsMemory(t *testing.T) {
	p := newV2Pair(t)
	s := p.env.server
	data := v2Data(3, 0)
	idle, busy := v2OfferFor(p.b, data), v2OfferFor(p.b, data)
	put := func(offer map[string]any, index int) map[string]any {
		return p.ok(p.a.emitAck("transfer-v2-put", with(v2ID(offer), "chunkIndex", index, "chunk", v2ChunkOf(data, index))))
	}
	for _, offer := range []map[string]any{idle, busy} {
		p.ok(p.a.emitAck("transfer-v2-offer", offer))
		p.ok(p.b.emitAck("transfer-v2-accept", v2ID(offer)))
		put(offer, 0)
		put(offer, 1)
	}
	p.ok(p.b.emitAck("transfer-v2-ack", with(v2ID(idle), "nextChunk", 1)))
	before := p.ok(p.a.emitAck("transfer-v2-status", v2ID(idle)))
	parked := p.a.send("transfer-v2-status", with(v2ID(idle), "version", before["version"], "waitMs", 20000))

	s.mu.Lock()
	for _, live := range s.v2Live {
		for _, chunk := range live.chunks {
			chunk.staged = chunk.staged.Add(-2 * config.TransferIdleBuffer)
		}
	}
	idleID := idle["transferId"].(string)
	s.v2Live[idleID].moved = time.Now().Add(-2 * config.TransferIdleBuffer)
	s.sweepV2()
	buffered := s.v2Buffered
	s.mu.Unlock()

	// A slow receiver that still makes progress keeps its chunks.
	if buffered != 2*(config.ChunkSize+config.ChunkOverhead) {
		t.Fatalf("unexpected memory use: %d", buffered)
	}
	after := p.a.wait("status after the memory was freed", parked)
	if after["epoch"] == before["epoch"] || after["phase"] != "accepted" || after["nextChunk"] != before["nextChunk"] {
		t.Fatalf("the sender cannot continue: %#v", after)
	}
	put(idle, 1)
	if got := p.ok(p.b.emitAck("transfer-v2-pull", with(v2ID(idle), "chunkIndex", 1))); got["chunk"] == nil {
		t.Fatal("the chunk cannot be staged again")
	}
}

func TestV2RevocationEndsTransfers(t *testing.T) {
	p := newV2Pair(t)
	data := v2Data(2, 0)
	offer := v2OfferFor(p.b, data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	parked := p.b.send("transfer-v2-pull", with(id, "chunkIndex", 0, "waitMs", 20000))

	p.group.change(p.a, "remove", p.b, e2e.Hash{})
	if got := p.ok(p.b.wait("parked pull", parked)); got["phase"] != "cancelled" {
		t.Fatalf("the transfer goes on: %#v", got)
	}

	// The device comes back, but transfers of the old membership stay over.
	p.group.change(p.a, "add", p.b, e2etest.Meeting())
	if got := p.ok(p.b.emitAck("transfer-v2-status", id)); got["phase"] != "cancelled" {
		t.Fatalf("the transfer goes on: %#v", got)
	}
	p.ok(p.a.emitAck("transfer-v2-offer", v2OfferFor(p.b, data)))
}

// The receiver starts again before it has answered, so it cannot open the offer
// any more. The sender hears that and seals the same offer again.
func TestV2OfferIsSealedAgainForANewKey(t *testing.T) {
	p := newV2Pair(t)
	offer := v2OfferFor(p.b, v2Data(1, 0))
	id := v2ID(offer)
	p.bad("stale_session", p.a.emitAck("transfer-v2-offer", with(offer, "session", b64(p.a.session[:]))))
	state := p.ok(p.a.emitAck("transfer-v2-offer", offer))
	parked := p.a.send("transfer-v2-status", with(id, "version", state["version"], "waitMs", 20000))
	p.b = p.env.again(p.b)
	if got := p.a.wait("status", parked); got["stale"] != true || got["phase"] != "offered" {
		t.Fatalf("the sender does not know it: %#v", got)
	}
	list := func() []any { return p.ok(p.b.emitAck("transfer-v2-list", nil))["offers"].([]any) }
	if len(list()) != 0 {
		t.Fatal("the receiver gets an offer that it cannot open")
	}
	hint := p.b.on("transfer-v2-offers")
	p.bad("stale_session", p.a.emitAck("transfer-v2-offer", offer))
	again := with(offer, "session", b64(p.b.session[:]), "sealed", b64([]byte("sealed again")))
	p.bad("conflict", p.a.emitAck("transfer-v2-offer", with(again, "fileSize", 1)))
	if got := p.ok(p.a.emitAck("transfer-v2-offer", again)); got["stale"] != false {
		t.Fatalf("still stale: %#v", got)
	}
	waitChan(t, hint, "the new offer")
	if got := list(); len(got) != 1 || got[0].(map[string]any)["sealed"] != again["sealed"] {
		t.Fatalf("wrong offers: %#v", got)
	}
	// After the yes nobody needs a session key any more.
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.b = p.env.again(p.b)
	if got := p.ok(p.a.emitAck("transfer-v2-status", id)); got["stale"] != false || got["phase"] != "accepted" {
		t.Fatalf("a restart ends an accepted transfer: %#v", got)
	}
	p.ok(p.a.emitAck("transfer-v2-offer", again))
}

func TestV2FailedFileTellsTheSender(t *testing.T) {
	p := newV2Pair(t)
	offer := v2OfferFor(p.b, v2Data(1, 0))
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.ok(p.b.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 1)))
	p.ok(p.b.emitAck("transfer-v2-finish", with(v2Finish(id), "failed", true)))
	if got := p.ok(p.a.emitAck("transfer-v2-status", id)); got["phase"] != "cancelled" || got["receipt"] != v2Finish(id)["receipt"] {
		t.Fatalf("the sender does not know it: %#v", got)
	}
}

func TestV2OneTimeRoute(t *testing.T) {
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("Sender", "macos"), b: env.connectDevice("Receiver", "windows")}
	data := v2Data(2, 5)
	create := func() map[string]any {
		created := p.ok(p.a.emitAck("create-one-time-code", nil))
		return with(v2OfferFor(p.b, data), "route", "one-time", "oneTimeCode", created["code"])
	}
	claim := func(offer map[string]any) {
		t.Helper()
		_, got := meetAsk(p.b, "transfer", offer["oneTimeCode"], "")
		p.ok(got)
	}
	offer := create()
	p.bad("claim_unavailable", p.a.emitAck("transfer-v2-offer", offer))
	claim(offer)
	p.bad("claim_unavailable", p.b.emitAck("transfer-v2-offer", with(v2OfferFor(p.a, data), "route", "one-time", "oneTimeCode", offer["oneTimeCode"])))
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.bad("claim_unavailable", p.a.emitAck("transfer-v2-offer", with(offer, "transferId", newUUID())))
	id := v2ID(offer)

	// The code's lifetime follows the transfer in both directions.
	expiry := func() time.Duration {
		t.Helper()
		code, err := env.db.ClaimedOneTimeCode(offer["oneTimeCode"].(string), p.a.deviceID, p.b.deviceID)
		if err != nil || code == nil {
			t.Fatalf("code is gone: %v", err)
		}
		return time.Until(time.UnixMilli(code.ExpiresAt))
	}
	if left := expiry(); left > config.TransferOfferTimeout {
		t.Fatalf("offer expiry not applied: %v", left)
	}
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	if left := expiry(); left < config.TransferTimeout-time.Minute {
		t.Fatalf("active expiry not applied: %v", left)
	}
	p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", 3)))
	p.ok(p.b.emitAck("transfer-v2-finish", v2Finish(id)))
	p.ok(p.a.emitAck("transfer-v2-status", id))
	// The two devices are strangers again.
	if got := fmt.Sprint(p.a.peers(p.b), p.b.peers(p.a)); got != "map[] map[]" {
		t.Fatal(got)
	}

	declined := create()
	claim(declined)
	p.ok(p.a.emitAck("transfer-v2-offer", declined))
	p.ok(p.b.emitAck("transfer-v2-reject", v2ID(declined)))
	p.bad("claim_unavailable", p.a.emitAck("transfer-v2-offer", with(declined, "transferId", newUUID())))
}

func TestV2KnownRoute(t *testing.T) {
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("Sender", "macos"), b: env.connectDevice("Receiver", "windows")}
	env.group(p.a)
	env.group(p.b)
	allow := func(devices ...string) {
		t.Helper()
		p.ok(p.b.emitAck("allow-senders", map[string]any{"deviceIds": append([]string{}, devices...)}))
	}
	offer := with(v2OfferFor(p.b, []byte("known")), "route", "known")
	p.bad("not_authorized", p.a.emitAck("transfer-v2-offer", offer))
	p.bad("not_authorized", p.a.emitAck("transfer-v2-offer", with(offer, "route", "paired")))
	allow(p.a.deviceID)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	// The same list again changes nothing, but a new entry is another permission.
	allow(p.a.deviceID, newUUID())
	p.ok(p.b.emitAck("transfer-v2-accept", v2ID(offer)))
	allow()
	allow(p.a.deviceID)
	if got := p.ok(p.b.emitAck("transfer-v2-status", v2ID(offer))); got["phase"] != "cancelled" {
		t.Fatalf("the transfer goes on: %#v", got)
	}
}

func TestV2LANAttempt(t *testing.T) {
	p := newV2Pair(t)
	data := v2Data(2, 9)
	offer := v2OfferFor(p.b, data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	lan := with(id, "lease", newUUID(), "sealed", b64([]byte("addresses for the receiver")))
	p.bad("invalid", p.a.emitAck("transfer-v2-lan-start", with(lan, "sealed", nil)))
	p.bad("invalid", p.b.emitAck("transfer-v2-lan-start", lan))
	parked := p.b.send("transfer-v2-pull", with(id, "chunkIndex", 0, "waitMs", 20000))
	p.ok(p.a.emitAck("transfer-v2-lan-start", lan))
	details, _ := p.b.wait("LAN offer", parked)["lan"].(map[string]any)
	if details["sealed"] != lan["sealed"] || details["lease"] != lan["lease"] {
		t.Fatalf("wrong LAN offer: %#v", details)
	}
	if got := p.ok(p.a.emitAck("transfer-v2-status", id)); got["lan"] != nil || got["lanActive"] != true {
		t.Fatalf("unexpected sender state: %#v", got)
	}
	chunk := with(id, "chunkIndex", 0, "chunk", v2ChunkOf(data, 0))
	p.bad("state", p.a.emitAck("transfer-v2-put", chunk))
	// Only the receiver of the current attempt can end it.
	p.ok(p.b.emitAck("transfer-v2-lan-fallback", with(id, "lease", newUUID())))
	p.bad("state", p.a.emitAck("transfer-v2-put", chunk))
	p.bad("state", p.a.emitAck("transfer-v2-relay-start", id))

	// A receipt moves the cursor, and the transfer continues there on both
	// ways.
	p.bad("invalid", p.a.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 1)))
	p.bad("invalid", p.b.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 4)))
	if got := p.ok(p.b.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 1))); got["nextChunk"] != float64(1) || got["transport"] != "relay" || got["lanActive"] != true {
		t.Fatalf("unexpected LAN receipt: %#v", got)
	}
	p.ok(p.b.emitAck("transfer-v2-lan-fallback", with(id, "lease", lan["lease"])))
	second := with(id, "chunkIndex", 1, "chunk", v2ChunkOf(data, 1))
	epoch := p.ok(p.a.emitAck("transfer-v2-put", second))["epoch"]
	lan = with(lan, "lease", newUUID())
	if got := p.ok(p.a.emitAck("transfer-v2-lan-start", lan)); got["epoch"] == epoch || got["lanActive"] != true {
		t.Fatalf("staged chunks survived a direct attempt: %#v", got)
	}

	// The receipt for the whole file survives a relay restart, which forgets
	// the attempt itself.
	p.env.server.mu.Lock()
	p.env.server.v2Release(id["transferId"].(string))
	p.env.server.mu.Unlock()
	if got := p.ok(p.b.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 3))); got["transport"] != "lan" || got["nextChunk"] != float64(3) {
		t.Fatalf("unexpected LAN receipt: %#v", got)
	}
	p.bad("state", p.a.emitAck("transfer-v2-lan-start", lan))
	p.ok(p.b.emitAck("transfer-v2-finish", v2Finish(id)))
	p.bad("state", p.a.emitAck("transfer-v2-lan-start", lan))
	p.env.server.mu.Lock()
	_, leaked := p.env.server.v2Live[id["transferId"].(string)]
	p.env.server.mu.Unlock()
	if leaked {
		t.Fatal("late LAN start recreated terminal transfer state")
	}
}

func TestV2RateLimitTellsWhenToRetry(t *testing.T) {
	p := newV2Pair(t)
	limit := config.SocketLimits["v2Offer"].Max
	for range limit {
		p.a.emitAck("transfer-v2-offer", nil)
	}
	got := p.a.emitAck("transfer-v2-offer", nil)
	p.bad("rate_limited", got)
	if ms, _ := got["retryAfterMs"].(float64); ms < 1 || ms > 60000 {
		t.Fatalf("unusable retry hint: %#v", got)
	}
}

// The devices meet in the same network long after the offer. The transfer must
// not end at its last chunk.
func TestV2AnOldDirectTransferCanFinish(t *testing.T) {
	p := newV2Pair(t)
	p.setQuota(relayQuota{group: 1, resetDay: 1})
	data := v2Data(3, 0)
	offer := v2OfferFor(p.b, data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.bad("quota_exceeded", p.a.emitAck("transfer-v2-relay-start", id))
	s := p.env.server
	s.mu.Lock()
	transfer, err := p.env.db.GetResumableTransfer(offer["transferId"].(string))
	if err != nil {
		t.Fatal(err)
	}
	transfer.CreatedAt -= (13 * time.Hour).Milliseconds()
	for _, next := range []int64{1, 3} {
		transfer.NextChunk = next
		s.v2Renew(transfer)
		if left := time.Until(time.UnixMilli(transfer.ExpiresAt)); left < 9*time.Minute {
			t.Errorf("after %d chunks it ends in %v", next, left)
		}
	}
	s.mu.Unlock()
}
