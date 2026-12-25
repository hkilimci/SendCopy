package ratelimit

import (
	"testing"
	"time"

	"sendcopy-backend/internal/config"
)

func TestHTTPLimiterCleanupExpired(t *testing.T) {
	limiter := NewHTTPLimiter(config.Limit{Window: 10 * time.Millisecond, Max: 2})
	if res := limiter.Check("1.2.3.4"); !res.Allowed {
		t.Fatal("first request should be allowed")
	}
	if res := limiter.Check("1.2.3.4"); !res.Allowed {
		t.Fatal("second request should be allowed")
	}
	if res := limiter.Check("1.2.3.4"); res.Allowed {
		t.Fatal("third request should be denied")
	}
	time.Sleep(15 * time.Millisecond)
	limiter.CleanupExpired()
	limiter.mu.Lock()
	remaining := len(limiter.records)
	limiter.mu.Unlock()
	if remaining != 0 {
		t.Fatalf("expected expired records to be removed, got %d", remaining)
	}
	if res := limiter.Check("1.2.3.4"); !res.Allowed {
		t.Fatal("request after cleanup should be allowed")
	}
}
