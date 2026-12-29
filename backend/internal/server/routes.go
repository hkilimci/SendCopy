package server

import (
	"encoding/json"
	"log"
	"net/http"
	"strconv"
	"strings"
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
