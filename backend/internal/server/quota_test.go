package server

import (
	"testing"
	"time"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/e2e"
)

// relayed sends a whole file through the relay.
func (p *v2Pair) relayed(from, to *testClient, data []byte) {
	p.t.Helper()
	offer := v2OfferFor(to, data)
	id := v2ID(offer)
	p.ok(from.emitAck("transfer-v2-offer", offer))
	p.ok(to.emitAck("transfer-v2-accept", id))
	count := int(v2Count(int64(len(data))))
	for i := 0; i < count; i++ {
		p.ok(from.emitAck("transfer-v2-put", with(id, "chunkIndex", i, "chunk", v2ChunkOf(data, i))))
		p.ok(to.emitAck("transfer-v2-pull", with(id, "chunkIndex", i)))
		p.ok(to.emitAck("transfer-v2-ack", with(id, "nextChunk", i+1)))
	}
	p.ok(to.emitAck("transfer-v2-finish", v2Finish(id)))
}

func (p *v2Pair) setQuota(q relayQuota) {
	p.env.server.mu.Lock()
	defer p.env.server.mu.Unlock()
	p.env.server.quota = q
}

func (p *v2Pair) usage(c *testClient) map[string]any {
	p.t.Helper()
	return p.ok(c.emitAck("transfer-v2-usage", nil))
}

func TestQuotaPeriod(t *testing.T) {
	at := func(value string) time.Time {
		parsed, err := time.Parse(time.DateTime, value)
		if err != nil {
			t.Fatal(err)
		}
		return parsed
	}
	for _, c := range []struct {
		day             int
		now, start, end string
	}{
		{1, "2026-12-25 10:00:00", "2026-12-01", "2027-01-01"},
		{14, "2026-12-13 23:59:59", "2026-11-14", "2026-12-14"},
		{14, "2026-12-14 00:00:00", "2026-12-14", "2027-01-14"},
		{28, "2027-02-27 12:00:00", "2027-01-28", "2027-02-28"},
	} {
		key, end := relayQuota{resetDay: c.day}.period(at(c.now))
		if key != c.start || end.Format(time.DateOnly) != c.end {
			t.Errorf("day %d at %s: %s to %s", c.day, c.now, key, end)
		}
	}
}

// What the receiver has confirmed is neither reserved nor stored for a moment.
func TestQuotaHoldsForTwoFilesAtOnce(t *testing.T) {
	p := newV2Pair(t)
	first, second := v2Data(4, 0), v2Data(3, 0)
	p.setQuota(relayQuota{group: int64(len(first)) + 5*config.ChunkOverhead + config.ChunkSize, resetDay: 1})
	offer := v2OfferFor(p.b, first)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.ok(p.a.emitAck("transfer-v2-relay-start", id))
	for i := range 3 {
		p.ok(p.a.emitAck("transfer-v2-put", with(id, "chunkIndex", i, "chunk", v2ChunkOf(first, i))))
		p.ok(p.b.emitAck("transfer-v2-pull", with(id, "chunkIndex", i)))
		p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", i+1)))
	}
	offer = v2OfferFor(p.a, second)
	id = v2ID(offer)
	p.ok(p.b.emitAck("transfer-v2-offer", offer))
	p.ok(p.a.emitAck("transfer-v2-accept", id))
	p.bad("quota_exceeded", p.b.emitAck("transfer-v2-relay-start", id))
}

func TestQuotaCountsRelayedFilesOfTheSendersGroup(t *testing.T) {
	p := newV2Pair(t)
	warnings := p.b.on("relay-usage-warning")
	data := v2Data(2, 9)
	// What the relay carries for this file.
	size := int64(len(data)) + 3*config.ChunkOverhead
	p.setQuota(relayQuota{group: 2*size + 10, total: 10 * size, resetDay: 1})

	p.relayed(p.a, p.b, data)
	for _, c := range []*testClient{p.a, p.b} {
		if got := p.usage(c); got["groupBytes"] != float64(size) || got["groupLimit"] != float64(2*size+10) || len(got) != 4 {
			t.Fatalf("wrong usage: %#v", got)
		}
	}
	// The traffic of the other member counts for the same group, and both
	// hear that most of it is used.
	waitNoEvent(t, warnings, 50*time.Millisecond, "early warning")
	p.relayed(p.b, p.a, data)
	if got := waitChan(t, warnings, "usage warning"); got["groupBytes"] != float64(2*size) {
		t.Fatalf("wrong warning: %#v", got)
	}

	// The next file does not fit. It waits for a direct connection and says
	// why, to both sides.
	offer := v2OfferFor(p.b, data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.bad("quota_exceeded", p.a.emitAck("transfer-v2-relay-start", id))
	p.bad("quota_exceeded", p.a.emitAck("transfer-v2-put", with(id, "chunkIndex", 0, "chunk", v2ChunkOf(data, 0))))
	got := p.ok(p.b.emitAck("transfer-v2-status", id))
	if got["blocked"] != "quota_exceeded" || got["blockedText"] == "" {
		t.Fatalf("the receiver does not know why: %#v", got)
	}
	if left := time.Until(time.UnixMilli(int64(got["expiresAt"].(float64)))); left < config.DirectTransferTimeout-time.Minute {
		t.Fatalf("a waiting transfer expires in %s", left)
	}
	p.ok(p.b.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 3)))
	p.ok(p.b.emitAck("transfer-v2-finish", v2Finish(id)))
	if got := p.usage(p.a); got["groupBytes"] != float64(2*size) {
		t.Fatalf("a direct transfer counted: %#v", got)
	}

	// The usage belongs to the devices, so a new group does not reset it.
	p.group.change(p.a, "leave", p.a, e2e.Hash{})
	if got := p.usage(p.a); got["groupBytes"] != float64(size) {
		t.Fatalf("wrong usage without a group: %#v", got)
	}
}

func TestQuotaReservesAdmittedFiles(t *testing.T) {
	p := newV2Pair(t)
	data := v2Data(2, 9)
	// What the relay carries for this file.
	size := int64(len(data)) + 3*config.ChunkOverhead
	p.setQuota(relayQuota{total: 2*size - 1, resetDay: 1})
	open := func() map[string]any {
		offer := v2OfferFor(p.b, data)
		p.ok(p.a.emitAck("transfer-v2-offer", offer))
		p.ok(p.b.emitAck("transfer-v2-accept", v2ID(offer)))
		return v2ID(offer)
	}
	first, second := open(), open()
	p.ok(p.a.emitAck("transfer-v2-relay-start", first))
	p.bad("relay_full", p.a.emitAck("transfer-v2-relay-start", second))
	// The first file was admitted, so it goes through whatever comes later.
	p.setQuota(relayQuota{total: 1, resetDay: 1})
	for i := 0; i < 3; i++ {
		p.ok(p.a.emitAck("transfer-v2-put", with(first, "chunkIndex", i, "chunk", v2ChunkOf(data, i))))
	}
	// A cancelled file gives its reservation back.
	p.setQuota(relayQuota{total: 2*size - 1, resetDay: 1})
	p.ok(p.a.emitAck("transfer-v2-cancel", first))
	if got := p.ok(p.a.emitAck("transfer-v2-relay-start", second)); got["blocked"] != nil {
		t.Fatalf("still blocked: %#v", got)
	}
}

func TestLargeFilesNeverUseTheRelay(t *testing.T) {
	p := newV2Pair(t)
	offer := with(v2OfferFor(p.b, v2Data(1, 0)), "fileSize", config.MaxRelayFileSize+1)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	if got := p.ok(p.b.emitAck("transfer-v2-accept", id)); got["blocked"] != "too_large" {
		t.Fatalf("a large file may use the relay: %#v", got)
	}
	p.bad("too_large", p.a.emitAck("transfer-v2-relay-start", id))
	p.bad("invalid", p.a.emitAck("transfer-v2-offer", with(v2OfferFor(p.b, v2Data(1, 0)), "fileSize", config.MaxFileSize+1)))
}

func TestRepeatedPullsAreLimited(t *testing.T) {
	p := newV2Pair(t)
	data := v2Data(1, 0)
	offer := v2OfferFor(p.b, data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.ok(p.a.emitAck("transfer-v2-put", with(id, "chunkIndex", 0, "chunk", v2ChunkOf(data, 0))))
	for i := 0; i < config.TransferWindow+2; i++ {
		p.ok(p.b.emitAck("transfer-v2-pull", with(id, "chunkIndex", 0)))
	}
	p.bad("capacity", p.b.emitAck("transfer-v2-pull", with(id, "chunkIndex", 0)))
}
