// Command mcp-server exposes SendCopy over the MCP stdio transport.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

var (
	apiKey     = os.Getenv("SENDCOPY_API_KEY")
	serverURL  = os.Getenv("SENDCOPY_SERVER_URL")
	httpClient = &http.Client{Timeout: 60 * time.Second}
)

func init() {
	if serverURL == "" {
		serverURL = "http://localhost:3000"
	}
	baseURL, parseErr := url.Parse(serverURL)
	httpClient.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if parseErr != nil || baseURL == nil {
			return fmt.Errorf("redirect blocked: invalid server URL")
		}
		if req.URL.Scheme != baseURL.Scheme || req.URL.Host != baseURL.Host {
			return fmt.Errorf("redirect to untrusted host blocked")
		}
		if len(via) >= 5 {
			return fmt.Errorf("too many redirects")
		}
		return nil
	}
}

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

func writeMessage(out io.Writer, message map[string]any) {
	encoder := json.NewEncoder(out)
	encoder.SetEscapeHTML(false)
	_ = encoder.Encode(message)
}

func rpcResult(id json.RawMessage, result any) map[string]any {
	return map[string]any{
		"jsonrpc": "2.0",
		"id":      json.RawMessage(id),
		"result":  result,
	}
}

func rpcError(id json.RawMessage, code int, message string) map[string]any {
	return map[string]any{
		"jsonrpc": "2.0",
		"id":      json.RawMessage(id),
		"error": map[string]any{
			"code":    code,
			"message": message,
		},
	}
}

func apiRequest(method, path string, body any) (map[string]any, error) {
	var bodyReader io.Reader
	if body != nil {
		encoded, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		bodyReader = bytes.NewReader(encoded)
	}
	req, err := http.NewRequest(method, serverURL+path, bodyReader)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+apiKey)
	req.Header.Set("Content-Type", "application/json")

	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	bodyBytes, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	var data map[string]any
	if err := json.Unmarshal(bodyBytes, &data); err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		if msg, ok := data["error"].(string); ok && msg != "" {
			return nil, fmt.Errorf("%s", msg)
		}
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return data, nil
}

func formatValue(v any) string {
	switch t := v.(type) {
	case nil:
		return "null"
	case string:
		return t
	case bool:
		if t {
			return "true"
		}
		return "false"
	case float64:
		if t == float64(int64(t)) {
			return fmt.Sprintf("%d", int64(t))
		}
		return fmt.Sprintf("%v", t)
	default:
		return fmt.Sprintf("%v", t)
	}
}

func textResult(text string, isError bool) map[string]any {
	result := map[string]any{
		"content": []map[string]any{
			{"type": "text", "text": text},
		},
	}
	if isError {
		result["isError"] = true
	}
	return result
}

func toolListDevices() map[string]any {
	data, err := apiRequest(http.MethodGet, "/api/mcp/devices", nil)
	if err != nil {
		return textResult("Error: "+err.Error(), true)
	}
	lines := []string{}
	devices, _ := data["devices"].([]any)
	if len(devices) == 0 {
		lines = append(lines, "No devices in group.")
	} else {
		for _, raw := range devices {
			device, _ := raw.(map[string]any)
			status := "offline"
			if connected, _ := device["isConnected"].(bool); connected {
				status = "online"
			}
			lines = append(lines, fmt.Sprintf("- %s (%s) [%s] — ID: %s",
				formatValue(device["deviceName"]),
				formatValue(device["platform"]),
				status,
				formatValue(device["deviceId"]),
			))
		}
	}
	return textResult(strings.Join(lines, "\n"), false)
}

func toolSendClipboard(args map[string]any) map[string]any {
	text, _ := args["text"].(string)
	if text == "" {
		return textResult("Error: text is required", true)
	}
	body := map[string]any{"text": text}
	targetDeviceID, valid := args["target_device_id"].(string)
	if _, provided := args["target_device_id"]; provided {
		if !valid || strings.TrimSpace(targetDeviceID) == "" {
			return textResult("Error: target_device_id must be a non-empty string", true)
		}
		body["targetDeviceId"] = targetDeviceID
	}
	data, err := apiRequest(http.MethodPost, "/api/mcp/clipboard", body)
	if err != nil {
		return textResult("Error: "+err.Error(), true)
	}
	target := "all devices in group"
	if sentTo, _ := data["sentTo"].(string); sentTo == "device" {
		target = fmt.Sprintf("specific device (%s)", targetDeviceID)
	}
	deliveryText := " Delivery unconfirmed."
	delivered, hasDelivered := data["deliveredCount"].(float64)
	queued, hasQueued := data["queuedCount"].(float64)
	if hasDelivered && hasQueued {
		deliveryText = fmt.Sprintf(" Confirmed by %s of %s device(s).", formatValue(delivered), formatValue(queued))
	}
	textOut := fmt.Sprintf("Clipboard submitted to %s. (ID: %s).%s", target, formatValue(data["id"]), deliveryText)
	return textResult(textOut, false)
}

func toolCreateOneTimeClipboard(args map[string]any) map[string]any {
	text, _ := args["text"].(string)
	if text == "" {
		return textResult("Error: text is required", true)
	}
	data, err := apiRequest(http.MethodPost, "/api/mcp/one-time/clipboard", map[string]any{"text": text})
	if err != nil {
		return textResult("Error: "+err.Error(), true)
	}
	out := fmt.Sprintf("One-time code: %s\nExpires at: %s\nValid for: %s seconds",
		formatValue(data["code"]),
		formatValue(data["expiresAt"]),
		formatValue(data["validitySeconds"]),
	)
	return textResult(out, false)
}

var tools = []map[string]any{
	{
		"name":        "list_devices",
		"description": "List all devices in the group",
		"inputSchema": map[string]any{
			"type":       "object",
			"properties": map[string]any{},
		},
	},
	{
		"name":        "send_clipboard",
		"description": "Send text to devices in the group. If target_device_id is provided, sends to that specific device only; otherwise broadcasts to all devices.",
		"inputSchema": map[string]any{
			"type": "object",
			"properties": map[string]any{
				"text": map[string]any{
					"type":        "string",
					"minLength":   1,
					"description": "The text content to send",
				},
				"target_device_id": map[string]any{
					"type":        "string",
					"description": "Optional device ID to send to a specific device. Omit to broadcast to all.",
				},
			},
			"required": []string{"text"},
		},
	},
	{
		"name":        "create_one_time_clipboard",
		"description": "Create a one-time 6-digit code that another device can use to receive clipboard content",
		"inputSchema": map[string]any{
			"type": "object",
			"properties": map[string]any{
				"text": map[string]any{
					"type":        "string",
					"minLength":   1,
					"description": "The text content to share via one-time code",
				},
			},
			"required": []string{"text"},
		},
	},
}

func handleRequest(req rpcRequest) (map[string]any, bool) {
	isNotification := len(req.ID) == 0
	switch req.Method {
	case "initialize":
		protocolVersion := "2025-06-18"
		var params map[string]any
		if len(req.Params) > 0 && json.Unmarshal(req.Params, &params) == nil {
			if v, ok := params["protocolVersion"].(string); ok && v != "" {
				protocolVersion = v
			}
		}
		if isNotification {
			return nil, false
		}
		return rpcResult(req.ID, map[string]any{
			"protocolVersion": protocolVersion,
			"capabilities": map[string]any{
				"tools": map[string]any{},
			},
			"serverInfo": map[string]any{
				"name":    "sendcopy",
				"version": "1.0.0",
			},
		}), true

	case "notifications/initialized", "notifications/cancelled":
		return nil, false

	case "ping":
		if isNotification {
			return nil, false
		}
		return rpcResult(req.ID, map[string]any{}), true

	case "tools/list":
		if isNotification {
			return nil, false
		}
		return rpcResult(req.ID, map[string]any{"tools": tools}), true

	case "tools/call":
		if isNotification {
			return nil, false
		}
		var params struct {
			Name      string         `json:"name"`
			Arguments map[string]any `json:"arguments"`
		}
		if len(req.Params) > 0 {
			if err := json.Unmarshal(req.Params, &params); err != nil {
				return rpcError(req.ID, -32602, "Invalid params"), true
			}
		}
		var result map[string]any
		switch params.Name {
		case "list_devices":
			result = toolListDevices()
		case "send_clipboard":
			result = toolSendClipboard(params.Arguments)
		case "create_one_time_clipboard":
			result = toolCreateOneTimeClipboard(params.Arguments)
		default:
			result = textResult("Error: Unknown tool: "+params.Name, true)
		}
		return rpcResult(req.ID, result), true

	default:
		if isNotification {
			return nil, false
		}
		return rpcError(req.ID, -32601, "Method not found"), true
	}
}

func main() {
	if apiKey == "" {
		fmt.Fprintln(os.Stderr, "Error: SENDCOPY_API_KEY environment variable is required")
		os.Exit(1)
	}

	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 64*1024), 10*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var req rpcRequest
		if err := json.Unmarshal([]byte(line), &req); err != nil {
			writeMessage(os.Stdout, rpcError(json.RawMessage("null"), -32700, "Parse error"))
			continue
		}
		response, shouldSend := handleRequest(req)
		if shouldSend {
			writeMessage(os.Stdout, response)
		}
	}
	if err := scanner.Err(); err != nil {
		fmt.Fprintf(os.Stderr, "MCP server error: %v\n", err)
		os.Exit(1)
	}
}
