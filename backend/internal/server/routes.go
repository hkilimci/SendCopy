package server

import (
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
	"time"

	"sendcopy-backend/internal/store"
)

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func (s *Server) corsMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/socket.io") {
			next.ServeHTTP(w, r)
			return
		}
		w.Header().Set("Access-Control-Allow-Origin", "*")
		if r.Method == http.MethodOptions {
			w.Header().Set("Access-Control-Allow-Methods", "GET,HEAD,PUT,PATCH,POST,DELETE")
			if reqHeaders := r.Header.Get("Access-Control-Request-Headers"); reqHeaders != "" {
				w.Header().Set("Access-Control-Allow-Headers", reqHeaders)
			}
			w.WriteHeader(http.StatusNoContent)
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Server) buildHandler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /health", s.withHTTPRateLimit("health", "Too many health check requests.", s.handleHealth))
	mux.HandleFunc("GET /group/{code}", s.withHTTPRateLimit("groupInfo", "Too many group info requests. Please wait.", s.handleGroupInfo))
	mux.HandleFunc("GET /api/mcp/devices", s.withHTTPRateLimit("mcpApi", "Too many MCP API requests. Please wait.", s.handleMCPDevices))
	mux.HandleFunc("POST /api/mcp/clipboard", s.withHTTPRateLimit("mcpApi", "Too many MCP API requests. Please wait.", s.handleMCPClipboard))
	mux.HandleFunc("POST /api/mcp/one-time/clipboard", s.withHTTPRateLimit("mcpApi", "Too many MCP API requests. Please wait.", s.handleMCPOneTimeClipboard))
	mux.HandleFunc("GET /api/admin/stats", s.requireAdmin(s.handleAdminStats))
	mux.HandleFunc("GET /api/admin/transfers", s.requireAdmin(s.handleAdminTransfers))

	ioHandler := gateWebSocketReads(s.io.ServeHandler(nil))
	mux.Handle("/socket.io/", ioHandler)
	mux.Handle("/socket.io", ioHandler)
	return s.corsMiddleware(mux)
}

func (s *Server) withHTTPRateLimit(limiterName, message string, next http.HandlerFunc) http.HandlerFunc {
	limiter := s.httpLimiters[limiterName]
	return func(w http.ResponseWriter, r *http.Request) {
		ip := clientIPFromRequest(r)
		res := limiter.Check(ip)
		if !res.Allowed {
			retry := (res.RetryAfterMs + 999) / 1000
			if retry < 1 {
				retry = 1
			}
			w.Header().Set("Retry-After", strconv.FormatInt(retry, 10))
			writeJSON(w, http.StatusTooManyRequests, map[string]any{"error": message})
			return
		}
		next(w, r)
	}
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	if err := s.store.Check(); err != nil {
		log.Printf("[%s] health failed: %v", isoNow(), err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "Internal server error"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"status":    "ok",
		"timestamp": isoNow(),
	})
}

func (s *Server) handleGroupInfo(w http.ResponseWriter, r *http.Request) {
	code := r.PathValue("code")
	group, err := s.store.GetGroup(code)
	if err != nil {
		log.Printf("[%s] group lookup failed: %v", isoNow(), err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "Internal server error"})
		return
	}
	if group == nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "Group not found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"valid": true})
}

func (s *Server) authenticateAPIKey(r *http.Request) (*store.APIKeyContext, int, string) {
	authHeader := r.Header.Get("Authorization")
	if !strings.HasPrefix(authHeader, "Bearer ") {
		return nil, http.StatusUnauthorized, "Missing or invalid API key"
	}
	key := authHeader[len("Bearer "):]
	ctx, err := s.store.ValidateApiKey(key)
	if err != nil {
		log.Printf("[%s] API key validation failed: %v", isoNow(), err)
		return nil, http.StatusUnauthorized, "Invalid API key"
	}
	if ctx == nil {
		return nil, http.StatusUnauthorized, "Invalid API key"
	}
	group, err := s.store.GetGroup(ctx.PairingCode)
	if err != nil {
		log.Printf("[%s] group lookup failed: %v", isoNow(), err)
		return nil, http.StatusForbidden, "Group no longer exists"
	}
	if group == nil {
		return nil, http.StatusForbidden, "Group no longer exists"
	}
	devices, err := s.store.GetDevicesByGroup(ctx.PairingCode)
	if err != nil {
		log.Printf("[%s] device lookup failed: %v", isoNow(), err)
		return nil, http.StatusForbidden, "Device no longer in group"
	}
	isMember := false
	for _, d := range devices {
		if d.DeviceID == ctx.DeviceID {
			isMember = true
			break
		}
	}
	if !isMember {
		return nil, http.StatusForbidden, "Device no longer in group"
	}
	return ctx, 0, ""
}

func readJSONBody(r *http.Request) (map[string]any, error) {
	body, err := io.ReadAll(io.LimitReader(r.Body, 100*1024+1))
	if err != nil {
		return nil, err
	}
	if len(body) > 100*1024 {
		return nil, errors.New("request body too large")
	}
	if len(strings.TrimSpace(string(body))) == 0 {
		return map[string]any{}, nil
	}
	var payload map[string]any
	if err := json.Unmarshal(body, &payload); err != nil {
		return nil, err
	}
	if payload == nil {
		payload = map[string]any{}
	}
	return payload, nil
}

func (s *Server) handleMCPDevices(w http.ResponseWriter, r *http.Request) {
	ctx, status, errMsg := s.authenticateAPIKey(r)
	if ctx == nil {
		writeJSON(w, status, map[string]any{"error": errMsg})
		return
	}
	devices, err := s.store.GetDevicesByGroup(ctx.PairingCode)
	if err != nil {
		log.Printf("[%s] MCP devices failed: %v", isoNow(), err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "Internal server error"})
		return
	}
	list := make([]map[string]any, 0, len(devices))
	for _, d := range devices {
		list = append(list, map[string]any{
			"deviceId":    d.DeviceID,
			"deviceName":  d.DeviceName,
			"platform":    d.Platform,
			"isConnected": d.SocketID != nil,
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"success": true,
		"devices": list,
	})
}

// Protected by Server.mu. Only sockets that received this specific emit
// can confirm it, once each.
type mcpReceipt struct {
	pending map[string]bool
	done    chan struct{}
}

func (s *Server) handleMCPClipboard(w http.ResponseWriter, r *http.Request) {
	ctx, status, errMsg := s.authenticateAPIKey(r)
	if ctx == nil {
		writeJSON(w, status, map[string]any{"error": errMsg})
		return
	}
	body, err := readJSONBody(r)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid JSON"})
		return
	}
	text, textOK := getString(body, "text")
	if !textOK || text == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Text is required"})
		return
	}
	target, valid := body["targetDeviceId"].(string)
	if _, provided := body["targetDeviceId"]; provided && (!valid || strings.TrimSpace(target) == "") {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "targetDeviceId must be a non-empty string"})
		return
	}
	// Serialize membership lookup and dispatch with socket changes. Never hold
	// the server mutex while waiting for receipts or writing an HTTP response.
	s.mu.Lock()
	ctx, status, errMsg = s.authenticateAPIKey(r)
	if ctx == nil {
		s.mu.Unlock()
		writeJSON(w, status, map[string]any{"error": errMsg})
		return
	}
	timestampStr := isoNow()
	devices, err := s.store.GetDevicesByGroup(ctx.PairingCode)
	if err != nil {
		s.mu.Unlock()
		log.Printf("[%s] MCP clipboard failed: %v", isoNow(), err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "Internal server error"})
		return
	}

	var senderDevice *store.GroupDevice
	for i := range devices {
		if devices[i].DeviceID == ctx.DeviceID {
			senderDevice = &devices[i]
			break
		}
	}
	senderName := "MCP"
	senderPlatform := "api"
	if senderDevice != nil {
		if senderDevice.DeviceName != "" {
			senderName = senderDevice.DeviceName
		}
		if senderDevice.Platform != "" {
			senderPlatform = senderDevice.Platform
		}
	}
	id := newUUID()
	broadcastData := map[string]any{
		"id":             id,
		"requestReceipt": true,
		"text":           text,
		"timestamp":      timestampStr,
		"from": map[string]any{
			"deviceId":   ctx.DeviceID,
			"deviceName": senderName,
			"platform":   senderPlatform,
		},
	}

	receipt := &mcpReceipt{pending: make(map[string]bool), done: make(chan struct{})}
	found := false
	var receivers []string
	for _, d := range devices {
		if target != "" && d.DeviceID != target {
			continue
		}
		found = true
		if d.SocketID == nil {
			continue
		}
		sid := *d.SocketID
		sock := s.socketByID(sid)
		if sock == nil || !sock.Connected() || receipt.pending[sid] {
			continue
		}
		if err := sock.Emit("clipboard-update", broadcastData); err == nil {
			receipt.pending[sid] = true
			receivers = append(receivers, d.DeviceID)
		}
	}
	s.logText("paired", store.PhaseCompleted, broadcastData, time.Now(), receivers...)
	queued := len(receipt.pending)
	if queued > 0 {
		s.mcpReceipts[id] = receipt
	}
	s.mu.Unlock()
	if target != "" && !found {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "Target device not found in group"})
		return
	}
	if queued == 0 {
		message := "No online devices in group to receive clipboard"
		if target != "" {
			message = "Target device is offline"
		}
		writeJSON(w, http.StatusConflict, map[string]any{"error": message})
		return
	}
	timer := time.NewTimer(2 * time.Second)
	defer timer.Stop()
	select {
	case <-receipt.done:
	case <-timer.C:
	case <-r.Context().Done():
	}
	s.mu.Lock()
	delete(s.mcpReceipts, id)
	delivered := queued - len(receipt.pending)
	s.mu.Unlock()
	result := map[string]any{"success": true, "id": id, "sentTo": "group", "queuedCount": queued, "deliveredCount": delivered}
	if target != "" {
		result["sentTo"] = "device"
		result["targetDeviceId"] = target
	}
	status = http.StatusOK
	if delivered < queued {
		status = http.StatusAccepted
	}
	writeJSON(w, status, result)
}

func (s *Server) handleMCPOneTimeClipboard(w http.ResponseWriter, r *http.Request) {
	ctx, status, errMsg := s.authenticateAPIKey(r)
	if ctx == nil {
		writeJSON(w, status, map[string]any{"error": errMsg})
		return
	}
	body, err := readJSONBody(r)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Invalid JSON"})
		return
	}
	freshCtx, freshStatus, freshErr := s.authenticateAPIKey(r)
	if freshCtx == nil {
		writeJSON(w, freshStatus, map[string]any{"error": freshErr})
		return
	}
	ctx = freshCtx
	text, textOK := getString(body, "text")
	if !textOK || text == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "Text is required"})
		return
	}
	result, err := s.store.CreateOneTimeClipboardTransfer(ctx.DeviceID, &text)
	if err != nil {
		log.Printf("[%s] MCP one-time clipboard creation failed: %v", isoNow(), err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "Failed to create transfer"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"success":         true,
		"code":            result.Code,
		"expiresAt":       result.ExpiresAt,
		"validitySeconds": result.ValiditySeconds,
	})
}
