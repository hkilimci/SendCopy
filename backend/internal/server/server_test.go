package server

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"fmt"
	"maps"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"github.com/gorilla/websocket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/e2e"
	"sendcopy-backend/internal/e2e/e2etest"
	"sendcopy-backend/internal/store"
)

func newUUID() string {
	var b [16]byte
	rand.Read(b[:])
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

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
	*e2etest.Device
	deviceID string
	name     string
	platform string
	session  [32]byte
	counter  uint64
	// The relay sends the challenge once its handlers are ready.
	challenge <-chan map[string]any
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

func (e *testEnv) connectDevice(name, platform string) *testClient {
	e.t.Helper()
	c := e.dial(e2etest.New(), name, platform, 1)
	c.ok(c.signIn(nil))
	return c
}

// again connects the same device after a new start of its app.
func (e *testEnv) again(old *testClient) *testClient {
	e.t.Helper()
	c := e.dial(old.Device, old.name, old.platform, old.counter+1)
	c.ok(c.signIn(nil))
	return c
}

func (c *testClient) announcement() map[string]any {
	return map[string]any{"card": b64(c.Card(c.name, c.platform, c.counter)), "session": b64(c.Session(c.session, c.counter))}
}

// signIn answers the challenge. A test can replace fields of the answer.
func (c *testClient) signIn(other map[string]any) map[string]any {
	c.t.Helper()
	if c.nextAck == 0 {
		waitChan(c.t, c.challenge, "the challenge")
	}
	challenge, _ := c.emitAck("get-auth-challenge", nil)["challenge"].(string)
	answer := c.announcement()
	answer["origin"], answer["signature"] = "loopback", b64(c.Login("loopback", challenge))
	maps.Copy(answer, other)
	return c.emitAck("auth-response", answer)
}

func (c *testClient) ok(got map[string]any) map[string]any {
	c.t.Helper()
	if got["success"] != true {
		c.t.Fatalf("command failed: %#v", got)
	}
	return got
}

func (c *testClient) bad(code string, got map[string]any) {
	c.t.Helper()
	if got["success"] != false || got["code"] != code {
		c.t.Fatalf("expected refusal %q, got %#v", code, got)
	}
}

// Minimal correlated Engine.IO v4 / Socket.IO client for integration tests.
// The previous third-party Go client could drop events/ACKs during bursts.
// Use the same direct WebSocket packet framing as the Rust core, including
// binary attachments, one reader and serialized writes.

func (e *testEnv) dial(device *e2etest.Device, name, platform string, counter uint64) *testClient {
	e.t.Helper()
	conn, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(e.url, "http")+"/socket.io/?EIO=4&transport=websocket", nil)
	if err != nil {
		e.t.Fatalf("dial websocket: %v", err)
	}
	tc := &testClient{t: e.t, conn: conn, Device: device, deviceID: device.Key.DeviceID(), name: name, platform: platform, session: e2etest.Meeting(), counter: counter,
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
	tc.challenge = tc.on("auth-challenge")
	go tc.readWire()
	return tc
}

func (c *testClient) readWire() {
	defer close(c.closed)
	var header map[string]any
	var headerID uint64
	var headerEvent string
	for {
		kind, packet, err := c.conn.ReadMessage()
		if err != nil {
			return
		}
		if kind == websocket.BinaryMessage && header != nil {
			header["chunk"] = append([]byte(nil), packet...)
			if headerEvent != "" {
				c.push(headerEvent, header)
			} else {
				c.resolve(headerID, header)
			}
			header, headerEvent = nil, ""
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
		case strings.HasPrefix(text, "42"), strings.HasPrefix(text, "451-"):
			var args []json.RawMessage
			isBinary := text[1] == '5'
			if json.Unmarshal([]byte(strings.TrimPrefix(strings.TrimPrefix(text, "42"), "451-")), &args) != nil || len(args) == 0 {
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
			if isBinary {
				header, headerEvent = value, event
				continue
			}
			c.push(event, value)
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

func (c *testClient) push(event string, value map[string]any) {
	c.eventMu.Lock()
	defer c.eventMu.Unlock()
	for _, ch := range c.events[event] {
		select {
		case ch <- value:
		default:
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

// testGroup is a group with the devices that may change it.
type testGroup struct {
	*e2etest.Group
	t *testing.T
}

func (g *testGroup) id() string { return b64(g.ID[:]) }

func (g *testGroup) appendAs(c *testClient, from int, records ...[]byte) map[string]any {
	encoded := make([]string, len(records))
	for i, record := range records {
		encoded[i] = b64(record)
	}
	return c.emitAck("group-append", map[string]any{"groupId": g.id(), "from": from, "records": encoded})
}

// change signs a record as one device and stores it.
func (g *testGroup) change(actor *testClient, action string, subject *testClient, meeting e2e.Hash) map[string]any {
	g.t.Helper()
	record := g.Next(actor.Device, action, subject.Device, meeting)
	answer := actor.ok(g.appendAs(actor, len(g.Records), record))
	g.Add(record)
	if action == "add" {
		// Only a device that asks for the group itself takes part in it.
		subject.ok(g.read(subject, 0))
	}
	return answer
}

func (g *testGroup) read(c *testClient, from int) map[string]any {
	return c.emitAck("group-read", map[string]any{"groupId": g.id(), "from": from})
}

// group makes a group of these devices. The first one creates it.
func (e *testEnv) group(devices ...*testClient) *testGroup {
	e.t.Helper()
	g := &testGroup{Group: e2etest.NewGroup(devices[0].Device), t: e.t}
	devices[0].ok(g.appendAs(devices[0], 0, g.Records...))
	for _, device := range devices[1:] {
		g.change(devices[0], "add", device, e2etest.Meeting())
	}
	return g
}

func TestHealth(t *testing.T) {
	env := newTestEnv(t)
	resp, err := http.Get(env.url + "/health")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var health map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&health); err != nil || resp.StatusCode != 200 || health["status"] != "ok" {
		t.Fatalf("unexpected health: %d %#v %v", resp.StatusCode, health, err)
	}
}

func TestSignIn(t *testing.T) {
	env := newTestEnv(t)
	other := e2etest.New()
	dial := func() *testClient { return env.dial(e2etest.New(), "Mac", "macos", 1) }
	c := dial()
	pushed := waitChan(t, c.challenge, "the challenge")["challenge"]
	if again := c.ok(c.emitAck("get-auth-challenge", nil))["challenge"]; again != pushed {
		t.Fatalf("another challenge: %v and %v", pushed, again)
	}
	c.bad("unauthenticated", c.emitAck("get-peers", nil))
	// Another relay got this answer and forwards it here.
	c.bad("wrong_origin", c.signIn(map[string]any{"origin": "wss://evil.example"}))
	if answer := c.ok(c.signIn(nil)); answer["deviceId"] != c.deviceID {
		t.Fatalf("another device: %#v", answer)
	}
	for name, change := range map[string]func(c *testClient) map[string]any{
		"signed for another challenge": func(c *testClient) map[string]any {
			return map[string]any{"signature": b64(c.Login("loopback", "old"))}
		},
		"signed for another relay": func(c *testClient) map[string]any {
			return map[string]any{"signature": b64(c.Login("wss://evil.example", "x"))}
		},
		"the card of somebody else":    func(*testClient) map[string]any { return map[string]any{"card": b64(other.Card("Mac", "macos", 1))} },
		"the session of somebody else": func(c *testClient) map[string]any { return map[string]any{"session": b64(other.Session(c.session, 1))} },
		"no card":                      func(*testClient) map[string]any { return map[string]any{"card": nil} },
	} {
		c := dial()
		if answer := c.signIn(change(c)); answer["success"] != false {
			t.Errorf("%s: accepted", name)
		}
	}

	// A new connection of the same device replaces the old one.
	env.again(c)
	waitChan(t, c.closed, "the end of the old connection")
}

func TestOriginsOfTheSettings(t *testing.T) {
	t.Setenv("RELAY_ORIGINS", " https://Relay.example/, wss://other.example:8443,bare.example:443 ,")
	if got := originsFromEnv(); fmt.Sprint(got) != "[wss://relay.example wss://other.example:8443 wss://bare.example]" {
		t.Fatal(got)
	}
	env := newTestEnv(t)
	c := env.dial(e2etest.New(), "Mac", "macos", 1)
	// A program on the device of the user could forward its answer to this relay.
	c.bad("wrong_origin", c.signIn(nil))
}

// peers reads whom a device can send to. It names those that it knows without a
// group.
func (c *testClient) peers(known ...*testClient) map[string]bool {
	c.t.Helper()
	online, ids := map[string]bool{}, []string{}
	for _, device := range known {
		ids = append(ids, device.deviceID)
	}
	list, _ := c.ok(c.emitAck("get-peers", map[string]any{"deviceIds": ids}))["peers"].([]any)
	for _, raw := range list {
		peer := raw.(map[string]any)
		cardBytes, _ := getBytes(peer, "card", 1024)
		card, err := e2e.OpenCard(cardBytes)
		if err != nil {
			c.t.Fatal(err)
		}
		online[card.Name] = peer["session"] != nil
	}
	return online
}

func TestPeersAreOnlyThoseThatAcceptContent(t *testing.T) {
	env := newTestEnv(t)
	a, b, c := env.connectDevice("A", "macos"), env.connectDevice("B", "android"), env.connectDevice("C", "ios")
	env.group(a, b)
	if got := fmt.Sprint(a.peers(), b.peers(), c.peers()); got != "map[B:true] map[A:true] map[]" {
		t.Fatal(got)
	}
	// C saves A. Now A may send to C, but not the other way. A hears nothing of
	// it before it asks for C, and neither does it learn about C.
	changed := a.on("peers-changed")
	allow := func(devices ...string) {
		t.Helper()
		c.ok(c.emitAck("allow-senders", map[string]any{"deviceIds": append([]string{}, devices...)}))
	}
	allow(a.deviceID)
	waitNoEvent(t, changed, 50*time.Millisecond, "a hint about a stranger")
	if got := fmt.Sprint(a.peers(), a.peers(c), b.peers(c), c.peers(a)); got != "map[B:true] map[B:true C:true] map[A:true] map[]" {
		t.Fatal(got)
	}
	allow()
	waitChan(t, changed, "the end of a permission")
	allow(a.deviceID)
	waitChan(t, changed, "a new permission")
	// A new name and an end of the connection reach those that see the device.
	c.name, c.counter = "Phone", 2
	c.ok(c.emitAck("announce", c.announcement()))
	waitChan(t, changed, "a new name")
	c.close()
	waitChan(t, changed, "a closed connection")
	if got := fmt.Sprint(a.peers(c)); got != "map[B:true Phone:false]" {
		t.Fatal(got)
	}
	c = env.again(c)
	waitChan(t, changed, "a new connection")
	allow()
	waitChan(t, changed, "the end of a permission")
	if got := fmt.Sprint(a.peers(c)); got != "map[B:true]" {
		t.Fatal(got)
	}
	c.bad("invalid", c.emitAck("allow-senders", map[string]any{"deviceIds": []string{"x"}}))
	a.bad("invalid", a.emitAck("announce", b.announcement()))
}

func TestGroupKeepsOnlyWhatContinuesTheLog(t *testing.T) {
	env := newTestEnv(t)
	a, b, c := env.connectDevice("A", "macos"), env.connectDevice("B", "android"), env.connectDevice("C", "ios")
	g := env.group(a)
	read := g.read
	b.bad("unknown_group", read(b, 0))
	hint := a.on("group-changed")
	code := g.change(a, "add", b, e2etest.Meeting())["pairingCode"]
	if got := waitChan(t, hint, "the hint for the members"); got["groupId"] != g.id() {
		t.Fatalf("another group: %#v", got)
	}
	if got := b.ok(read(b, 0)); len(got["records"].([]any)) != 2 || got["length"] != float64(2) || got["pairingCode"] != code {
		t.Fatalf("wrong log: %#v", got)
	}
	if got := b.ok(read(b, 1)); len(got["records"].([]any)) != 1 || got["records"].([]any)[0] != b64(g.Records[1]) {
		t.Fatalf("wrong part: %#v", got)
	}

	// Repeating a record after a lost answer is fine. Another one is not.
	if got := a.ok(g.appendAs(a, 1, g.Records[1])); got["pairingCode"] != code {
		t.Fatalf("wrong words: %#v", got)
	}
	stale := *g.Group
	g.change(b, "add", c, e2etest.Meeting())
	a.bad("conflict", g.appendAs(a, 2, stale.Next(a.Device, "remove", b.Device, e2e.Hash{})))
	a.bad("conflict", g.appendAs(a, 9, g.Next(a.Device, "remove", b.Device, e2e.Hash{})))
	stranger := env.connectDevice("D", "linux")
	stranger.bad("log_rule", g.appendAs(stranger, 3, g.Next(stranger.Device, "add", stranger.Device, e2etest.Meeting())))
	stranger.bad("log_rule", g.appendAs(stranger, 3, []byte("nonsense")))

	// A removed device hears about it and sees the log up to its removal.
	removed := b.on("group-changed")
	g.change(a, "remove", b, e2e.Hash{})
	waitChan(t, removed, "the hint for the removed member")
	g.change(a, "remove", c, e2e.Hash{})
	if got := b.ok(read(b, 3)); got["length"] != float64(4) || got["pairingCode"] != nil {
		t.Fatalf("wrong log for a removed device: %#v", got)
	}
	// It learns neither the words nor anything else by repeating an old record,
	// and the words that it knows lead nowhere.
	if got := b.ok(g.appendAs(b, 1, g.Records[1])); got["pairingCode"] != nil {
		t.Fatalf("a removed device got the words: %#v", got)
	}
	if got := a.ok(read(a, 0))["pairingCode"]; got == code || got == nil {
		t.Fatalf("the words are still the same: %v", got)
	}
	_, got := meetAsk(b, "join", code, "")
	b.bad("unknown_code", got)
	// It cannot come back by itself.
	b.bad("log_rule", g.appendAs(b, 5, g.Next(b.Device, "add", b.Device, e2etest.Meeting())))
}

// After the relay has lost its database, a member brings the group back.
func TestMembersBringBackALostGroup(t *testing.T) {
	env := newTestEnv(t)
	a, b := env.connectDevice("A", "macos"), env.connectDevice("B", "android")
	g := env.group(a, b)
	other := newTestEnv(t)
	b = other.again(b)
	b.bad("unknown_group", b.emitAck("group-read", map[string]any{"groupId": g.id(), "from": 0}))
	b.bad("conflict", g.appendAs(b, 1, g.Records[1:]...))
	another := &testGroup{Group: e2etest.NewGroup(b.Device), t: t}
	b.bad("log_rule", g.appendAs(b, 0, another.Records...))
	b.ok(g.appendAs(b, 0, g.Records...))
	a = other.again(a)
	a.ok(g.read(a, 0))
	if got := fmt.Sprint(a.peers(), b.peers()); got != "map[B:true] map[A:true]" {
		t.Fatal(got)
	}
}

func TestAMemberCannotFillTheLog(t *testing.T) {
	env := newTestEnv(t)
	a, b := env.connectDevice("A", "macos"), env.connectDevice("B", "android")
	g := env.group(a, b)
	// One upload with more additions than allowed. Those that fit are stored.
	ahead := &e2etest.Group{ID: g.ID, Head: g.Head, Records: slices.Clone(g.Records)}
	for range config.AddLimit.Max + 5 {
		ahead.Add(ahead.Next(a.Device, "add", b.Device, e2etest.Meeting()))
	}
	got := g.appendAs(a, len(g.Records), ahead.Records[len(g.Records):]...)
	a.bad("rate_limited", got)
	if ms, _ := got["retryAfterMs"].(float64); ms < 1 {
		t.Fatalf("no hint when to try again: %#v", got)
	}
	stored := 2 + config.AddLimit.Max - 1
	if got := b.ok(g.read(b, 0)); got["length"] != float64(stored) {
		t.Fatalf("%v records instead of %d", got["length"], stored)
	}
	// A removal always works.
	for _, record := range ahead.Records[len(g.Records):stored] {
		g.Add(record)
	}
	g.change(b, "remove", a, e2e.Hash{})
}

// Somebody adds a stranger to a group of their own. That connects nobody.
func TestNobodyIsInAGroupWithoutAskingForIt(t *testing.T) {
	env := newTestEnv(t)
	a, b, evil := env.connectDevice("A", "macos"), env.connectDevice("B", "android"), env.connectDevice("Evil", "linux")
	real := env.group(a, b)
	a.peers() // the hints about the real group have arrived before this answer
	hints := []<-chan map[string]any{a.on("group-changed"), a.on("peers-changed"), a.on("meet-requests-changed")}
	g := env.group(evil)
	for _, victim := range []*testClient{a, b} {
		record := g.Next(evil.Device, "add", victim.Device, e2etest.Meeting())
		evil.ok(g.appendAs(evil, len(g.Records), record))
		g.Add(record)
	}
	if got := fmt.Sprint(evil.peers(a, b), a.peers(evil), b.peers()); got != "map[] map[B:true] map[A:true]" {
		t.Fatal(got)
	}
	evil.bad("not_authorized", evil.emitAck("message", map[string]any{"to": a.deviceID, "session": b64(a.session[:]), "chunk": []byte("x")}))
	evil.bad("not_authorized", evil.emitAck("transfer-v2-offer", v2OfferFor(a, []byte("x"))))
	guest := env.connectDevice("Guest", "ios")
	_, got := meetAsk(guest, "join", evil.ok(g.read(evil, 0))["pairingCode"], "")
	guest.ok(got)
	if len(a.meetRequests()) != 0 {
		t.Fatal("a stranger sees requests")
	}
	for _, hint := range hints {
		waitNoEvent(t, hint, 30*time.Millisecond, "a hint about a foreign group")
	}
	// The real group goes on.
	a.ok(a.emitAck("message", map[string]any{"to": b.deviceID, "session": b64(b.session[:]), "chunk": []byte("x")}))
	// A device takes part in one group: the one that it asked for last.
	a.ok(g.read(a, 0))
	if got := fmt.Sprint(evil.peers(), b.peers()); got != "map[A:true] map[]" {
		t.Fatal(got)
	}
	a.ok(real.read(a, 0))
}

func TestOnlyMembersMakeGroupsAndNotManyOfThem(t *testing.T) {
	env := newTestEnv(t)
	a, b := env.connectDevice("A", "macos"), env.connectDevice("B", "android")
	foreign := &testGroup{Group: e2etest.NewGroup(b.Device), t: t}
	a.bad("log_rule", foreign.appendAs(a, 0, foreign.Records...))
	for range config.SocketLimits["groupCreate"].Max - 1 {
		env.group(a)
	}
	g := &testGroup{Group: e2etest.NewGroup(a.Device), t: t}
	a.bad("rate_limited", g.appendAs(a, 0, g.Records...))
}

// The member that was removed knew the request and could still answer it.
func TestARemovedMemberCannotAnswerRequests(t *testing.T) {
	env := newTestEnv(t)
	a, b, guest := env.connectDevice("A", "macos"), env.connectDevice("B", "android"), env.connectDevice("Guest", "ios")
	g := env.group(a, b)
	id, got := meetAsk(guest, "join", a.ok(g.read(a, 0))["pairingCode"], "")
	guest.ok(got)
	g.change(a, "remove", b, e2e.Hash{})
	if len(b.meetRequests()) != 0 || len(a.meetRequests()) != 1 {
		t.Fatal("the wrong device sees the request")
	}
	b.bad("answered", b.emitAck("meet-answer", with(id, "message", b64([]byte("M2")))))
	b.ok(b.emitAck("meet-end", id))
	a.ok(a.emitAck("meet-answer", with(id, "message", b64([]byte("M2")))))
}

func TestWaitingRequestsDoNotBlockAQRCode(t *testing.T) {
	env := newTestEnv(t)
	a := env.connectDevice("A", "macos")
	code := a.ok(env.group(a).read(a, 0))["pairingCode"]
	for range config.MaxJoinRequestsPerGroup {
		_, got := meetAsk(env.connectDevice("Spam", "linux"), "join", code, "")
		a.ok(got)
	}
	guest := env.connectDevice("Guest", "ios")
	_, got := meetAsk(guest, "join", code, "")
	guest.bad("busy", got)
	_, got = meetAsk(guest, "join", code, a.deviceID)
	guest.ok(got)
}

// Somebody photographed the QR code and asks from many devices. The one that
// shows it still gets a short list.
func TestQRRequestsAreLimited(t *testing.T) {
	env := newTestEnv(t)
	a := env.connectDevice("A", "macos")
	code := a.ok(env.group(a).read(a, 0))["pairingCode"]
	for range config.MaxQRRequestsPerDevice {
		_, got := meetAsk(env.connectDevice("Spam", "linux"), "join", code, a.deviceID)
		a.ok(got)
	}
	guest := env.connectDevice("Guest", "ios")
	_, got := meetAsk(guest, "join", code, a.deviceID)
	guest.bad("busy", got)
	_, got = meetAsk(guest, "join", code, "")
	guest.ok(got)
	if got := len(a.meetRequests()); got != config.MaxQRRequestsPerDevice+1 {
		t.Fatalf("%d requests", got)
	}
}

// Ten requests with the words from before a removal do not keep others out.
func TestOldRequestsTakeNoPlace(t *testing.T) {
	env := newTestEnv(t)
	a, b := env.connectDevice("A", "macos"), env.connectDevice("B", "android")
	g := env.group(a, b)
	old := a.ok(g.read(a, 0))["pairingCode"]
	for range config.MaxJoinRequestsPerGroup {
		_, got := meetAsk(env.connectDevice("Spam", "linux"), "join", old, "")
		a.ok(got)
	}
	words := g.change(a, "remove", b, e2e.Hash{})["pairingCode"]
	guest := env.connectDevice("Guest", "ios")
	id, got := meetAsk(guest, "join", words, "")
	guest.ok(got)
	if list := a.meetRequests(); len(list) != config.MaxJoinRequestsPerGroup+1 || list[0].(map[string]any)["meetingId"] != id["meetingId"] {
		t.Fatalf("wrong requests: %#v", list)
	}
}

// The relay lost its database, and two devices bring the same log back at the
// same time. The second one adds nothing, and the first one still hears of it.
func TestTheSecondUploaderIsSeen(t *testing.T) {
	env := newTestEnv(t)
	a, b := env.connectDevice("A", "macos"), env.connectDevice("B", "android")
	g := env.group(a, b)
	other := newTestEnv(t)
	a, b = other.again(a), other.again(b)
	a.ok(g.appendAs(a, 0, g.Records...))
	hint := a.on("peers-changed")
	b.ok(g.appendAs(b, 0, g.Records...))
	waitChan(t, hint, "a hint about the other member")
	if got := fmt.Sprint(a.peers(), b.peers()); got != "map[B:true] map[A:true]" {
		t.Fatal(got)
	}
	// It goes to another group, and the first one hears that too.
	other.group(b)
	waitChan(t, hint, "a hint about the end")
	if got := fmt.Sprint(a.peers()); got != "map[]" {
		t.Fatal(got)
	}
}

func TestAConnectionWithoutSignInEnds(t *testing.T) {
	env := newTestEnv(t)
	c := env.dial(e2etest.New(), "Mac", "macos", 1)
	if got := c.signIn(map[string]any{"signature": b64(make([]byte, 64))}); got["success"] != false {
		t.Fatalf("signed in: %#v", got)
	}
	waitChan(t, c.closed, "the end of the connection")

	// More than one attachment would be collected in memory.
	c = env.dial(e2etest.New(), "Mac", "macos", 1)
	waitChan(t, c.challenge, "the challenge")
	c.writeMu.Lock()
	err := c.conn.WriteMessage(websocket.TextMessage, []byte(`4599999999-["x",{"_placeholder":true,"num":0}]`))
	c.writeMu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	waitChan(t, c.closed, "the end of the connection")
}

// A device asks for the same chunk again and again and never reads an answer.
func TestADeviceThatDoesNotReadCostsLittleMemory(t *testing.T) {
	p := newV2Pair(t)
	data := v2Data(400, 0)
	offer := v2OfferFor(p.b, data)
	id := v2ID(offer)
	p.ok(p.a.emitAck("transfer-v2-offer", offer))
	p.ok(p.b.emitAck("transfer-v2-accept", id))
	p.ok(p.a.emitAck("transfer-v2-put", with(id, "chunkIndex", 0, "chunk", v2ChunkOf(data, 0))))
	s := p.env.server
	meter := func() *connMeter {
		s.mu.Lock()
		defer s.mu.Unlock()
		if device := s.online[p.b.deviceID]; device != nil {
			return device.meter
		}
		return nil
	}
	watched := meter()
	if watched == nil {
		t.Fatal("the connection is not measured")
	}
	// A long list of offers counts as well as a chunk.
	for range 10 {
		p.ok(p.a.emitAck("transfer-v2-offer", with(v2OfferFor(p.b, data), "sealed", b64(make([]byte, config.MaxSealedOffer)))))
	}
	s.mu.Lock()
	before := watched.wire
	s.mu.Unlock()
	p.ok(p.b.emitAck("transfer-v2-list", nil))
	s.mu.Lock()
	if counted := watched.wire - before; counted < 10*config.MaxSealedOffer {
		t.Errorf("a list of 10 long offers counts as %d bytes", counted)
	}
	s.mu.Unlock()
	body, _ := json.Marshal([]any{"transfer-v2-pull", with(id, "chunkIndex", 0)})
	p.b.eventMu.Lock() // the reader of this connection stops at the next answer
	defer p.b.eventMu.Unlock()
	most := int64(0)
	for i := range 3000 {
		p.b.writeMu.Lock()
		err := p.b.conn.WriteMessage(websocket.TextMessage, []byte(fmt.Sprintf("42%d%s", 1000+i, body)))
		p.b.writeMu.Unlock()
		if err != nil {
			break
		}
		if i%100 == 0 {
			s.mu.Lock()
			most = max(most, watched.waiting())
			s.mu.Unlock()
		}
	}
	time.Sleep(200 * time.Millisecond)
	s.mu.Lock()
	most = max(most, watched.waiting())
	s.mu.Unlock()
	if most < config.MostUnsent/2 || most > 2*config.MostUnsent+config.ChunkSize {
		t.Fatalf("%d MB wait for the device", most>>20)
	}
}

func meetAsk(c *testClient, purpose string, code any, host string) (map[string]any, map[string]any) {
	c.t.Helper()
	random := e2etest.Meeting()
	id := map[string]any{"meetingId": b64(random[:16])}
	return id, c.emitAck("meet-ask", with(id, "purpose", purpose, "code", code, "hostId", host, "message", b64([]byte("M1"))))
}

func (c *testClient) meetRequests() []any {
	c.t.Helper()
	list, _ := c.ok(c.emitAck("get-meet-requests", nil))["requests"].([]any)
	return list
}

func TestMeetingOfANewMember(t *testing.T) {
	env := newTestEnv(t)
	a, b, guest := env.connectDevice("A", "macos"), env.connectDevice("B", "android"), env.connectDevice("Guest", "ios")
	g := env.group(a)
	code := g.change(a, "add", b, e2etest.Meeting())["pairingCode"]
	_, refused := meetAsk(guest, "join", "wrong-words-for-nobody", "")
	guest.bad("unknown_code", refused)
	hintA, toGuest, ended := a.on("meet-requests-changed"), guest.on("meet-message"), guest.on("meet-ended")
	id, answer := meetAsk(guest, "join", code, "")
	guest.ok(answer)
	waitChan(t, hintA, "a request")
	for _, member := range []*testClient{a, b} {
		if list := member.meetRequests(); len(list) != 1 || list[0].(map[string]any)["message"] != b64([]byte("M1")) || list[0].(map[string]any)["code"] != code {
			t.Fatalf("wrong requests: %#v", list)
		}
	}
	stranger := env.connectDevice("D", "linux")
	stranger.bad("answered", stranger.emitAck("meet-answer", with(id, "message", b64([]byte("M2")))))

	// The first answer decides. The two exchange the rest, and nobody else.
	b.ok(b.emitAck("meet-answer", with(id, "message", b64([]byte("M2")))))
	if got := waitChan(t, toGuest, "M2"); got["message"] != b64([]byte("M2")) {
		t.Fatalf("wrong answer: %#v", got)
	}
	a.bad("answered", a.emitAck("meet-answer", with(id, "message", b64([]byte("M2")))))
	if list := a.meetRequests(); len(list) != 0 {
		t.Fatalf("an answered request still waits: %#v", list)
	}
	toB := b.on("meet-message")
	guest.ok(guest.emitAck("meet-message", with(id, "message", b64([]byte("M3")))))
	if got := waitChan(t, toB, "M3"); got["message"] != b64([]byte("M3")) {
		t.Fatalf("wrong message: %#v", got)
	}
	stranger.bad("unavailable", stranger.emitAck("meet-message", with(id, "message", b64([]byte("M4")))))
	b.close()
	if got := waitChan(t, ended, "the end"); got["reason"] != "offline" || got["meetingId"] != id["meetingId"] {
		t.Fatalf("wrong end: %#v", got)
	}

	// A member declines, and a QR code leads to one member only.
	id, answer = meetAsk(guest, "join", code, "")
	guest.ok(answer)
	stranger.ok(stranger.emitAck("meet-end", id))
	a.ok(a.emitAck("meet-end", id))
	if got := waitChan(t, ended, "the refusal"); got["reason"] != "declined" {
		t.Fatalf("wrong end: %#v", got)
	}
	_, refused = meetAsk(guest, "join", code, b.deviceID)
	guest.bad("unavailable", refused)
	b = env.again(b)
	_, answer = meetAsk(guest, "join", code, b.deviceID)
	guest.ok(answer)
	if len(a.meetRequests()) != 0 || len(b.meetRequests()) != 1 {
		t.Fatal("the request of a QR code went to the wrong device")
	}
	guest.close()
	for deadline := time.Now().Add(5 * time.Second); len(b.meetRequests()) != 0; time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the request outlives its guest")
		}
	}
}

func TestOneTimeCodeLeadsToOneMeeting(t *testing.T) {
	env := newTestEnv(t)
	a, b, c := env.connectDevice("A", "macos"), env.connectDevice("B", "android"), env.connectDevice("C", "ios")
	create := func() any { return a.ok(a.emitAck("create-one-time-code", nil))["code"] }
	first := create()
	code := create()
	_, got := meetAsk(b, "transfer", first, "")
	b.bad("unknown_code", got)
	_, got = meetAsk(a, "transfer", code, "")
	a.bad("unknown_code", got)

	// Closing A locally does not order the relay's disconnect handler before
	// B's request. Listen on A's server socket after the relay's own handler.
	env.server.mu.Lock()
	sock := env.server.sockets[a.socketID]
	env.server.mu.Unlock()
	if sock == nil {
		t.Fatal("sender is not connected")
	}
	disconnected := make(chan struct{})
	if err := sock.Once("disconnect", func(...any) { close(disconnected) }); err != nil {
		t.Fatal(err)
	}
	a.close()
	waitChan(t, disconnected, "the relay to disconnect the sender")
	_, got = meetAsk(b, "transfer", code, "")
	b.bad("sender_offline", got)
	a = env.again(a)
	_, got = meetAsk(b, "transfer", code, "")
	b.ok(got)
	if list := a.meetRequests(); len(list) != 1 || list[0].(map[string]any)["purpose"] != "transfer" {
		t.Fatalf("wrong requests: %#v", list)
	}
	// Both can send to each other now, and the code is used up.
	if got := fmt.Sprint(a.peers(), b.peers(), c.peers()); got != "map[B:true] map[A:true] map[]" {
		t.Fatal(got)
	}
	_, got = meetAsk(c, "transfer", code, "")
	c.bad("unknown_code", got)
}

func TestGuessingOneTimeCodesIsLimited(t *testing.T) {
	env := newTestEnv(t)
	c := env.connectDevice("C", "ios")
	for range config.SocketLimits["claimCode"].Max {
		_, got := meetAsk(c, "transfer", "100000", "")
		c.bad("unknown_code", got)
	}
	_, got := meetAsk(c, "transfer", "100000", "")
	c.bad("rate_limited", got)
}

func TestMessagesGoOnlyWhereTheyAreAllowed(t *testing.T) {
	env := newTestEnv(t)
	a, b, c := env.connectDevice("A", "macos"), env.connectDevice("B", "android"), env.connectDevice("C", "ios")
	g := env.group(a, b)
	sealed := make([]byte, 450_000)
	rand.Read(sealed)
	send := func(from, to *testClient, isAnswer bool) map[string]any {
		return from.emitAck("message", map[string]any{"to": to.deviceID, "session": b64(to.session[:]), "answer": isAnswer, "chunk": sealed})
	}
	arrived := b.on("message")
	a.ok(send(a, b, false))
	if got := waitChan(t, arrived, "a message"); !bytes.Equal(got["chunk"].([]byte), sealed) || got["session"] != a.announcement()["session"] || got["card"] != a.announcement()["card"] {
		t.Fatal("the message has changed")
	}
	a.bad("not_authorized", send(a, c, false))
	a.bad("not_authorized", send(a, c, true))
	a.bad("not_authorized", send(a, a, false))
	// C saves A: A may send to C, and C may only answer. Before that it does not
	// even learn whether A is connected.
	c.ok(c.emitAck("allow-senders", map[string]any{"deviceIds": []string{a.deviceID}}))
	c.bad("not_authorized", send(c, a, true))
	a.ok(send(a, c, false))
	c.bad("not_authorized", send(c, a, false))
	c.ok(send(c, a, true))
	// After a restart of the relay, members can still answer.
	env.server.mu.Lock()
	clear(env.server.answers)
	env.server.mu.Unlock()
	b.ok(send(b, a, true))
	c.bad("not_authorized", send(c, a, true))

	old := b
	b = env.again(b)
	a.bad("stale_session", send(a, old, false))
	a.ok(send(a, b, false))
	b.close()
	for deadline := time.Now().Add(5 * time.Second); send(a, b, false)["code"] != "offline"; time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("a closed connection is not offline")
		}
	}
	g.change(a, "remove", b, e2e.Hash{})
	a.bad("not_authorized", send(a, b, false))
}

// The reply to a command must arrive even when events are sent to the same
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
					s.emitTo(p.a.socketID, "peers-changed", map[string]any{})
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
	env.connectDevice("Immediate", "macos")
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
