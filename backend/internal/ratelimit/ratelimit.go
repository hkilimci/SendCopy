// Package ratelimit implements in-memory HTTP and WebSocket rate limiting.
package ratelimit

import (
	"sync"
	"time"

	"sendcopy-backend/internal/config"
)

type entry struct {
	count     int
	resetTime time.Time
}

// Result describes the outcome of a rate limit check.
type Result struct {
	Allowed      bool
	RetryAfterMs int64
}

// HTTPLimiter limits HTTP requests per key (client IP).
type HTTPLimiter struct {
	mu      sync.Mutex
	records map[string]*entry
	limit   config.Limit
}

// NewHTTPLimiter creates a new HTTP limiter.
func NewHTTPLimiter(limit config.Limit) *HTTPLimiter {
	return &HTTPLimiter{records: map[string]*entry{}, limit: limit}
}

// Check records and checks a request for key.
func (l *HTTPLimiter) Check(key string) Result {
	l.mu.Lock()
	defer l.mu.Unlock()
	return checkStore(l.records, key, l.limit, time.Now())
}

// CleanupExpired removes expired records from the HTTP limiter store.
func (l *HTTPLimiter) CleanupExpired() {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	for key, rec := range l.records {
		if !now.Before(rec.resetTime) {
			delete(l.records, key)
		}
	}
}

func checkStore(store map[string]*entry, key string, limit config.Limit, now time.Time) Result {
	if limit.Max <= 0 {
		return Result{Allowed: true}
	}
	rec, ok := store[key]
	if !ok || !now.Before(rec.resetTime) {
		store[key] = &entry{count: 1, resetTime: now.Add(limit.Window)}
		return Result{Allowed: true}
	}
	if rec.count >= limit.Max {
		return Result{Allowed: false, RetryAfterMs: rec.resetTime.Sub(now).Milliseconds()}
	}
	rec.count++
	return Result{Allowed: true}
}

// SocketRateLimiter tracks per-socket, per-IP, and per-identity socket limits.
type SocketRateLimiter struct {
	mu                 sync.Mutex
	socketRateLimits   map[string]*entry
	socketIPRateLimits map[string]*entry
	claimIdentity      map[string]*entry
	socketClientIPs    map[string]string
	socketIdentities   map[string]string
	globalClaimFailure *entry
}

// NewSocketRateLimiter creates a new socket rate limiter.
func NewSocketRateLimiter() *SocketRateLimiter {
	return &SocketRateLimiter{
		socketRateLimits:   map[string]*entry{},
		socketIPRateLimits: map[string]*entry{},
		claimIdentity:      map[string]*entry{},
		socketClientIPs:    map[string]string{},
		socketIdentities:   map[string]string{},
	}
}

// RegisterSocket records the client IP for a socket.
func (r *SocketRateLimiter) RegisterSocket(socketID, clientIP string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.socketClientIPs[socketID] = clientIP
}

// RegisterSocketIdentity binds a socket to an authenticated device identity so
// its per-identity budgets survive reconnects.
func (r *SocketRateLimiter) RegisterSocketIdentity(socketID, identity string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.socketIdentities[socketID] = identity
}

// UnregisterSocket deletes the client IP record for a socket.
func (r *SocketRateLimiter) UnregisterSocket(socketID string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.socketClientIPs, socketID)
	delete(r.socketIdentities, socketID)
}

// CheckSocketRateLimit checks both the per-socket and per-IP limits for an event.
func (r *SocketRateLimiter) CheckSocketRateLimit(socketID, eventName string) Result {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()

	socketLim, ok := config.SocketLimits[eventName]
	if !ok {
		return Result{Allowed: true}
	}
	budgetKey := socketID
	if identity, ok := r.socketIdentities[socketID]; ok && identity != "" {
		budgetKey = "device:" + identity
	}
	socketResult := checkStore(r.socketRateLimits, budgetKey+":"+eventName, socketLim, now)
	if !socketResult.Allowed {
		return socketResult
	}

	ipLimit, ok := config.SocketIPLimits[eventName]
	if !ok {
		return socketResult
	}
	clientIP, ok := r.socketClientIPs[socketID]
	if !ok || clientIP == "" {
		return socketResult
	}
	ipResult := checkStore(r.socketIPRateLimits, clientIP+":"+eventName, ipLimit, now)
	if ipResult.Allowed {
		return socketResult
	}
	return ipResult
}

// CheckClaimIdentityRateLimit limits claim attempts per IP + device identity.
func (r *SocketRateLimiter) CheckClaimIdentityRateLimit(clientIP, deviceIdentity string) Result {
	r.mu.Lock()
	defer r.mu.Unlock()
	return checkStore(r.claimIdentity, clientIP+":"+deviceIdentity, config.OneTimeTransferClaimIdentityLimit, time.Now())
}

// CleanupSocketRateLimits is retained for API compatibility. Per-socket
// counters are no longer deleted on disconnect so reconnecting cannot reset
// the budget; entries expire via CleanupExpired.
func (r *SocketRateLimiter) CleanupSocketRateLimits(socketID string) {
	_ = socketID
}

// CheckGlobalClaimBudget reports whether the global claim-failure budget is
// exhausted without consuming it.
func (r *SocketRateLimiter) CheckGlobalClaimBudget() Result {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	limit := config.OneTimeTransferGlobalClaimLimit
	if r.globalClaimFailure == nil || !now.Before(r.globalClaimFailure.resetTime) {
		return Result{Allowed: true}
	}
	if r.globalClaimFailure.count >= limit.Max {
		return Result{Allowed: false, RetryAfterMs: r.globalClaimFailure.resetTime.Sub(now).Milliseconds()}
	}
	return Result{Allowed: true}
}

// RecordGlobalClaimFailure counts one failed one-time claim attempt globally.
func (r *SocketRateLimiter) RecordGlobalClaimFailure() {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	limit := config.OneTimeTransferGlobalClaimLimit
	if r.globalClaimFailure == nil || !now.Before(r.globalClaimFailure.resetTime) {
		r.globalClaimFailure = &entry{count: 1, resetTime: now.Add(limit.Window)}
		return
	}
	r.globalClaimFailure.count++
}

// CleanupExpired removes all expired entries from socket and identity stores.
func (r *SocketRateLimiter) CleanupExpired() {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	for _, store := range []map[string]*entry{r.socketRateLimits, r.socketIPRateLimits, r.claimIdentity} {
		for key, rec := range store {
			if !now.Before(rec.resetTime) {
				delete(store, key)
			}
		}
	}
}
