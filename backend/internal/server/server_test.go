package server

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/gorilla/websocket"

	"sendcopy-backend/internal/store"
)

type testEnv struct {
	t       *testing.T
	url     string
	server  *Server
	db      *store.DB
	httpSrv *httptest.Server
}

func newTestEnv(t *testing.T) *testEnv {
	t.Helper()
	db, err := store.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	srv := New(db)
	httpSrv := httptest.NewServer(srv.Handler())
	env := &testEnv{t: t, url: httpSrv.URL, server: srv, db: db, httpSrv: httpSrv}
	t.Cleanup(func() {
		httpSrv.Close()
		srv.Close()
		db.Close()
	})
	return env
}

type testClient struct {
	t        *testing.T
	conn     *websocket.Conn
	socketID string
	writeMu  sync.Mutex
	eventMu  sync.Mutex
	events   map[string][]chan map[string]any
	pending  map[uint64]chan map[string]any
	closed   chan struct{}
	nextAck  uint64
	deviceID string
	name     string
	platform string
	pub      ed25519.PublicKey
	priv     ed25519.PrivateKey
}

func waitChan[T any](t *testing.T, ch <-chan T, what string) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for %s", what)
		var zero T
		return zero
	}
}

func waitNoEvent[T any](t *testing.T, ch <-chan T, d time.Duration, what string) {
	t.Helper()
	select {
	case v := <-ch:
		t.Fatalf("unexpected %s: %#v", what, v)
	case <-time.After(d):
	}
}

func (e *testEnv) connectDevice(deviceID, name, platform string) *testClient {
	e.t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		e.t.Fatalf("generate key: %v", err)
	}
	return e.connectDeviceWithKey(deviceID, name, platform, pub, priv)
}

// Minimal correlated Engine.IO v4 / Socket.IO client for integration tests.
// The previous third-party Go client could drop events/ACKs during bursts.
// Use the same direct WebSocket packet framing as the Rust core, including
// binary attachments, one reader and serialized writes.

func (e *testEnv) connectDeviceWithKey(deviceID, name, platform string, pub ed25519.PublicKey, priv ed25519.PrivateKey) *testClient {
	e.t.Helper()
	conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(e.url, "http")+"/socket.io/?EIO=4&transport=websocket", nil)
	if err != nil {
		e.t.Fatalf("dial websocket: %v", err)
	}
	tc := &testClient{t: e.t, conn: conn, deviceID: deviceID, name: name, platform: platform, pub: pub, priv: priv,
		events: make(map[string][]chan map[string]any), closed: make(chan struct{})}
	e.t.Cleanup(tc.close)
	// Complete Engine.IO and Socket.IO namespace handshake before registering
	// the authenticated client. Preserve any challenge already queued on wire.
	conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	_, packet, err := conn.ReadMessage()
	if err != nil || !strings.HasPrefix(string(packet), "0") {
		e.t.Fatalf("Engine.IO open: %q %v", packet, err)
	}
	if err := conn.WriteMessage(websocket.TextMessage, []byte("40")); err != nil {
		e.t.Fatal(err)
	}
	for {
		_, packet, err = conn.ReadMessage()
		if err != nil {
			e.t.Fatalf("namespace connect: %v", err)
		}
		if strings.HasPrefix(string(packet), "40") {
			var session struct {
				SID string `json:"sid"`
			}
			if err := json.Unmarshal(packet[2:], &session); err != nil || session.SID == "" {
				e.t.Fatalf("invalid session: %q %v", packet, err)
			}
			tc.socketID = session.SID
			break
		}
		if string(packet) == "2" {
			if err := conn.WriteMessage(websocket.TextMessage, []byte("3")); err != nil {
				e.t.Fatal(err)
			}
		} else {
			e.t.Fatalf("unexpected namespace packet %q", packet)
		}
	}
	if err := conn.SetReadDeadline(time.Time{}); err != nil {
		e.t.Fatal(err)
	}
	challenges := tc.on("auth-challenge")
	authSuccess := tc.on("auth-success")
	go tc.readWire()
	var challenge string
	select {
	case value := <-challenges:
		challenge, _ = value["challenge"].(string)
	case <-time.After(500 * time.Millisecond):
		result := tc.emitAck("get-auth-challenge", nil)
		challenge, _ = result["challenge"].(string)
		if result["success"] != true {
			e.t.Fatalf("auth challenge recovery: %#v", result)
		}
	case <-tc.closed:
		e.t.Fatal("socket closed before auth challenge")
	}
	if challenge == "" {
		e.t.Fatal("empty auth challenge")
	}
	signature := ed25519.Sign(priv, []byte(challenge))
	authAck := tc.emitAck("auth-response", map[string]any{
		"deviceId": deviceID, "publicKey": base64.StdEncoding.EncodeToString(pub),
		"signature":  base64.StdEncoding.EncodeToString(signature),
		"deviceInfo": map[string]any{"deviceId": deviceID, "deviceName": name, "platform": platform},
	})
	if authAck["success"] != true {
		e.t.Fatalf("auth failed: %#v", authAck)
	}
	waitChan(e.t, authSuccess, "auth-success")
	return tc
}

func (c *testClient) readWire() {
	defer close(c.closed)
	var header map[string]any
	var headerID uint64
	for {
		kind, packet, err := c.conn.ReadMessage()
		if err != nil {
			return
		}
		if kind == websocket.BinaryMessage && header != nil {
			header["chunk"] = append([]byte(nil), packet...)
			c.resolve(headerID, header)
			header = nil
			continue
		}
		if kind != websocket.TextMessage {
			return
		}
		text := string(packet)
		switch {
		case text == "2":
			c.writeMu.Lock()
			err = c.conn.WriteMessage(websocket.TextMessage, []byte("3"))
			c.writeMu.Unlock()
			if err != nil {
				return
			}
		case strings.HasPrefix(text, "42"):
			var args []json.RawMessage
			if json.Unmarshal(packet[2:], &args) != nil || len(args) == 0 {
				return
			}
			var event string
			if json.Unmarshal(args[0], &event) != nil {
				return
			}
			value := map[string]any{}
			if len(args) > 1 && json.Unmarshal(args[1], &value) != nil {
				return
			}
			c.eventMu.Lock()
			for _, ch := range c.events[event] {
				select {
				case ch <- value:
				default:
					c.eventMu.Unlock()
					return
				}
			}
			c.eventMu.Unlock()
		case strings.HasPrefix(text, "43"), strings.HasPrefix(text, "461-"):
			start := 2
			if text[1] == '6' {
				start = 4
			}
			pos := strings.IndexByte(text, '[')
			if pos <= start {
				return
			}
			id, err := strconv.ParseUint(text[start:pos], 10, 64)
			var args []map[string]any
			if err != nil || json.Unmarshal(packet[pos:], &args) != nil || len(args) != 1 {
				return
			}
			if start == 4 {
				header, headerID = args[0], id
				continue
			}
			c.resolve(id, args[0])
		case text == "41" || text == "1":
			return
		default:
			return
		}
	}
}

func (c *testClient) on(event string) <-chan map[string]any {
	ch := make(chan map[string]any, 256)
	c.eventMu.Lock()
	defer c.eventMu.Unlock()
	c.events[event] = append(c.events[event], ch)
	return ch
}

func (c *testClient) resolve(id uint64, value map[string]any) {
	c.eventMu.Lock()
	defer c.eventMu.Unlock()
	if ch := c.pending[id]; ch != nil {
		ch <- value
		delete(c.pending, id)
	}
}

func (c *testClient) emitAck(event string, payload any) map[string]any {
	c.t.Helper()
	return c.wait(event, c.send(event, payload))
}

func (c *testClient) wait(what string, reply <-chan map[string]any) map[string]any {
	c.t.Helper()
	select {
	case value := <-reply:
		return value
	case <-c.closed:
		c.t.Fatalf("socket closed while waiting for %s ACK", what)
	case <-time.After(5 * time.Second):
		c.t.Fatalf("timed out waiting for %s ACK", what)
	}
	return nil
}

// send issues a command without waiting, so tests can park requests.
func (c *testClient) send(event string, payload any) <-chan map[string]any {
	c.t.Helper()
	reply := make(chan map[string]any, 1)
	c.eventMu.Lock()
	if c.pending == nil {
		c.pending = map[uint64]chan map[string]any{}
	}
	c.nextAck++
	id := c.nextAck
	c.pending[id] = reply
	c.eventMu.Unlock()
	args := []any{event}
	var binary []byte
	hasBinary := false
	if fields, ok := payload.(map[string]any); ok {
		if data, ok := fields["chunk"].([]byte); ok {
			copyFields := make(map[string]any, len(fields))
			for k, v := range fields {
				copyFields[k] = v
			}
			copyFields["chunk"] = map[string]any{"_placeholder": true, "num": 0}
			payload = copyFields
			binary = data
			hasBinary = true
		}
	}
	if payload != nil {
		args = append(args, payload)
	}
	body, err := json.Marshal(args)
	if err != nil {
		c.t.Fatal(err)
	}
	prefix := "42"
	if hasBinary {
		prefix = "451-"
	}
	c.writeMu.Lock()
	err = c.conn.WriteMessage(websocket.TextMessage, []byte(prefix+strconv.FormatUint(id, 10)+string(body)))
	if err == nil && hasBinary {
		err = c.conn.WriteMessage(websocket.BinaryMessage, binary)
	}
	c.writeMu.Unlock()
	if err != nil {
		c.t.Fatalf("write %s: %v", event, err)
	}
	return reply
}

func (c *testClient) close() {
	c.conn.Close()
}

func TestHealthAndGroupRoutes(t *testing.T) {
	env := newTestEnv(t)
	resp, err := http.Get(env.url + "/health")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("health status %d", resp.StatusCode)
	}
	var health map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&health); err != nil {
		t.Fatal(err)
	}
	if health["status"] != "ok" {
		t.Fatalf("unexpected health: %#v", health)
	}

	resp2, err := http.Get(env.url + "/group/does-not-exist")
	if err != nil {
		t.Fatal(err)
	}
	defer resp2.Body.Close()
	if resp2.StatusCode != 404 {
		t.Fatalf("expected 404, got %d", resp2.StatusCode)
	}
}

func TestAuthPairingAndClipboardSync(t *testing.T) {
	env := newTestEnv(t)
	a := env.connectDevice("device-a", "Device A", "macos")
	b := env.connectDevice("device-b", "Device B", "ios")
	defer a.close()
	defer b.close()

	codeAck := a.emitAck("generate-pairing-code", nil)
	if codeAck["success"] != true {
		t.Fatalf("generate code failed: %#v", codeAck)
	}
	code, _ := codeAck["pairingCode"].(string)

	bDevicesUpdated := b.on("devices-updated")
	aDevicesUpdated := a.on("devices-updated")
	bPaired := b.on("device-paired")

	pairAck := a.emitAck("pair-device", map[string]any{
		"pairingCode": code,
		"deviceInfo": map[string]any{
			"deviceId":   a.deviceID,
			"deviceName": a.name,
			"platform":   a.platform,
		},
	})
	if pairAck["success"] != true {
		t.Fatalf("pair A failed: %#v", pairAck)
	}
	pairAckB := b.emitAck("pair-device", map[string]any{
		"pairingCode": code,
		"deviceInfo": map[string]any{
			"deviceId":   b.deviceID,
			"deviceName": b.name,
			"platform":   b.platform,
		},
	})
	if pairAckB["success"] != true {
		t.Fatalf("pair B failed: %#v", pairAckB)
	}
	waitChan(t, bPaired, "device-paired")
	var updated map[string]any
	var devices []any
	for len(devices) < 2 {
		updated = waitChan(t, aDevicesUpdated, "devices-updated A")
		devices, _ = updated["devices"].([]any)
	}
	waitChan(t, bDevicesUpdated, "devices-updated B")

	// B receives broadcast clipboard update from A.
	bUpdate := b.on("clipboard-update")
	ack := a.emitAck("sync-clipboard", map[string]any{
		"id":        "clip-1",
		"text":      "hello world",
		"timestamp": "2026-12-17T12:00:00.000Z",
	})
	if ack["success"] != true {
		t.Fatalf("sync ack: %#v", ack)
	}
	update := waitChan(t, bUpdate, "clipboard-update")
	if update["text"] != "hello world" || update["id"] != "clip-1" {
		t.Fatalf("unexpected clipboard update: %#v", update)
	}
	from, _ := update["from"].(map[string]any)
	if from["deviceId"] != "device-a" || from["deviceName"] != "Device A" || from["platform"] != "macos" {
		t.Fatalf("unexpected from: %#v", from)
	}

	// Targeted sync to B only.
	bUpdate2 := b.on("clipboard-update")
	ack = a.emitAck("sync-clipboard", map[string]any{
		"id":             "clip-2",
		"text":           "targeted",
		"timestamp":      "2026-12-17T12:01:00.000Z",
		"targetDeviceId": "device-b",
	})
	if ack["success"] != true {
		t.Fatalf("targeted sync ack: %#v", ack)
	}
	update2 := waitChan(t, bUpdate2, "targeted clipboard-update")
	if update2["text"] != "targeted" {
		t.Fatalf("unexpected targeted update: %#v", update2)
	}
}

// Neither device belongs to a group, which is the main use of one-time codes.
func TestOneTimeFileClaim(t *testing.T) {
	env := newTestEnv(t)
	a := env.connectDevice("device-ua", "Sender", "macos")
	b := env.connectDevice("device-ub", "Receiver", "windows")
	c := env.connectDevice("device-uc", "Other", "linux")
	defer a.close()
	defer b.close()
	defer c.close()

	created := a.emitAck("create-one-time-file", map[string]any{"fileName": "a.bin", "fileSize": 3})
	code, _ := created["code"].(string)
	req := map[string]any{"code": code}
	if status := a.emitAck("one-time-status", req); status["status"] != "ready" {
		t.Fatalf("unexpected fresh status: %#v", status)
	}
	ready := a.on("one-time-file-ready-to-send")
	before := time.Now()
	claim := b.emitAck("claim-one-time-transfer", req)
	if claim["success"] != true || claim["fileName"] != "a.bin" || claim["senderDeviceName"] != "Sender" || claim["creatorDevicePlatform"] != "macos" {
		t.Fatalf("claim failed: %#v", claim)
	}
	// Preparing and hashing a large file must not outlive the code.
	expires, err := time.Parse(time.RFC3339, claim["expiresAt"].(string))
	if err != nil || expires.Sub(before) < 9*time.Minute {
		t.Fatalf("claim did not extend the code: %v %v", expires, err)
	}
	if event := waitChan(t, ready, "ready event"); event["receiverDeviceId"] != "device-ub" {
		t.Fatalf("unexpected ready event: %#v", event)
	}
	// A repeated claim is the same claim and reminds the creator again.
	if again := b.emitAck("claim-one-time-transfer", req); again["success"] != true || again["expiresAt"] != claim["expiresAt"] {
		t.Fatalf("claim retry failed: %#v", again)
	}
	waitChan(t, ready, "repeated ready event")
	for _, peer := range []*testClient{a, b} {
		status := peer.emitAck("one-time-status", req)
		if status["status"] != "claimed" || status["receiverDeviceId"] != "device-ub" || status["receiverDeviceName"] != "Receiver" {
			t.Fatalf("unexpected claimed status: %#v", status)
		}
	}
	if status := c.emitAck("one-time-status", req); status["code"] != "unavailable" {
		t.Fatalf("outsider learned the code state: %#v", status)
	}
	if other := c.emitAck("claim-one-time-transfer", req); other["success"] != false {
		t.Fatalf("second device claimed the code: %#v", other)
	}
}

// Text stored by the MCP server stays available to its claimant until the
// claimant confirms it, so a lost reply does not lose the text.
func TestOneTimeStoredTextNeedsReceipt(t *testing.T) {
	env := newTestEnv(t)
	b := env.connectDevice("device-tb", "Receiver", "ios")
	c := env.connectDevice("device-tc", "Other", "ios")
	defer b.close()
	defer c.close()
	text := "mcp secret"
	created, err := env.db.CreateOneTimeClipboardTransfer("device-ta", &text)
	if err != nil {
		t.Fatal(err)
	}
	req := map[string]any{"code": created.Code}
	for range 2 {
		if claim := b.emitAck("claim-one-time-transfer", req); claim["success"] != true || claim["text"] != text {
			t.Fatalf("claim failed: %#v", claim)
		}
	}
	if ack := c.emitAck("one-time-received", req); ack["success"] != false {
		t.Fatalf("another device confirmed the text: %#v", ack)
	}
	for range 2 {
		if ack := b.emitAck("one-time-received", req); ack["success"] != true {
			t.Fatalf("receipt failed: %#v", ack)
		}
	}
	stored, err := env.db.GetOneTimeTransfer(created.Code)
	if err != nil || stored == nil || stored.Status != "COMPLETED" || stored.Content != nil {
		t.Fatalf("text was not consumed: %#v %v", stored, err)
	}
	if claim := b.emitAck("claim-one-time-transfer", req); claim["success"] != false {
		t.Fatalf("code was reusable: %#v", claim)
	}
}

func TestOneTimeClaimWithoutGroupNeedsCreatorOnline(t *testing.T) {
	env := newTestEnv(t)
	a := env.connectDevice("device-xa", "Sender", "macos")
	b := env.connectDevice("device-xb", "Receiver", "windows")
	defer b.close()

	created := a.emitAck("create-one-time-file", map[string]any{"fileName": "a.bin", "fileSize": 3})
	code, _ := created["code"].(string)
	a.close()
	// The claim limit allows three attempts; the relay needs a moment to see the disconnect.
	time.Sleep(300 * time.Millisecond)
	claim := b.emitAck("claim-one-time-transfer", map[string]any{"code": code})
	if claim["success"] != false || claim["error"] != "Sender is offline. Ask them to open SendCopy and try again." {
		t.Fatalf("expected offline error: %#v", claim)
	}
	transfer, err := env.db.GetOneTimeTransfer(code)
	if err != nil || transfer == nil || transfer.Status != "READY" {
		t.Fatalf("code should stay unclaimed: %#v %v", transfer, err)
	}
}

func TestCloseStopsBackground(t *testing.T) {
	// The test bubble fails if any worker outlives Close.
	synctest.Test(t, func(t *testing.T) {
		srv := &Server{}
		srv.StartBackground()
		synctest.Wait()
		srv.Close()
		srv.StartBackground()
	})
}

func TestMCPRoutes(t *testing.T) {
	env := newTestEnv(t)
	a := env.connectDevice("device-mcp", "Laptop", "macos")
	defer a.close()

	codeAck := a.emitAck("generate-pairing-code", nil)
	code, _ := codeAck["pairingCode"].(string)
	pairAck := a.emitAck("pair-device", map[string]any{
		"pairingCode": code,
		"deviceInfo": map[string]any{
			"deviceId":   a.deviceID,
			"deviceName": a.name,
			"platform":   a.platform,
		},
	})
	if pairAck["success"] != true {
		t.Fatalf("pair failed: %#v", pairAck)
	}
	keyAck := a.emitAck("generate-api-key", map[string]any{"name": "test-key"})
	if keyAck["success"] != true {
		t.Fatalf("api key failed: %#v", keyAck)
	}
	apiKey, _ := keyAck["apiKey"].(string)

	// Unauthorized request fails.
	resp, err := http.Get(env.url + "/api/mcp/devices")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 401 {
		t.Fatalf("expected 401, got %d", resp.StatusCode)
	}

	doJSON := func(method, path string, body any) (int, map[string]any) {
		var reader io.Reader
		if body != nil {
			encoded, _ := json.Marshal(body)
			reader = bytes.NewReader(encoded)
		}
		req, err := http.NewRequest(method, env.url+path, reader)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("Authorization", "Bearer "+apiKey)
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var decoded map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&decoded)
		return resp.StatusCode, decoded
	}

	status, devicesResp := doJSON(http.MethodGet, "/api/mcp/devices", nil)
	if status != 200 || devicesResp["success"] != true {
		t.Fatalf("devices failed: %d %#v", status, devicesResp)
	}
	list, _ := devicesResp["devices"].([]any)
	if len(list) != 1 {
		t.Fatalf("expected 1 device, got %#v", devicesResp)
	}

	// Simulate a persisted socket ID whose connection has already gone away.
	if _, err := env.db.AddDevice(code, store.DeviceInfoInput{DeviceID: "stale", DeviceName: "Offline", Platform: "ios", SocketID: "gone"}); err != nil {
		t.Fatal(err)
	}
	status, stale := doJSON(http.MethodPost, "/api/mcp/clipboard", map[string]any{"text": "private", "targetDeviceId": "stale"})
	if status != http.StatusConflict || stale["success"] == true {
		t.Fatalf("stale socket reported as online: %d %#v", status, stale)
	}

	aUpdates := a.on("clipboard-update")
	for _, target := range []any{nil, "", "  ", false, 0, 42} {
		status, _ := doJSON(http.MethodPost, "/api/mcp/clipboard", map[string]any{"text": "private", "targetDeviceId": target})
		if status != http.StatusBadRequest {
			t.Fatalf("invalid target %v returned %d", target, status)
		}
	}
	go func() {
		select {
		case msg := <-aUpdates:
			a.writeMu.Lock()
			defer a.writeMu.Unlock()
			data, _ := json.Marshal([]any{"mcp-clipboard-received", map[string]any{"id": msg["id"]}})
			if err := a.conn.WriteMessage(websocket.TextMessage, append([]byte("42"), data...)); err != nil {
				t.Error(err)
			}
		case <-time.After(3 * time.Second):
		}
	}()
	observed := a.on("clipboard-update")
	status, clipResp := doJSON(http.MethodPost, "/api/mcp/clipboard", map[string]any{"text": "from mcp"})
	if status != 200 || clipResp["success"] != true || clipResp["sentTo"] != "group" || clipResp["deliveredCount"] != float64(1) || clipResp["queuedCount"] != float64(1) {
		t.Fatalf("mcp clipboard failed: %d %#v", status, clipResp)
	}
	update := waitChan(t, observed, "mcp clipboard-update")
	if update["text"] != "from mcp" {
		t.Fatalf("unexpected mcp update: %#v", update)
	}
	from, _ := update["from"].(map[string]any)
	if from["deviceName"] != "Laptop" || from["platform"] != "macos" {
		t.Fatalf("unexpected from: %#v", from)
	}

	status, unconfirmed := doJSON(http.MethodPost, "/api/mcp/clipboard", map[string]any{"text": "legacy", "targetDeviceId": a.deviceID})
	if status != http.StatusAccepted || unconfirmed["queuedCount"] != float64(1) || unconfirmed["deliveredCount"] != float64(0) {
		t.Fatalf("unexpected unconfirmed delivery: %d %#v", status, unconfirmed)
	}
	env.server.mu.Lock()
	pending := len(env.server.mcpReceipts)
	env.server.mu.Unlock()
	if pending != 0 {
		t.Fatalf("leaked %d receipts", pending)
	}

	status, oneTimeResp := doJSON(http.MethodPost, "/api/mcp/one-time/clipboard", map[string]any{"text": "mcp secret"})
	if status != 200 || oneTimeResp["success"] != true {
		t.Fatalf("mcp one-time failed: %d %#v", status, oneTimeResp)
	}
	if validity, _ := oneTimeResp["validitySeconds"].(float64); validity != 60 {
		t.Fatalf("unexpected validity: %#v", oneTimeResp)
	}
}

func TestOneTimeFileClaimNeedsLiveCreatorSocket(t *testing.T) {
	env := newTestEnv(t)
	a := env.connectDevice("device-ra", "Race Sender", "macos")
	b := env.connectDevice("device-rb", "Race Receiver", "ios")
	defer a.close()
	defer b.close()

	pairOwnGroup := func(c *testClient) string {
		ack := c.emitAck("generate-pairing-code", nil)
		code, _ := ack["pairingCode"].(string)
		pairAck := c.emitAck("pair-device", map[string]any{
			"pairingCode": code,
			"deviceInfo":  map[string]any{"deviceId": c.deviceID, "deviceName": c.name, "platform": c.platform},
		})
		if pairAck["success"] != true {
			t.Fatalf("pair failed: %#v", pairAck)
		}
		return code
	}
	aGroup := pairOwnGroup(a)
	pairOwnGroup(b)

	createAck := a.emitAck("create-one-time-file", map[string]any{
		"fileName": "race.bin",
		"fileSize": 3,
		"mimeType": "application/octet-stream",
	})
	if createAck["success"] != true {
		t.Fatalf("create one-time file failed: %#v", createAck)
	}
	code, _ := createAck["code"].(string)

	// Simulate a stale socket_id: precheck passes, but the live socket is gone.
	if _, err := env.db.AddDevice(aGroup, store.DeviceInfoInput{
		SocketID:   "ghost-socket",
		DeviceID:   a.deviceID,
		DeviceName: a.name,
		Platform:   a.platform,
	}); err != nil {
		t.Fatal(err)
	}
	firstClaim := b.emitAck("claim-one-time-transfer", map[string]any{"code": code})
	if firstClaim["success"] != false || firstClaim["code"] != "sender_offline" {
		t.Fatalf("expected offline error, got %#v", firstClaim)
	}
	transfer, err := env.db.GetOneTimeTransfer(code)
	if err != nil {
		t.Fatal(err)
	}
	if transfer == nil || transfer.Status != "READY" || transfer.ClaimedByDeviceID != nil {
		t.Fatalf("the code was consumed: %#v", transfer)
	}

	// Restoring the sender's real socket lets the code be claimed again.
	if _, err := env.db.AddDevice(aGroup, store.DeviceInfoInput{
		SocketID:   a.socketID,
		DeviceID:   a.deviceID,
		DeviceName: a.name,
		Platform:   a.platform,
	}); err != nil {
		t.Fatal(err)
	}
	secondClaim := b.emitAck("claim-one-time-transfer", map[string]any{"code": code})
	if secondClaim["success"] != true || secondClaim["transferType"] != "FILE" {
		t.Fatalf("expected successful re-claim, got %#v", secondClaim)
	}
}

func TestClipboardApprovalTimeout(t *testing.T) {
	env := newTestEnv(t)
	env.server.offerTimeout = 30 * time.Millisecond
	a := env.connectDevice("device-ta", "Timed Sender", "macos")
	b := env.connectDevice("device-tb", "Timed Receiver", "ios")
	defer a.close()
	defer b.close()

	codeAck := b.emitAck("generate-pairing-code", nil)
	code, _ := codeAck["pairingCode"].(string)
	pairAck := b.emitAck("pair-device", map[string]any{
		"pairingCode": code,
		"deviceInfo":  map[string]any{"deviceId": b.deviceID, "deviceName": b.name, "platform": b.platform},
	})
	if pairAck["success"] != true {
		t.Fatalf("pair B failed: %#v", pairAck)
	}
	addAck := b.emitAck("add-known-device", map[string]any{
		"knownDeviceInfo": map[string]any{
			"deviceId":    a.deviceID,
			"deviceName":  a.name,
			"platform":    a.platform,
			"fingerprint": nil,
		},
		"settings": map[string]any{"transferType": "both", "action": "ask", "tag": nil},
	})
	if addAck["success"] != true {
		t.Fatalf("add known failed: %#v", addAck)
	}
	incoming := b.on("clipboard-incoming")
	rejected := a.on("clipboard-rejected")
	ack := a.emitAck("sync-clipboard", map[string]any{
		"id":                  "timeout-clip",
		"text":                "will time out",
		"timestamp":           "2026-12-17T12:00:00.000Z",
		"targetDeviceId":      b.deviceID,
		"knownDeviceTransfer": true,
	})
	if ack["success"] != true || ack["pending"] != true {
		t.Fatalf("expected pending offer, got %#v", ack)
	}
	transferID, _ := ack["clipboardTransferId"].(string)
	inc := waitChan(t, incoming, "clipboard-incoming")
	if inc["text"] != "will time out" {
		t.Fatalf("unexpected incoming: %#v", inc)
	}
	rej := waitChan(t, rejected, "clipboard-rejected timeout")
	if rej["reason"] != "timeout" || rej["clipboardTransferId"] != transferID {
		t.Fatalf("unexpected rejection: %#v", rej)
	}
	// Pending offer is gone after timeout.
	acceptAck := b.emitAck("clipboard-accept", map[string]any{"clipboardTransferId": transferID})
	if acceptAck["success"] != false || acceptAck["error"] != "Clipboard offer not found" {
		t.Fatalf("expected offer missing, got %#v", acceptAck)
	}
}

func TestKnownDeviceClipboardApproval(t *testing.T) {
	env := newTestEnv(t)
	a := env.connectDevice("device-ka", "Known Sender", "macos")
	b := env.connectDevice("device-kb", "Known Receiver", "ios")
	defer a.close()
	defer b.close()

	// B must have a paired device row so its socket is routable.
	codeAck := b.emitAck("generate-pairing-code", nil)
	code, _ := codeAck["pairingCode"].(string)
	pairAck := b.emitAck("pair-device", map[string]any{
		"pairingCode": code,
		"deviceInfo":  map[string]any{"deviceId": b.deviceID, "deviceName": b.name, "platform": b.platform},
	})
	if pairAck["success"] != true {
		t.Fatalf("pair B failed: %#v", pairAck)
	}

	// Receiver (B) saves A with action allow.
	addAck := b.emitAck("add-known-device", map[string]any{
		"knownDeviceInfo": map[string]any{
			"deviceId":    a.deviceID,
			"deviceName":  a.name,
			"platform":    a.platform,
			"fingerprint": nil,
		},
		"settings": map[string]any{"transferType": "both", "action": "allow", "tag": nil},
	})
	if addAck["success"] != true {
		t.Fatalf("add known failed: %#v", addAck)
	}

	bUpdate := b.on("clipboard-update")
	ack := a.emitAck("sync-clipboard", map[string]any{
		"id":                  "known-allow",
		"text":                "allowed",
		"timestamp":           "2026-12-17T12:00:00.000Z",
		"targetDeviceId":      b.deviceID,
		"knownDeviceTransfer": true,
	})
	if ack["success"] != true {
		t.Fatalf("known allow sync failed: %#v", ack)
	}
	update := waitChan(t, bUpdate, "known clipboard-update")
	if update["text"] != "allowed" {
		t.Fatalf("unexpected update: %#v", update)
	}

	// Switch B's setting for A to ask.
	upd := b.emitAck("update-known-device-settings", map[string]any{
		"knownDeviceId": a.deviceID,
		"settings":      map[string]any{"action": "ask"},
	})
	if upd["success"] != true {
		t.Fatalf("update settings failed: %#v", upd)
	}

	incoming := b.on("clipboard-incoming")
	ack = a.emitAck("sync-clipboard", map[string]any{
		"id":                  "known-ask",
		"text":                "needs approval",
		"timestamp":           "2026-12-17T12:01:00.000Z",
		"targetDeviceId":      b.deviceID,
		"knownDeviceTransfer": true,
	})
	if ack["success"] != true || ack["pending"] != true {
		t.Fatalf("expected pending, got %#v", ack)
	}
	transferID, _ := ack["clipboardTransferId"].(string)
	inc := waitChan(t, incoming, "clipboard-incoming")
	if inc["text"] != "needs approval" {
		t.Fatalf("unexpected incoming: %#v", inc)
	}

	acceptedEvent := a.on("clipboard-accepted")
	bUpdate2 := b.on("clipboard-update")
	acceptAck := b.emitAck("clipboard-accept", map[string]any{"clipboardTransferId": transferID})
	if acceptAck["success"] != true {
		t.Fatalf("accept failed: %#v", acceptAck)
	}
	update = waitChan(t, bUpdate2, "accepted clipboard-update")
	if update["text"] != "needs approval" {
		t.Fatalf("unexpected accepted update: %#v", update)
	}
	accepted := waitChan(t, acceptedEvent, "clipboard-accepted")
	if accepted["clipboardTransferId"] != transferID {
		t.Fatalf("unexpected accepted: %#v", accepted)
	}

	// Persisted settings listing has remoteAction/tag fields.
	listAck := b.emitAck("get-known-devices", nil)
	if listAck["success"] != true {
		t.Fatalf("get known failed: %#v", listAck)
	}
	known, _ := listAck["knownDevices"].([]any)
	if len(known) != 1 {
		t.Fatalf("expected 1 known device, got %#v", listAck)
	}
	kmap, _ := known[0].(map[string]any)
	if kmap["action"] != "ask" || kmap["remoteAction"] != nil {
		t.Fatalf("unexpected known device: %#v", kmap)
	}
}

func TestPairingCodeOnlyAdmitsDevicesWhileOpen(t *testing.T) {
	env := newTestEnv(t)
	env.server.joinWindow = 400 * time.Millisecond
	a := env.connectDevice("device-a", "Device A", "macos")
	b := env.connectDevice("device-b", "Device B", "ios")
	defer a.close()
	defer b.close()

	code, _ := a.emitAck("generate-pairing-code", nil)["pairingCode"].(string)
	pair := func(c *testClient) map[string]any {
		return c.emitAck("pair-device", map[string]any{
			"pairingCode": code,
			"deviceInfo":  map[string]any{"deviceId": c.deviceID, "deviceName": "Device", "platform": "macos"},
		})
	}
	if ack := pair(a); ack["success"] != true {
		t.Fatalf("creator could not pair: %#v", ack)
	}
	if ack := b.emitAck("open-pairing", nil); ack["success"] != false {
		t.Fatalf("outsider opened a group: %#v", ack)
	}
	time.Sleep(500 * time.Millisecond)
	if ack := pair(b); ack["success"] != false || ack["code"] != "approval_required" {
		t.Fatalf("closed group let a device in: %#v", ack)
	}
	if ack := pair(a); ack["success"] != true {
		t.Fatalf("member lost access: %#v", ack)
	}

	env.server.joinWindow = 5 * time.Second
	if ack := a.emitAck("open-pairing", nil); ack["success"] != true || ack["pairingCode"] != code || ack["validitySeconds"] != float64(5) {
		t.Fatalf("member could not open the group: %#v", ack)
	}
	if ack := pair(b); ack["success"] != true {
		t.Fatalf("open group refused a device: %#v", ack)
	}
}

// The reply to a command must arrive even when group events are sent to the same
// connection at that moment.
func TestEventsDoNotSwallowReplies(t *testing.T) {
	p := newV2Pair(t)
	s := p.env.server
	stop, stopped := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(stopped)
		for {
			select {
			case <-stop:
				return
			default:
				// A burst, so that some replies are queued behind an event.
				s.mu.Lock()
				for range 10 {
					s.emitTo(p.a.socketID, "devices-updated", map[string]any{"devices": []any{}})
				}
				s.mu.Unlock()
				time.Sleep(200 * time.Microsecond)
			}
		}
	}()
	defer func() { close(stop); <-stopped }()
	for range 300 {
		p.ok(p.a.emitAck("transfer-v2-list", nil))
	}
}

// Engine.IO sends OPEN before invoking the connection listeners. Widen that
// window so the client can send CONNECT before Socket.IO installs its decoder.
func TestImmediateNamespaceConnect(t *testing.T) {
	env := newTestEnv(t)
	engine := env.server.io.Engine()
	listeners := engine.Listeners("connection")
	engine.RemoveAllListeners("connection")
	if err := engine.On("connection", func(args ...any) {
		time.Sleep(100 * time.Millisecond)
		for _, listen := range listeners {
			listen(args...)
		}
	}); err != nil {
		t.Fatal(err)
	}
	client := env.connectDevice("immediate", "Immediate", "macos")
	defer client.close()
}
