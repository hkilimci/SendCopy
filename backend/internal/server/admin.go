package server

import (
	"crypto/sha256"
	"crypto/subtle"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
	"unicode"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/store"
)

// adminToken opens the statistics of the whole relay to its operator. Without
// one there are no statistics: the relay logs no transfer and has no admin API.
type adminToken struct {
	set    bool
	digest [sha256.Size]byte
}

func newAdminToken(token string) adminToken {
	return adminToken{set: token != "", digest: sha256.Sum256([]byte(token))}
}

func adminTokenFromEnv() adminToken {
	token := strings.TrimSpace(os.Getenv("ADMIN_TOKEN"))
	// A space means that a comment of the .env file became a part of the token.
	if token != "" && (len(token) < config.AdminTokenMinLength || strings.ContainsFunc(token, unicode.IsSpace)) {
		log.Printf("[%s] ADMIN_TOKEN needs at least %d characters and no spaces, so the admin API stays off", isoNow(), config.AdminTokenMinLength)
		token = ""
	}
	return newAdminToken(token)
}

func (a adminToken) allows(r *http.Request) bool {
	token, isBearer := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	digest := sha256.Sum256([]byte(token))
	return a.set && isBearer && subtle.ConstantTimeCompare(digest[:], a.digest[:]) == 1
}

// requireAdmin limits only the requests that it refuses, so nobody can lock
// the operator out.
func (s *Server) requireAdmin(next http.HandlerFunc) http.HandlerFunc {
	refuse := s.withHTTPRateLimit("adminApi", "Too many admin requests. Please wait.", func(w http.ResponseWriter, _ *http.Request) {
		if !s.admin.set {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "This relay has no admin token"})
			return
		}
		writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "Wrong admin token"})
	})
	return func(w http.ResponseWriter, r *http.Request) {
		if !s.admin.allows(r) {
			refuse(w, r)
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		next(w, r)
	}
}

// numbers reads whole numbers from the query. A missing one is 0.
func numbers(w http.ResponseWriter, r *http.Request, names ...string) (map[string]int64, bool) {
	values := map[string]int64{}
	for _, name := range names {
		raw := r.URL.Query().Get(name)
		if raw == "" {
			continue
		}
		value, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || value < 0 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": name + " must be a whole number"})
			return nil, false
		}
		values[name] = value
	}
	return values, true
}

func (s *Server) handleAdminStats(w http.ResponseWriter, r *http.Request) {
	query, ok := numbers(w, r, "since", "group", "shift")
	if !ok {
		return
	}
	now := time.Now()
	stats, err := s.store.GetStats(time.UnixMilli(query["since"]), query["group"], time.Duration(query["shift"]%60)*time.Minute)
	period, end := s.quota.period(now)
	var usage store.RelayUsage
	if err == nil {
		usage, err = s.store.GetRelayUsage(period, "")
	}
	if err != nil {
		log.Printf("[%s] Admin statistics failed: %v", isoNow(), err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "Internal server error"})
		return
	}
	s.mu.Lock()
	connected := len(s.online)
	for i := range stats.Devices {
		stats.Devices[i].Online = s.online[stats.Devices[i].ID] != nil
	}
	s.mu.Unlock()
	traffic := map[string]any{"bytes": usage.Total, "resetsAt": end.UnixMilli()}
	if s.quota.total > 0 {
		traffic["limit"] = s.quota.total
	}
	writeJSON(w, http.StatusOK, struct {
		store.Stats
		Now       int64          `json:"now"`
		Connected int            `json:"connected"`
		Traffic   map[string]any `json:"traffic"`
	}{stats, now.UnixMilli(), connected, traffic})
}

// adminPage is how many transfers one answer has at most.
const adminPage = 200

func (s *Server) handleAdminTransfers(w http.ResponseWriter, r *http.Request) {
	numeric, ok := numbers(w, r, "since", "before", "group", "limit")
	if !ok {
		return
	}
	limit := int(min(numeric["limit"], adminPage))
	if limit == 0 {
		limit = adminPage
	}
	text := r.URL.Query()
	transfers, err := s.store.LoggedTransfers(store.LogFilter{
		Kind: text.Get("kind"), Route: text.Get("route"), Transport: text.Get("transport"), Outcome: text.Get("outcome"), Device: text.Get("device"),
		Group: numeric["group"], Since: numeric["since"], Before: numeric["before"],
	}, limit+1)
	if err != nil {
		log.Printf("[%s] Admin transfers failed: %v", isoNow(), err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "Internal server error"})
		return
	}
	more := len(transfers) > limit
	if more {
		transfers = transfers[:limit]
	}
	writeJSON(w, http.StatusOK, map[string]any{"transfers": transfers, "more": more})
}
