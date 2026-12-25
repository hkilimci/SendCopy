package server

import (
	"encoding/json"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/store"
)

const testAdminToken = "0123456789abcdef0123456789abcdef"

func (e *testEnv) admin(token, path string, into any) (int, string) {
	e.t.Helper()
	request, err := http.NewRequest(http.MethodGet, e.url+"/api/admin/"+path, nil)
	if err != nil {
		e.t.Fatal(err)
	}
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		e.t.Fatal(err)
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		e.t.Fatal(err)
	}
	if into != nil {
		if err := json.Unmarshal(body, into); err != nil || response.StatusCode != http.StatusOK {
			e.t.Fatalf("%s: %d %s %v", path, response.StatusCode, body, err)
		}
	}
	return response.StatusCode, string(body)
}

type adminTransfers struct {
	Transfers []store.LoggedTransfer `json:"transfers"`
	More      bool                   `json:"more"`
}

// waitForTransfers reads the log until it has an entry. The relay answers a
// device before it has logged what the answer ends.
func (e *testEnv) waitForTransfers(path string) adminTransfers {
	e.t.Helper()
	var log adminTransfers
	for deadline := time.Now().Add(5 * time.Second); len(log.Transfers) == 0; time.Sleep(10 * time.Millisecond) {
		e.admin(testAdminToken, path, &log)
		if time.Now().After(deadline) {
			e.t.Fatalf("no transfer in %s", path)
		}
	}
	return log
}

func TestAdminAPINeedsItsToken(t *testing.T) {
	t.Setenv("ADMIN_TOKEN", testAdminToken)
	env := newTestEnv(t)
	for _, token := range []string{"", "wrong", testAdminToken + "x"} {
		if status, _ := env.admin(token, "stats", nil); status != http.StatusUnauthorized {
			t.Fatalf("token %q: %d", token, status)
		}
	}
	for range config.HTTPLimits["adminApi"].Max {
		env.admin("wrong", "transfers", nil)
	}
	if status, _ := env.admin("wrong", "stats", nil); status != http.StatusTooManyRequests {
		t.Fatalf("guessing is not limited: %d", status)
	}
	// Somebody who guesses does not lock the operator out.
	if status, _ := env.admin(testAdminToken, "stats", nil); status != http.StatusOK {
		t.Fatalf("the right token does not work: %d", status)
	}
	if status, _ := env.admin(testAdminToken, "stats?since=yesterday", nil); status != http.StatusBadRequest {
		t.Fatalf("wrong number accepted: %d", status)
	}
}

func TestWithoutAdminTokenNothingIsLogged(t *testing.T) {
	for _, token := range []string{"", "too-short", "# a comment behind an empty value in the .env file"} {
		t.Run("token="+token, func(t *testing.T) {
			t.Setenv("ADMIN_TOKEN", token)
			p := newV2Pair(t)
			p.relayed(p.a, p.b, v2Data(1, 0))
			if status, _ := p.env.admin(token, "stats", nil); status != http.StatusNotFound {
				t.Fatalf("the admin API is on: %d", status)
			}
			if logged, err := p.env.db.LoggedTransfers(store.LogFilter{}, 10); err != nil || len(logged) != 0 {
				t.Fatalf("logged without a token: %+v %v", logged, err)
			}
		})
	}
}

func TestAdminSeesTransfersButNoSecrets(t *testing.T) {
	t.Setenv("ADMIN_TOKEN", testAdminToken)
	p := newV2Pair(t)
	data := v2Data(2, 9)
	size := int64(len(data))
	started := time.Now().Add(-time.Second).UnixMilli()

	// One file over the relay, one directly, one that stops halfway, and one
	// that is declined.
	p.relayed(p.a, p.b, data)
	open := func(name string) (map[string]any, map[string]any) {
		offer := with(v2OfferFor("v2-b", data), "fileName", name)
		p.ok(p.a.emitAck("transfer-v2-offer", offer))
		return offer, v2ID(offer)
	}
	offer, id := open("sendcopy-clipboard.scclip")
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.ok(p.b.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 3)))
	p.ok(p.b.emitAck("transfer-v2-finish", with(id, "sha256", offer["sha256"])))
	_, id = open("secret-name.pdf")
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.ok(p.b.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 1)))
	p.ok(p.a.emitAck("transfer-v2-cancel", id))
	// The direct connection ends after one part, and the relay carries the rest.
	offer, id = open("secret-name.pdf")
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.ok(p.b.emitAck("transfer-v2-lan-ack", with(id, "nextChunk", 1)))
	for i := 1; i < 3; i++ {
		p.ok(p.a.emitAck("transfer-v2-put", with(id, "chunkIndex", i, "chunk", v2ChunkOf(data, i))))
		p.ok(p.b.emitAck("transfer-v2-ack", with(id, "nextChunk", i+1)))
	}
	p.ok(p.b.emitAck("transfer-v2-finish", with(id, "sha256", offer["sha256"])))
	_, id = open("secret-name.pdf")
	p.ok(p.b.emitAck("transfer-v2-reject", id))
	// Repeating an answer adds nothing.
	p.ok(p.b.emitAck("transfer-v2-reject", id))
	p.ok(p.a.emitAck("sync-clipboard", map[string]any{"id": "1", "text": "secret text", "timestamp": isoNow()}))
	_, running := open("secret-name.pdf")
	p.ok(p.b.emitAck("transfer-v2-accept", running))
	p.ok(p.b.emitAck("transfer-v2-lan-ack", with(running, "nextChunk", 2)))

	var log adminTransfers
	_, logBody := p.env.admin(testAdminToken, "transfers", &log)
	type row struct {
		kind, transport, outcome string
		moved                    int64
	}
	want := []row{
		{"text", "relay", "completed", 11},
		{"file", "", "rejected", 0},
		{"file", "mixed", "completed", size},
		{"file", "lan", "cancelled", config.ChunkSize},
		{"clipboard", "lan", "completed", size},
		{"file", "relay", "completed", size},
	}
	if len(log.Transfers) != len(want) || log.More {
		t.Fatalf("wrong log: %s", logBody)
	}
	for i, got := range log.Transfers {
		if (row{got.Kind, got.Transport, got.Outcome, got.Moved}) != want[i] {
			t.Errorf("transfer %d: %+v instead of %+v", i, got, want[i])
		}
		if got.Sender != (store.Party{ID: "v2-a", Name: "Sender", Platform: "macos"}) || got.Receiver != (store.Party{ID: "v2-b", Name: "Receiver", Platform: "windows"}) ||
			got.Route != "paired" || got.GroupID == 0 || got.StartedAt < started || got.EndedAt < got.StartedAt {
			t.Errorf("transfer %d: %+v", i, got)
		}
	}

	var stats struct {
		store.Stats
		Now       int64            `json:"now"`
		Connected int              `json:"connected"`
		Traffic   map[string]int64 `json:"traffic"`
	}
	_, statsBody := p.env.admin(testAdminToken, "stats", &stats)
	if stats.Connected != 2 || len(stats.Groups) != 1 || len(stats.Devices) != 2 || !stats.Devices[1].Online || stats.LoggedSince < started || stats.Now < started {
		t.Fatalf("wrong statistics: %s", statsBody)
	}
	if len(stats.Links) != 1 || stats.Links[0].Count != 4 || stats.Links[0].Bytes != 3*size+11 || stats.Links[0].Receiver.Name != "Receiver" {
		t.Fatalf("wrong links: %+v", stats.Links)
	}
	if len(stats.Running) != 1 || stats.Running[0].Moved != 2*config.ChunkSize || stats.Running[0].Outcome != "accepted" || stats.Running[0].Receiver.Name != "Receiver" {
		t.Fatalf("wrong running transfers: %+v", stats.Running)
	}
	if stats.Traffic["bytes"] != size || stats.Traffic["resetsAt"] == 0 {
		t.Fatalf("wrong traffic: %+v", stats.Traffic)
	}
	code := p.code.(string)
	for _, secret := range []string{code, "secret", offer["sha256"].(string), running["transferId"].(string)} {
		if strings.Contains(statsBody+logBody, secret) {
			t.Errorf("the admin API shows %q", secret)
		}
	}
}

func TestTransfersOfADeviceThatLeavesKeepItsName(t *testing.T) {
	t.Setenv("ADMIN_TOKEN", testAdminToken)
	p := newV2Pair(t)
	p.ok(p.a.emitAck("transfer-v2-offer", v2OfferFor("v2-b", v2Data(1, 0))))
	p.ok(p.b.emitAck("leave-group", nil))
	log := p.env.waitForTransfers("transfers")
	if len(log.Transfers) != 1 || log.Transfers[0].Outcome != "cancelled" || log.Transfers[0].Receiver != (store.Party{ID: "v2-b", Name: "Receiver", Platform: "windows"}) {
		t.Fatalf("wrong log: %+v", log)
	}
}

func TestAdminSeesOtherWaysOfText(t *testing.T) {
	t.Setenv("ADMIN_TOKEN", testAdminToken)
	env := newTestEnv(t)
	a, b := env.connectDevice("a", "Phone", "ios"), env.connectDevice("b", "Laptop", "linux")
	p := &v2Pair{t: t, env: env, a: a, b: b}
	text := "çok gizli"
	code, err := env.db.CreateOneTimeClipboardTransfer("a", &text)
	if err != nil {
		t.Fatal(err)
	}
	p.ok(b.emitAck("claim-one-time-transfer", map[string]any{"code": code.Code}))
	for range 2 {
		p.ok(b.emitAck("one-time-received", map[string]any{"code": code.Code}))
	}
	// Both devices know each other from the code now.
	p.ok(b.emitAck("add-known-device", map[string]any{"knownDeviceInfo": map[string]any{"deviceId": "a", "deviceName": "Phone", "platform": "ios"}, "settings": map[string]any{"action": "ask"}}))
	p.code = p.b.emitAck("generate-pairing-code", nil)["pairingCode"]
	p.join(b, p.code)
	incoming := b.on("clipboard-incoming")
	for _, answer := range []string{"clipboard-accept", "clipboard-reject"} {
		p.ok(a.emitAck("sync-clipboard", map[string]any{"id": "1", "text": "hello", "targetDeviceId": "b", "knownDeviceTransfer": true}))
		offer := waitChan(t, incoming, "text offer")
		p.ok(b.emitAck(answer, map[string]any{"clipboardTransferId": offer["clipboardTransferId"]}))
	}

	// An offer also ends when its sender goes away.
	p.ok(a.emitAck("sync-clipboard", map[string]any{"id": "1", "text": "hello", "targetDeviceId": "b", "knownDeviceTransfer": true}))
	waitChan(t, incoming, "text offer")
	a.close()
	log := env.waitForTransfers("transfers?outcome=cancelled")
	env.admin(testAdminToken, "transfers?"+url.Values{"device": {"a"}, "limit": {"2"}, "before": {strconv.FormatInt(log.Transfers[0].ID, 10)}}.Encode(), &log)
	if len(log.Transfers) != 2 || !log.More || log.Transfers[0].Outcome != "rejected" || log.Transfers[1].Outcome != "completed" || log.Transfers[1].Route != "known" {
		t.Fatalf("wrong texts of a known device: %+v", log)
	}
	env.admin(testAdminToken, "transfers?route=one-time", &log)
	if len(log.Transfers) != 1 || log.Transfers[0].Moved != int64(len(text)) || log.Transfers[0].GroupID != 0 ||
		log.Transfers[0].Sender.Name != "Phone" || log.Transfers[0].Receiver.Name != "Laptop" {
		t.Fatalf("wrong one-time text: %+v", log)
	}
}
