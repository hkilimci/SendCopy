package server

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"fmt"
	"testing"
	"time"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/store"
)

// v2Pair is a sender and a receiver in one group, with helpers for commands
// that must succeed or fail with a given code.
type v2Pair struct {
	t    *testing.T
	env  *testEnv
	a, b *testClient
	code any
}

func newV2Pair(t *testing.T) *v2Pair {
	t.Helper()
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("v2-a", "Sender", "macos"), b: env.connectDevice("v2-b", "Receiver", "windows")}
	t.Cleanup(func() { p.a.close(); p.b.close() })
	p.code = p.a.emitAck("generate-pairing-code", nil)["pairingCode"]
	p.join(p.a, p.code)
	p.join(p.b, p.code)
	return p
}

func (p *v2Pair) ok(got map[string]any) map[string]any {
	p.t.Helper()
	if got["success"] != true {
		p.t.Fatalf("command failed: %#v", got)
	}
	return got
}

func (p *v2Pair) bad(code string, got map[string]any) {
	p.t.Helper()
	if got["success"] != false || got["code"] != code {
		p.t.Fatalf("expected refusal %q, got %#v", code, got)
	}
}

func (p *v2Pair) join(c *testClient, code any) {
	p.t.Helper()
	p.ok(c.emitAck("pair-device", map[string]any{"pairingCode": code,
		"deviceInfo": map[string]any{"deviceId": c.deviceID, "deviceName": c.name, "platform": c.platform}}))
}

func v2OfferFor(target string, data []byte) map[string]any {
	return map[string]any{"transferId": newUUID(), "targetDeviceId": target, "route": "paired",
		"fileName": "data.bin", "fileSize": len(data), "sha256": fmt.Sprintf("%x", sha256.Sum256(data))}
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

func v2ChunkOf(data []byte, index int) []byte {
	return data[index*config.ChunkSize : min(len(data), (index+1)*config.ChunkSize)]
}

func TestV2WindowedTransfer(t *testing.T) {
	p := newV2Pair(t)
	outsider := p.env.connectDevice("v2-c", "Outsider", "linux")
	defer outsider.close()
	data := v2Data(config.TransferWindow+3, 11)
	total := config.TransferWindow + 4
	offers := p.b.on("transfer-v2-offers")
	offer := v2OfferFor("v2-b", data)
	id := v2ID(offer)

	state := p.ok(p.a.emitAck("transfer-v2-offer", offer))
	waitChan(t, offers, "offer event")
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.bad("conflict", p.a.emitAck("transfer-v2-offer", with(offer, "fileName", "other")))
	p.bad("unavailable", outsider.emitAck("transfer-v2-status", id))
	p.bad("state", p.a.emitAck("transfer-v2-accept", id))
	list, _ := p.ok(p.b.emitAck("transfer-v2-list", nil))["offers"].([]any)
	if len(list) != 1 || list[0].(map[string]any)["transferId"] != id["transferId"] {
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
	p.bad("state", p.b.emitAck("transfer-v2-finish", with(id, "sha256", offer["sha256"])))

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
	p.bad("conflict", p.a.emitAck("transfer-v2-put", with(put(0), "chunk", make([]byte, config.ChunkSize))))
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
	p.bad("state", p.b.emitAck("transfer-v2-finish", with(id, "sha256", fmt.Sprintf("%x", sha256.Sum256(nil)))))
	for range 2 {
		p.ok(p.b.emitAck("transfer-v2-finish", with(id, "sha256", offer["sha256"])))
	}
	if got := p.ok(p.a.emitAck("transfer-v2-status", id)); got["phase"] != "completed" {
		t.Fatalf("not completed: %#v", got)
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
		offer := v2OfferFor("v2-b", data)
		p.ok(p.a.emitAck("transfer-v2-offer", offer))
		sent = append(sent, offer)
	}
	p.bad("sender_busy", p.a.emitAck("transfer-v2-offer", v2OfferFor("v2-b", data)))
	back := v2OfferFor("v2-a", data)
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

	abandoned := v2OfferFor("v2-b", data)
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
	offer := v2OfferFor("v2-b", data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	for index := range 3 {
		time.Sleep(400 * time.Millisecond)
		p.ok(p.a.emitAck("transfer-v2-put", with(id, "chunkIndex", index, "chunk", v2ChunkOf(data, index))))
		p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", index+1)))
	}
	p.ok(p.b.emitAck("transfer-v2-finish", with(id, "sha256", offer["sha256"])))
}

func TestV2BufferBudgetEvictsOtherTransfers(t *testing.T) {
	p := newV2Pair(t)
	p.env.server.v2Budget = 3 * config.ChunkSize
	data := v2Data(4, 0)
	first, second := v2OfferFor("v2-b", data), v2OfferFor("v2-b", data)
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
	idle, busy := v2OfferFor("v2-b", data), v2OfferFor("v2-b", data)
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
	if buffered != 2*config.ChunkSize {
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
	offer := v2OfferFor("v2-b", data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	parked := p.b.send("transfer-v2-pull", with(id, "chunkIndex", 0, "waitMs", 20000))

	removal := map[string]any{"targetDeviceId": "v2-b"}
	statusReq := with(removal, "pairingCode", p.code)
	if got := p.ok(p.a.emitAck("remove-device-status", statusReq)); got["removed"] != false {
		t.Fatalf("membership reported absent: %#v", got)
	}
	p.ok(p.a.emitAck("remove-device", removal))
	p.bad("unavailable", p.b.wait("parked pull", parked))
	if got := p.ok(p.a.emitAck("remove-device-status", statusReq)); got["removed"] != true {
		t.Fatalf("membership still present: %#v", got)
	}
	// Removal also ends the device's session: it has to authenticate again.
	p.bad("unauthenticated", p.b.emitAck("transfer-v2-status", id))

	// Reauthentication preserves the removal. The same group takes the device
	// back when a member accepts it, also while the group is open for others,
	// but transfers of the old membership stay over.
	p.b.close()
	b := p.env.connectDeviceWithKey(p.b.deviceID, p.b.name, p.b.platform, p.b.pub, p.b.priv)
	defer b.close()
	p.bad("membership_unavailable", b.emitAck("transfer-v2-reattach", map[string]any{"pairingCode": p.code}))
	p.ok(p.a.emitAck("open-pairing", nil))
	p.bad("approval_required", b.emitAck("pair-device", map[string]any{"pairingCode": p.code,
		"deviceInfo": map[string]any{"deviceId": b.deviceID, "deviceName": b.name, "platform": b.platform}}))
	p.ok(p.a.emitAck("answer-join-request", map[string]any{"deviceId": "v2-b", "accept": true}))
	p.join(b, p.code)
	p.bad("unavailable", b.emitAck("transfer-v2-status", id))
	p.ok(p.a.emitAck("transfer-v2-offer", v2OfferFor("v2-b", data)))
}

func TestV2OneTimeRoute(t *testing.T) {
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("ot-a", "Sender", "macos"), b: env.connectDevice("ot-b", "Receiver", "windows")}
	defer p.a.close()
	defer p.b.close()
	data := v2Data(2, 5)
	claim := func() map[string]any {
		created := p.ok(p.a.emitAck("create-one-time-file", map[string]any{"fileName": "data.bin", "fileSize": len(data)}))
		return with(v2OfferFor("ot-b", data), "route", "one-time", "oneTimeCode", created["code"])
	}
	offer := claim()
	p.bad("claim_unavailable", p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("claim-one-time-transfer", map[string]any{"code": offer["oneTimeCode"]}))
	p.bad("claim_unavailable", p.a.emitAck("transfer-v2-offer", with(offer, "fileSize", 7)))
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.bad("claim_unavailable", p.a.emitAck("transfer-v2-offer", with(offer, "transferId", newUUID())))
	id := v2ID(offer)

	// The code's lifetime follows the transfer in both directions.
	expiry := func() time.Duration {
		code, err := env.db.GetOneTimeTransfer(offer["oneTimeCode"].(string))
		if err != nil || code == nil {
			t.Fatalf("code is gone: %v", err)
		}
		at, _ := time.Parse(time.RFC3339, code.ExpiresAt)
		return time.Until(at)
	}
	if left := expiry(); left > config.TransferOfferTimeout {
		t.Fatalf("offer expiry not applied: %v", left)
	}
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	if left := expiry(); left < config.TransferTimeout-time.Minute {
		t.Fatalf("active expiry not applied: %v", left)
	}
	p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", 3)))
	p.ok(p.b.emitAck("transfer-v2-finish", with(id, "sha256", offer["sha256"])))
	if status := p.ok(p.a.emitAck("one-time-status", map[string]any{"code": offer["oneTimeCode"]})); status["status"] != "completed" {
		t.Fatalf("code not consumed: %#v", status)
	}
	p.ok(p.a.emitAck("transfer-v2-status", id))

	declined := claim()
	p.ok(p.b.emitAck("claim-one-time-transfer", map[string]any{"code": declined["oneTimeCode"]}))
	p.ok(p.a.emitAck("transfer-v2-offer", declined))
	p.ok(p.b.emitAck("transfer-v2-reject", v2ID(declined)))
	p.bad("claim_unavailable", p.a.emitAck("transfer-v2-offer", with(declined, "transferId", newUUID())))
}

func TestV2KnownRoute(t *testing.T) {
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("kn-a", "Sender", "macos"), b: env.connectDevice("kn-b", "Receiver", "windows")}
	defer p.a.close()
	defer p.b.close()
	p.join(p.a, p.ok(p.a.emitAck("generate-pairing-code", nil))["pairingCode"])
	p.join(p.b, p.ok(p.b.emitAck("generate-pairing-code", nil))["pairingCode"])
	offer := with(v2OfferFor("kn-b", []byte("known")), "route", "known")
	p.bad("not_authorized", p.a.emitAck("transfer-v2-offer", offer))
	p.bad("not_authorized", p.a.emitAck("transfer-v2-offer", with(offer, "route", "paired")))
	p.ok(p.b.emitAck("add-known-device", map[string]any{
		"knownDeviceInfo": map[string]any{"deviceId": "kn-a", "deviceName": "Sender", "platform": "macos"},
		"settings":        map[string]any{"transferType": "both", "action": "ask"}}))
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	needsApproval := func() any {
		t.Helper()
		offers, _ := p.ok(p.b.emitAck("transfer-v2-list", nil))["offers"].([]any)
		if len(offers) != 1 {
			t.Fatalf("expected one offer, got %#v", offers)
		}
		return offers[0].(map[string]any)["needsApproval"]
	}
	action := func(value string) {
		t.Helper()
		p.ok(p.b.emitAck("update-known-device-settings", map[string]any{"knownDeviceId": "kn-a", "settings": map[string]any{"action": value}}))
	}
	if needsApproval() != true {
		t.Fatal("ask did not ask")
	}
	action("allow")
	if needsApproval() != false {
		t.Fatal("always allowed device needs approval")
	}
	action("oneTimeCode")
	p.bad("not_authorized", p.a.emitAck("transfer-v2-offer", with(offer, "transferId", newUUID())))
	action("ask")
	offer = with(offer, "transferId", newUUID())
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", v2ID(offer)))
	p.ok(p.b.emitAck("delete-known-device", map[string]any{"knownDeviceId": "kn-a"}))
	p.bad("unavailable", p.b.emitAck("transfer-v2-status", v2ID(offer)))
}

func TestV2LANAttempt(t *testing.T) {
	p := newV2Pair(t)
	data := v2Data(2, 9)
	offer := v2OfferFor("v2-b", data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	lan := with(id, "lease", newUUID(), "token", "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ",
		"addresses", []any{"192.168.1.4:4000", "10.0.0.7:4001"})
	p.bad("invalid", p.a.emitAck("transfer-v2-lan-start", with(lan, "addresses", []any{"8.8.8.8:80"})))
	p.bad("invalid", p.b.emitAck("transfer-v2-lan-start", lan))
	parked := p.b.send("transfer-v2-pull", with(id, "chunkIndex", 0, "waitMs", 20000))
	p.ok(p.a.emitAck("transfer-v2-lan-start", lan))
	details, _ := p.b.wait("LAN offer", parked)["lan"].(map[string]any)
	if addresses, _ := details["addresses"].([]any); len(addresses) != 2 || details["lease"] != lan["lease"] {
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
	p.ok(p.b.emitAck("transfer-v2-finish", with(id, "sha256", offer["sha256"])))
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

func openRaw(t *testing.T, path string) *sql.DB {
	t.Helper()
	raw, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

func TestResumableTableOfAnotherVersionIsReplaced(t *testing.T) {
	path := t.TempDir() + "/old.db"
	db, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	db.Close()
	raw := openRaw(t, path)
	if _, err := raw.Exec("ALTER TABLE resumable_transfers ADD COLUMN pending_hash TEXT NOT NULL DEFAULT ''"); err != nil {
		t.Fatal(err)
	}
	raw.Close()
	db, err = store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	now := time.Now().UnixMilli()
	result, err := db.CreateResumableTransfer(store.ResumableTransfer{ID: newUUID(), SenderID: "a", ReceiverID: "b", Size: 1,
		CreatedAt: now, ExpiresAt: now + 60000, Phase: store.PhaseOffered, Route: "paired", Transport: "relay"})
	if err != nil || result != store.OfferCreated {
		t.Fatalf("table was not replaced: %q %v", result, err)
	}
}
