package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestToolsAgainstMockAPI(t *testing.T) {
	var lastBody map[string]any
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer secret-key" {
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":"Invalid API key"}`))
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/mcp/devices":
			_, _ = w.Write([]byte(`{"success":true,"pairingCode":"a-b-c-d","devices":[{"deviceId":"d1","deviceName":"Laptop","platform":"macos","isConnected":true},{"deviceId":"d2","deviceName":"Phone","platform":"ios","isConnected":false}]}`))
		case "/api/mcp/clipboard":
			_ = json.NewDecoder(r.Body).Decode(&lastBody)
			if lastBody["targetDeviceId"] != nil {
				if lastBody["targetDeviceId"] == "missing" {
					w.WriteHeader(http.StatusNotFound)
					_, _ = w.Write([]byte(`{"error":"Target device not found in group"}`))
					return
				}
				_, _ = w.Write([]byte(`{"success":true,"id":"clip-id","sentTo":"device","queuedCount":1,"deliveredCount":1}`))
				return
			}
			_, _ = w.Write([]byte(`{"success":true,"id":"clip-id","sentTo":"group","queuedCount":2,"deliveredCount":1}`))
		case "/api/mcp/one-time/clipboard":
			_ = json.NewDecoder(r.Body).Decode(&lastBody)
			_, _ = w.Write([]byte(`{"success":true,"code":"123456","expiresAt":"2026-12-17T12:00:00.000Z","validitySeconds":60}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer mock.Close()

	serverURL = mock.URL
	apiKey = "secret-key"

	res := toolListDevices()
	if res["isError"] == true {
		t.Fatalf("list_devices error: %#v", res)
	}
	text := res["content"].([]map[string]any)[0]["text"].(string)
	expected := "- Laptop (macos) [online] — ID: d1\n- Phone (ios) [offline] — ID: d2"
	if text != expected {
		t.Fatalf("unexpected list_devices text:\n%s", text)
	}

	for _, target := range []any{nil, "", "  ", false, 42} {
		res = toolSendClipboard(map[string]any{"text": "private", "target_device_id": target})
		if res["isError"] != true || lastBody != nil {
			t.Fatalf("invalid target %v reached API or succeeded", target)
		}
	}

	res = toolSendClipboard(map[string]any{"text": "hello"})
	text = res["content"].([]map[string]any)[0]["text"].(string)
	if text != "Clipboard submitted to all devices in group. (ID: clip-id). Confirmed by 1 of 2 device(s)." {
		t.Fatalf("unexpected broadcast text: %q", text)
	}
	if lastBody["text"] != "hello" || lastBody["targetDeviceId"] != nil {
		t.Fatalf("unexpected broadcast body: %#v", lastBody)
	}

	res = toolSendClipboard(map[string]any{"text": "hello", "target_device_id": "d1"})
	text = res["content"].([]map[string]any)[0]["text"].(string)
	if text != "Clipboard submitted to specific device (d1). (ID: clip-id). Confirmed by 1 of 1 device(s)." {
		t.Fatalf("unexpected targeted text: %q", text)
	}
	if lastBody["targetDeviceId"] != "d1" {
		t.Fatalf("unexpected target body: %#v", lastBody)
	}

	res = toolSendClipboard(map[string]any{"text": "hello", "target_device_id": "missing"})
	if res["isError"] != true {
		t.Fatalf("expected error result: %#v", res)
	}
	text = res["content"].([]map[string]any)[0]["text"].(string)
	if text != "Error: Target device not found in group" {
		t.Fatalf("unexpected error text: %q", text)
	}

	res = toolCreateOneTimeClipboard(map[string]any{"text": "secret"})
	text = res["content"].([]map[string]any)[0]["text"].(string)
	if text != "One-time code: 123456\nExpires at: 2026-12-17T12:00:00.000Z\nValid for: 60 seconds" {
		t.Fatalf("unexpected one-time text: %q", text)
	}
}

func TestJSONRPCHandlers(t *testing.T) {
	resp, ok := handleRequest(rpcRequest{JSONRPC: "2.0", ID: json.RawMessage(`1`), Method: "initialize", Params: json.RawMessage(`{"protocolVersion":"2025-11-25"}`)})
	if !ok {
		t.Fatal("expected initialize response")
	}
	result := resp["result"].(map[string]any)
	if result["protocolVersion"] != "2025-11-25" {
		t.Fatalf("unexpected protocol version: %#v", result)
	}
	serverInfo := result["serverInfo"].(map[string]any)
	if serverInfo["name"] != "sendcopy" {
		t.Fatalf("unexpected server info: %#v", serverInfo)
	}

	if _, shouldSend := handleRequest(rpcRequest{JSONRPC: "2.0", Method: "notifications/initialized"}); shouldSend {
		t.Fatal("notification must not produce response")
	}
	if _, shouldSend := handleRequest(rpcRequest{JSONRPC: "2.0", ID: json.RawMessage(`null`), Method: "ping"}); !shouldSend {
		t.Fatal("explicit null id must receive a response")
	}

	resp, ok = handleRequest(rpcRequest{JSONRPC: "2.0", ID: json.RawMessage(`2`), Method: "tools/list"})
	if !ok {
		t.Fatal("expected tools/list response")
	}
	list := resp["result"].(map[string]any)["tools"].([]map[string]any)
	if len(list) != 3 {
		t.Fatalf("expected 3 tools, got %d", len(list))
	}
	names := []string{list[0]["name"].(string), list[1]["name"].(string), list[2]["name"].(string)}
	if strings.Join(names, ",") != "list_devices,send_clipboard,create_one_time_clipboard" {
		t.Fatalf("unexpected tool names: %v", names)
	}

	resp, ok = handleRequest(rpcRequest{JSONRPC: "2.0", ID: json.RawMessage(`3`), Method: "unknown/method"})
	if !ok {
		t.Fatal("expected error response")
	}
	errObj := resp["error"].(map[string]any)
	if errObj["code"] != -32601 {
		t.Fatalf("unexpected error: %#v", errObj)
	}
}
