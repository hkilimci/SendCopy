package server

import (
	"strconv"
	"strings"
	"testing"
	"time"

	"sendcopy-backend/internal/config"
)

func (p *v2Pair) pair(c *testClient, code any) map[string]any {
	return c.emitAck("pair-device", map[string]any{"pairingCode": code,
		"deviceInfo": map[string]any{"deviceId": c.deviceID, "deviceName": c.name, "platform": c.platform}})
}

func (p *v2Pair) list(c *testClient, event, key string) []any {
	p.t.Helper()
	items, ok := p.ok(c.emitAck(event, nil))[key].([]any)
	if !ok {
		p.t.Fatalf("%s returned no %s", event, key)
	}
	return items
}

func TestJoinNeedsTheApprovalOfAnyMember(t *testing.T) {
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("j-a", "Mac", "macos"), b: env.connectDevice("j-b", "Phone", "android")}
	c := env.connectDevice("j-c", "Tablet", "android")
	defer p.a.close()
	defer p.b.close()
	defer c.close()
	created := p.ok(p.a.emitAck("generate-pairing-code", map[string]any{"approval": true}))
	code := created["pairingCode"]
	if created["validitySeconds"] != nil {
		t.Fatalf("group was opened: %#v", created)
	}
	p.join(p.a, code)

	changed := p.a.on("join-requests-changed")
	p.bad("approval_required", p.pair(p.b, code))
	waitChan(t, changed, "join-requests-changed")
	requests := p.list(p.a, "get-join-requests", "requests")
	if len(requests) != 1 {
		t.Fatalf("expected one request: %#v", requests)
	}
	request := requests[0].(map[string]any)
	if request["deviceId"] != "j-b" || request["deviceName"] != "Phone" || request["platform"] != "android" || request["fingerprint"] == "" {
		t.Fatalf("unexpected request: %#v", request)
	}

	// Outsiders neither see nor answer requests, not even their own.
	if got := p.b.emitAck("get-join-requests", nil); got["success"] != false {
		t.Fatalf("outsider read requests: %#v", got)
	}
	answer := func(from *testClient, device string, accept bool) map[string]any {
		return from.emitAck("answer-join-request", map[string]any{"deviceId": device, "accept": accept})
	}
	if got := answer(p.b, "j-b", true); got["success"] != false {
		t.Fatalf("outsider approved itself: %#v", got)
	}

	answered := p.b.on("join-answered")
	p.ok(answer(p.a, "j-b", false))
	if got := waitChan(t, answered, "refusal"); got["accepted"] != false {
		t.Fatalf("unexpected answer: %#v", got)
	}
	p.bad("unavailable", answer(p.a, "j-b", true))
	state := func(c *testClient) any {
		return p.ok(c.emitAck("get-join-state", map[string]any{"pairingCode": code}))["state"]
	}
	if state(p.b) != "none" {
		t.Fatal("refused request is still open")
	}

	answered = p.b.on("join-answered")
	p.bad("approval_required", p.pair(p.b, code))
	if state(p.b) != "pending" {
		t.Fatal("request is not pending")
	}
	p.ok(answer(p.a, "j-b", true))
	if got := waitChan(t, answered, "approval"); got["accepted"] != true || got["pairingCode"] != code {
		t.Fatalf("unexpected answer: %#v", got)
	}
	if state(p.b) != "approved" {
		t.Fatal("approval was lost")
	}
	p.join(p.b, code)
	if left := p.list(p.a, "get-join-requests", "requests"); len(left) != 0 {
		t.Fatalf("request outlived the join: %#v", left)
	}

	// The approval counts once: a device that leaves has to ask again. Every
	// member can answer, not only the one that made the group.
	p.ok(p.b.emitAck("leave-group", nil))
	p.bad("approval_required", p.pair(p.b, code))
	p.ok(answer(p.a, "j-b", true))
	p.join(p.b, code)
	p.bad("approval_required", p.pair(c, code))
	p.ok(answer(p.b, "j-c", true))
	p.join(c, code)

	// A device that changes its mind disappears from the list.
	p.ok(c.emitAck("leave-group", nil))
	p.bad("approval_required", p.pair(c, code))
	p.ok(c.emitAck("cancel-join-request", nil))
	if left := p.list(p.a, "get-join-requests", "requests"); len(left) != 0 {
		t.Fatalf("cancelled request is still there: %#v", left)
	}
}

func TestGroupSendsIgnoreKnownDevicePolicy(t *testing.T) {
	p := newV2Pair(t)
	p.ok(p.b.emitAck("add-known-device", map[string]any{
		"knownDeviceInfo": map[string]any{"deviceId": "v2-a", "deviceName": "Sender", "platform": "macos"},
		"settings":        map[string]any{"transferType": "clipboard", "action": "oneTimeCode"}}))
	p.ok(p.a.emitAck("transfer-v2-offer", v2OfferFor("v2-b", []byte("group"))))
	offers := p.list(p.b, "transfer-v2-list", "offers")
	if len(offers) != 1 || offers[0].(map[string]any)["needsApproval"] != false {
		t.Fatalf("group transfer needs approval: %#v", offers)
	}
	p.env.server.mu.Lock()
	p.env.server.sweepV2()
	p.env.server.mu.Unlock()
	if offers := p.list(p.b, "transfer-v2-list", "offers"); len(offers) != 1 {
		t.Fatalf("the sweep ended a group transfer: %#v", offers)
	}
	for _, target := range []any{nil, "v2-b"} {
		update := p.b.on("clipboard-update")
		payload := map[string]any{"id": newUUID(), "text": "group text", "timestamp": isoNow()}
		if target != nil {
			payload["targetDeviceId"] = target
		}
		p.ok(p.a.emitAck("sync-clipboard", payload))
		if got := waitChan(t, update, "clipboard-update"); got["text"] != "group text" {
			t.Fatalf("unexpected text: %#v", got)
		}
	}
}

func TestDevicesOfAOneTimeCodeCanSaveEachOther(t *testing.T) {
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("c-a", "Mac", "macos"), b: env.connectDevice("c-b", "Phone", "android")}
	stranger := env.connectDevice("c-x", "Stranger", "android")
	defer p.a.close()
	defer p.b.close()
	defer stranger.close()
	data := []byte("known")
	save := func(from, to *testClient, action string) {
		t.Helper()
		p.ok(from.emitAck("add-known-device", map[string]any{
			"knownDeviceInfo": map[string]any{"deviceId": to.deviceID, "deviceName": to.name, "platform": to.platform},
			"settings":        map[string]any{"transferType": "both", "action": action, "tag": "family"}}))
	}

	// Without a code, saving a device does not let it be reached.
	save(stranger, p.b, "allow")
	p.bad("not_authorized", stranger.emitAck("transfer-v2-offer", with(v2OfferFor("c-b", data), "route", "known")))
	if known := p.list(p.b, "get-known-devices", "knownDevices"); len(known) != 0 {
		t.Fatalf("a stranger saved itself: %#v", known)
	}

	created := p.ok(p.a.emitAck("create-one-time-file", map[string]any{"fileName": "data.bin", "fileSize": len(data)}))
	p.ok(p.b.emitAck("claim-one-time-transfer", map[string]any{"code": created["code"]}))
	for _, c := range []*testClient{p.a, p.b} {
		contacts := p.list(c, "get-contacts", "contacts")
		if len(contacts) != 1 || contacts[0].(map[string]any)["fingerprint"] == "" {
			t.Fatalf("unexpected contacts: %#v", contacts)
		}
	}

	// One side saves the other, and that side can answer from then on.
	save(p.a, p.b, "allow")
	known := p.list(p.a, "get-known-devices", "knownDevices")[0].(map[string]any)
	if known["remoteAction"] != "ask" || known["isConnected"] != true || known["tag"] != "family" {
		t.Fatalf("unexpected known device: %#v", known)
	}
	if left := p.list(p.a, "get-contacts", "contacts"); len(left) != 0 {
		t.Fatalf("saved device is still a contact: %#v", left)
	}
	p.ok(p.a.emitAck("transfer-v2-offer", with(v2OfferFor("c-b", data), "route", "known")))

	// The policy of the other side is its own.
	p.ok(p.b.emitAck("update-known-device-settings", map[string]any{"knownDeviceId": "c-a", "settings": map[string]any{"action": "oneTimeCode"}}))
	save(p.a, p.b, "ask")
	p.bad("not_authorized", p.a.emitAck("transfer-v2-offer", with(v2OfferFor("c-b", data), "route", "known")))

	// Deleting ends the contact, so the other side cannot come back by itself.
	p.ok(p.b.emitAck("delete-known-device", map[string]any{"knownDeviceId": "c-a"}))
	save(p.a, p.b, "ask")
	if known := p.list(p.b, "get-known-devices", "knownDevices"); len(known) != 0 {
		t.Fatalf("deleted device returned: %#v", known)
	}
}

func TestAcceptedDevicesKeepTheirPlace(t *testing.T) {
	env := newTestEnv(t)
	p := &v2Pair{t: t, env: env, a: env.connectDevice("full-0", "Mac", "macos")}
	defer p.a.close()
	code := p.ok(p.a.emitAck("generate-pairing-code", map[string]any{"approval": true}))["pairingCode"]
	p.join(p.a, code)
	accept := func(device string) map[string]any {
		return p.a.emitAck("answer-join-request", map[string]any{"deviceId": device, "accept": true})
	}
	limit := config.DeviceLimitsByType[config.DefaultSubscriptionType].GroupDevices
	var last *testClient
	for i := 1; i <= limit; i++ {
		c := env.connectDevice("full-"+strconv.Itoa(i), "Phone", "android")
		defer c.close()
		p.bad("approval_required", p.pair(c, code))
		switch {
		case i < limit-1:
			p.ok(accept(c.deviceID))
			p.join(c, code)
		case i == limit-1:
			p.ok(accept(c.deviceID))
			last = c
		default:
			if got := accept(c.deviceID); got["success"] != false {
				t.Fatalf("one place went to two devices: %#v", got)
			}
			// The request is still there when the place gets free again.
			p.ok(last.emitAck("cancel-join-request", nil))
			p.ok(accept(c.deviceID))
			p.join(c, code)
		}
	}
}

func TestRenamedDevice(t *testing.T) {
	p := newV2Pair(t)
	updated := p.b.on("devices-updated")
	p.ok(p.a.emitAck("update-device-info", map[string]any{"deviceInfo": map[string]any{"deviceName": "Kitchen", "platform": "macos"}}))
	deadline := time.After(3 * time.Second)
	for found := false; !found; {
		select {
		case event := <-updated:
			devices, _ := event["devices"].([]any)
			for _, d := range devices {
				found = found || d.(map[string]any)["deviceName"] == "Kitchen"
			}
		case <-deadline:
			t.Fatal("the group did not hear the new name")
		}
	}
	p.ok(p.a.emitAck("transfer-v2-offer", v2OfferFor("v2-b", []byte("x"))))
	if offer := p.list(p.b, "transfer-v2-list", "offers")[0].(map[string]any); offer["senderDeviceName"] != "Kitchen" {
		t.Fatalf("offer has the old name: %#v", offer)
	}

	// A device without a group can have a new name too.
	p.ok(p.a.emitAck("leave-group", nil))
	p.ok(p.a.emitAck("update-device-info", map[string]any{"deviceInfo": map[string]any{"deviceName": "Garage", "platform": "macos"}}))
	if got := p.a.emitAck("update-device-info", map[string]any{"deviceInfo": map[string]any{"deviceName": "  ", "platform": "macos"}}); got["success"] != false {
		t.Fatalf("empty name was accepted: %#v", got)
	}
}

func TestTextsOfDevicesHaveALimit(t *testing.T) {
	p := newV2Pair(t)
	huge := strings.Repeat("x", 100000)
	device := func(pairs ...any) map[string]any {
		return with(map[string]any{"deviceId": "friend", "deviceName": "Friend", "platform": "ios", "fingerprint": "friend:00"}, pairs...)
	}
	add := func(info map[string]any, tag any) map[string]any {
		return p.a.emitAck("add-known-device", map[string]any{"knownDeviceInfo": info, "settings": map[string]any{"tag": tag}})
	}
	for _, info := range []map[string]any{
		device("deviceId", huge), device("deviceName", huge), device("deviceName", " "), device("platform", huge), device("fingerprint", huge),
	} {
		p.bad("rejected", add(info, nil))
	}
	p.bad("rejected", add(device(), huge))
	// The longest tag of the clients: 40 emoji of 25 bytes.
	family := strings.Repeat("👨‍👩‍👧‍👦", 40)
	p.ok(add(device(), family))
	update := func(settings map[string]any) map[string]any {
		return p.a.emitAck("update-known-device-settings", map[string]any{"knownDeviceId": "friend", "settings": settings})
	}
	p.bad("rejected", update(map[string]any{"tag": huge}))
	p.bad("rejected", update(map[string]any{"deviceName": huge}))
	if saved, err := p.env.db.GetKnownDevice("v2-a", "friend"); err != nil || saved == nil || saved.KnownDeviceName != "Friend" || saved.Tag == nil || *saved.Tag != family {
		t.Fatalf("wrong entry: %+v %v", saved, err)
	}

	p.bad("rejected", p.b.emitAck("pair-device", map[string]any{"pairingCode": p.code, "deviceInfo": map[string]any{"deviceId": "v2-b", "deviceName": huge, "platform": "windows"}}))

	p.bad("rejected", p.a.emitAck("generate-api-key", map[string]any{"name": huge}))

	// A name from the sign-in reaches the contacts of other devices.
	stranger := p.env.connectDevice("stranger", huge, "linux")
	code := p.ok(p.a.emitAck("create-one-time-file", map[string]any{"fileName": "a.txt", "fileSize": 1}))["code"]
	p.ok(stranger.emitAck("claim-one-time-transfer", map[string]any{"code": code}))
	contacts, err := p.env.db.UnsavedContacts("v2-a")
	if err != nil || len(contacts) != 1 || contacts[0].DeviceID != "stranger" || contacts[0].DeviceName != "" {
		t.Fatalf("wrong contacts: %d %v", len(contacts), err)
	}
}
