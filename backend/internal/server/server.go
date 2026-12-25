// Package server wires the SendCopy HTTP API and Socket.IO relay handlers.
package server

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/zishang520/engine.io/v2/types"
	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	authcrypto "sendcopy-backend/internal/crypto"
	"sendcopy-backend/internal/ratelimit"
	"sendcopy-backend/internal/redact"
	"sendcopy-backend/internal/store"
)

type pendingAuth struct {
	Challenge string
	ExpiresAt time.Time
}

type authenticatedDevice struct {
	DeviceID    string
	PublicKey   string
	Fingerprint string
	DeviceName  string
	Platform    string
}

type clipboardOfferParty struct {
	DeviceID   string
	DeviceName string
}

type clipboardOffer struct {
	ClipboardTransferID string
	Payload             map[string]any
	SenderSocketID      string
	ReceiverSocketID    string
	SenderDeviceID      string
	CreatedAt           time.Time
	TimeoutTimer        *time.Timer
	Receiver            clipboardOfferParty
}

// Server holds all relay state and HTTP/Socket.IO wiring.
type Server struct {
	mu                   sync.Mutex
	backgroundCancel     context.CancelFunc
	background           sync.WaitGroup
	closed               bool
	mcpReceipts          map[string]*mcpReceipt
	store                *store.DB
	io                   *socket.Server
	handler              http.Handler
	rate                 *ratelimit.SocketRateLimiter
	httpLimiters         map[string]*ratelimit.HTTPLimiter
	pendingAuth          map[string]*pendingAuth
	pendingAuthIP        map[string]string
	authenticatedSockets map[string]*authenticatedDevice

	// Volatile transfer state; see transfer_v2.go. v2Boot identifies this
	// process, so clients notice that a restart lost their staged chunks.
	v2Live     map[string]*v2Live
	v2Boot     string
	v2Buffered int64
	v2Budget   int64

	pendingClipboardOffers map[string]*clipboardOffer
	pairingCodes           map[string]string
	sockets                map[string]*socket.Socket
	transferTimeout        time.Duration
	quota                  relayQuota
	admin                  adminToken
	offerTimeout           time.Duration
	joinWindow             time.Duration
}

// New constructs a Server bound to the given SQLite store.
func New(db *store.DB) *Server {
	s := &Server{
		store:                db,
		mcpReceipts:          make(map[string]*mcpReceipt),
		rate:                 ratelimit.NewSocketRateLimiter(),
		httpLimiters:         map[string]*ratelimit.HTTPLimiter{},
		pendingAuth:          map[string]*pendingAuth{},
		pendingAuthIP:        map[string]string{},
		authenticatedSockets: map[string]*authenticatedDevice{},

		v2Live:                 map[string]*v2Live{},
		v2Boot:                 newV2Boot(),
		v2Budget:               config.TransferBufferBudget,
		quota:                  quotaFromEnv(),
		admin:                  adminTokenFromEnv(),
		pendingClipboardOffers: map[string]*clipboardOffer{},
		pairingCodes:           map[string]string{},
		sockets:                map[string]*socket.Socket{},
		transferTimeout:        config.TransferTimeout,
		offerTimeout:           config.TransferOfferTimeout,
		joinWindow:             config.PairingJoinWindow,
	}
	if s.admin.set {
		db.EnableTransferLog()
	}
	for name, limit := range config.HTTPLimits {
		s.httpLimiters[name] = ratelimit.NewHTTPLimiter(limit)
	}

	opts := socket.DefaultServerOptions()
	opts.SetServeClient(false)
	opts.SetMaxHttpBufferSize(config.MaxHTTPBufferSize)
	opts.SetCors(&types.Cors{
		Origin:  "*",
		Methods: []string{"GET", "POST"},
	})
	s.io = socket.NewServer(nil, opts)
	s.io.On("connection", s.onConnection)
	s.handler = s.buildHandler()
	return s
}

// Handler returns the HTTP handler for the server (API + Socket.IO).
func (s *Server) Handler() http.Handler {
	return s.handler
}

// StartBackground starts periodic cleanup tasks.
func (s *Server) StartBackground() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.backgroundCancel != nil {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	s.backgroundCancel = cancel
	s.background.Go(func() {
		ticker := time.NewTicker(5 * time.Minute)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
			s.rate.CleanupExpired()
			for _, limiter := range s.httpLimiters {
				limiter.CleanupExpired()
			}
		}
	})
	s.background.Go(func() {
		ticker := time.NewTicker(30 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
			}
			s.mu.Lock()
			s.sweepV2()
			s.mu.Unlock()
			if _, err := s.store.CleanupExpiredOneTimeTransfers(); err != nil {
				log.Printf("[%s] One-time cleanup failed: %v", isoNow(), err)
			}
			if err := s.store.CleanupMembership(time.Now().Add(-config.ContactRetention)); err != nil {
				log.Printf("[%s] Membership cleanup failed: %v", isoNow(), err)
			}
			if err := s.store.CleanupTransferLog(time.Now().Add(-config.TransferLogRetention), config.TransferLogMaxRows); err != nil {
				log.Printf("[%s] Cleanup of the transfer log failed: %v", isoNow(), err)
			}
		}
	})
	s.background.Go(func() { s.runDailyCleanup(ctx) })
}

func (s *Server) runDailyCleanup(ctx context.Context) {
	for {
		now := time.Now()
		next := time.Date(now.Year(), now.Month(), now.Day(), 23, 59, 0, 0, now.Location())
		if !now.Before(next) {
			next = next.AddDate(0, 0, 1)
		}
		log.Printf("[%s] Next daily cleanup scheduled for %s", isoNow(), next.Format(time.RFC3339))
		timer := time.NewTimer(time.Until(next))
		select {
		case <-ctx.Done():
			timer.Stop()
			return
		case <-timer.C:
		}
		period, _ := s.quota.period(time.Now())
		if err := s.store.CleanupRelayUsage(period); err != nil {
			log.Printf("[%s] Daily cleanup of the relay usage failed: %v", isoNow(), err)
		}
		deleted, err := s.store.CleanupEmptyGroups()
		if err != nil {
			log.Printf("[%s] Daily cleanup failed: %v", isoNow(), err)
			continue
		}
		if deleted > 0 {
			log.Printf("[%s] Daily cleanup: removed %d empty device group(s)", isoNow(), deleted)
		} else {
			log.Printf("[%s] Daily cleanup: no empty groups to remove", isoNow())
		}
	}
}

// Close releases resources owned by the server.
func (s *Server) Close() {
	s.mu.Lock()
	s.closed = true
	for _, live := range s.v2Live {
		s.v2SaveUsage(live)
	}
	if s.backgroundCancel != nil {
		s.backgroundCancel()
	}
	for _, o := range s.pendingClipboardOffers {
		if o.TimeoutTimer != nil {
			o.TimeoutTimer.Stop()
		}
	}
	s.mu.Unlock()
	s.background.Wait()
	if s.io != nil {
		s.io.Close(nil)
	}
}

func isoNow() string {
	return time.Now().UTC().Format("2006-01-02T15:04:05.000Z")
}

func newUUID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("%d", time.Now().UnixNano())
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func (s *Server) onConnection(clients ...any) {
	if len(clients) == 0 {
		return
	}
	sock, ok := clients[0].(*socket.Socket)
	if !ok || sock == nil {
		return
	}
	sid := string(sock.Id())
	log.Printf("[%s] Client connected: %s", isoNow(), sid)
	clientIP := clientIPFromSocket(sock)

	s.mu.Lock()
	pendingForIP := 0
	for pendingSID := range s.pendingAuth {
		if s.pendingAuthIP[pendingSID] == clientIP {
			pendingForIP++
		}
	}
	if len(s.pendingAuth) >= config.MaxPendingConnections || pendingForIP >= config.MaxPendingConnectionsPerIP {
		s.mu.Unlock()
		log.Printf("[%s] Rejecting unauthenticated connection %s from %s: pending cap reached", isoNow(), sid, clientIP)
		sock.Disconnect(true)
		return
	}
	s.mu.Unlock()

	s.rate.RegisterSocket(sid, clientIP)

	challenge, err := authcrypto.GenerateChallenge()
	if err != nil {
		log.Printf("[%s] Failed to generate auth challenge: %v", isoNow(), err)
		return
	}

	s.mu.Lock()
	s.sockets[sid] = sock
	s.pendingAuth[sid] = &pendingAuth{
		Challenge: challenge,
		ExpiresAt: time.Now().Add(config.AuthChallengeTimeout),
	}
	s.pendingAuthIP[sid] = clientIP
	s.mu.Unlock()

	time.AfterFunc(config.AuthChallengeTimeout, func() {
		s.mu.Lock()
		if _, pending := s.pendingAuth[sid]; !pending {
			s.mu.Unlock()
			return
		}
		delete(s.pendingAuth, sid)
		delete(s.pendingAuthIP, sid)
		delete(s.sockets, sid)
		delete(s.pairingCodes, sid)
		s.rate.CleanupSocketRateLimits(sid)
		s.rate.UnregisterSocket(sid)
		s.mu.Unlock()
		log.Printf("[%s] Auth challenge expired for %s; disconnecting", isoNow(), sid)
		sock.Disconnect(true)
	})

	s.registerAuthHandlers(sock, sid)
	s.registerPairingHandlers(sock, sid)
	s.registerJoinHandlers(sock, sid)
	s.registerClipboardHandlers(sock, sid)
	s.registerOneTimeHandlers(sock, sid)
	s.registerKnownDeviceHandlers(sock, sid)
	s.registerAPIKeyHandlers(sock, sid)
	s.registerTransferV2(sock, sid)

	s.onEvent(sock, "ping", func(args []any) {
		res := s.rate.CheckSocketRateLimit(sid, "ping")
		if !res.Allowed {
			return
		}
		sock.Emit("pong")
	})

	sock.On("disconnect", func(reason ...any) {
		s.onDisconnect(sock, sid)
	})

	log.Printf("[%s] Sending auth challenge to %s", isoNow(), sid)
	sock.Emit("auth-challenge", map[string]any{"challenge": challenge})
}

func (s *Server) onDisconnect(sock *socket.Socket, sid string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	log.Printf("[%s] Client disconnected: %s", isoNow(), sid)

	pairingCode := s.pairingCodes[sid]
	device := s.authenticatedSockets[sid]

	delete(s.pendingAuth, sid)
	delete(s.pendingAuthIP, sid)
	delete(s.authenticatedSockets, sid)
	s.rate.CleanupSocketRateLimits(sid)
	s.rate.UnregisterSocket(sid)

	for transferID, offer := range s.pendingClipboardOffers {
		if offer.SenderSocketID != sid && offer.ReceiverSocketID != sid {
			continue
		}
		if offer.TimeoutTimer != nil {
			offer.TimeoutTimer.Stop()
		}
		if offer.ReceiverSocketID == sid {
			s.emitClipboardRejectedLocked(offer, "unavailable")
		} else {
			s.logOffer(offer, store.PhaseCancelled)
		}
		delete(s.pendingClipboardOffers, transferID)
	}

	if pairingCode != "" {
		group, err := s.store.GetGroup(pairingCode)
		if err == nil && group != nil {
			disconnected, err := s.store.DisconnectDevice(sid)
			if err == nil && disconnected != nil {
				log.Printf("[%s] Device '%s' disconnected from group %s", isoNow(), disconnected.DeviceName, redact.Code(pairingCode))
				s.emitDevicesUpdatedForGroupMinimal(pairingCode)
			}
		}
	}
	delete(s.pairingCodes, sid)
	delete(s.sockets, sid)
	s.v2DropSocket(sid)
	if device != nil {
		s.knownDevicesChangedLocked(device.DeviceID)
	}
}

// cancelClipboardOffersForSocketsLocked cancels pending offers for socketIDs.
func (s *Server) cancelClipboardOffersForSocketsLocked(socketIDs map[string]bool, reason string) {
	if len(socketIDs) == 0 {
		return
	}
	for id, offer := range s.pendingClipboardOffers {
		senderHit := socketIDs[offer.SenderSocketID]
		receiverHit := socketIDs[offer.ReceiverSocketID]
		if !senderHit && !receiverHit {
			continue
		}
		if offer.TimeoutTimer != nil {
			offer.TimeoutTimer.Stop()
		}
		if receiverHit && !senderHit {
			s.emitClipboardRejectedLocked(offer, reason)
		} else {
			s.logOffer(offer, store.PhaseCancelled)
		}
		delete(s.pendingClipboardOffers, id)
	}
}

// cancelClipboardOffersBetweenDevicesLocked cancels pending offers between two devices.
func (s *Server) cancelClipboardOffersBetweenDevicesLocked(a, b, reason string) {
	for id, o := range s.pendingClipboardOffers {
		if (o.SenderDeviceID == a && o.Receiver.DeviceID == b) || (o.SenderDeviceID == b && o.Receiver.DeviceID == a) {
			if o.TimeoutTimer != nil {
				o.TimeoutTimer.Stop()
			}
			s.emitClipboardRejectedLocked(o, reason)
			delete(s.pendingClipboardOffers, id)
		}
	}
}

// socketIDsForDeviceLocked returns all authenticated sockets of a device.
func (s *Server) socketIDsForDeviceLocked(deviceID string) map[string]bool {
	ids := map[string]bool{}
	for sid, dev := range s.authenticatedSockets {
		if dev != nil && dev.DeviceID == deviceID {
			ids[sid] = true
		}
	}
	return ids
}

// evictDeviceSocketsLocked de-authenticates and removes every other socket of
// deviceID from its group, cancelling its pending clipboard offers.
func (s *Server) evictDeviceSocketsLocked(deviceID, keepSID string, removedBy map[string]any, reason string) {
	ids := s.socketIDsForDeviceLocked(deviceID)
	delete(ids, keepSID)
	if len(ids) == 0 {
		return
	}
	for sid := range ids {
		if code := s.pairingCodes[sid]; code != "" && s.socketByID(sid) != nil {
			s.socketByID(sid).Leave(socket.Room(code))
		}
		if removedBy != nil && s.socketByID(sid) != nil {
			s.socketByID(sid).Emit("device-removed", map[string]any{"removedBy": removedBy})
		}
		delete(s.pairingCodes, sid)
		delete(s.authenticatedSockets, sid)
		delete(s.pendingAuth, sid)
		delete(s.pendingAuthIP, sid)
	}
	s.cancelClipboardOffersForSocketsLocked(ids, reason)
}

// onEvent wraps a socket event listener with panic protection and the server lock.
func (s *Server) onEvent(sock *socket.Socket, event string, fn func(args []any)) {
	err := sock.On(event, func(args ...any) {
		defer func() {
			if r := recover(); r != nil {
				log.Printf("[%s] Socket handler %s failed for %s: %v", isoNow(), event, sock.Id(), r)
				if ack := lastAck(args); ack != nil {
					ackFail(ack, "invalid", "Invalid request")
				}
			}
		}()
		s.mu.Lock()
		defer s.mu.Unlock()
		fn(args)
	})
	if err != nil {
		log.Printf("[%s] Failed to register handler %s: %v", isoNow(), event, err)
	}
}

func lastAck(args []any) socket.Ack {
	if len(args) == 0 {
		return nil
	}
	if ack, ok := args[len(args)-1].(socket.Ack); ok {
		return ack
	}
	return nil
}

// splitArgs separates the optional payload object and acknowledgement callback.
func splitArgs(args []any) (map[string]any, socket.Ack) {
	ack := lastAck(args)
	count := len(args)
	if ack != nil {
		count--
	}
	if count > 0 {
		if payload, ok := args[0].(map[string]any); ok {
			return payload, ack
		}
	}
	return map[string]any{}, ack
}

func ackResponse(ack socket.Ack, payload map[string]any) {
	if ack != nil {
		ack([]any{payload}, nil)
	}
}

func ackSuccess(ack socket.Ack) {
	ackResponse(ack, map[string]any{"success": true})
}

// ackError refuses a command for a reason clients only show to the user.
func ackError(ack socket.Ack, message string) {
	ackFail(ack, "rejected", message)
}

// ackFail refuses a command with a stable code that clients can act on. The
// message is for people and may change.
func ackFail(ack socket.Ack, code, message string) {
	ackResponse(ack, map[string]any{"success": false, "code": code, "error": message})
}

// ackRetry refuses a command that will succeed later without any change.
func ackRetry(ack socket.Ack, code, message string, retryAfterMs int64) {
	ackResponse(ack, map[string]any{"success": false, "code": code, "error": message, "retryAfterMs": max(retryAfterMs, 1)})
}

func ackRateLimited(ack socket.Ack, result ratelimit.Result) {
	ackRetry(ack, "rate_limited", "Too many requests. Please wait "+strconv.FormatInt(retrySeconds(result.RetryAfterMs), 10)+" seconds.", result.RetryAfterMs)
}

func getString(m map[string]any, key string) (string, bool) {
	v, ok := m[key]
	if !ok {
		return "", false
	}
	s, ok := v.(string)
	return s, ok
}

func getMap(m map[string]any, key string) (map[string]any, bool) {
	v, ok := m[key]
	if !ok {
		return nil, false
	}
	mm, ok := v.(map[string]any)
	return mm, ok
}

func isTruthy(v any) bool {
	switch t := v.(type) {
	case nil:
		return false
	case bool:
		return t
	case string:
		return len(t) > 0
	case float64:
		return t != 0
	case int:
		return t != 0
	case int64:
		return t != 0
	default:
		return true
	}
}

func getTruthy(m map[string]any, key string) bool {
	v, ok := m[key]
	return ok && isTruthy(v)
}

// toSafeInt returns an int64 when v is a safe JS integer number.
func toSafeInt(v any) (int64, bool) {
	switch t := v.(type) {
	case float64:
		if t != t || t > 9007199254740991 || t < -9007199254740991 {
			return 0, false
		}
		if t != float64(int64(t)) {
			return 0, false
		}
		return int64(t), true
	case int:
		return int64(t), true
	case int64:
		return t, true
	case json.Number:
		n, err := t.Int64()
		return n, err == nil
	default:
		return 0, false
	}
}

func stringPtr(v string) *string { return &v }

func normalizePublicKey(publicKey string) string {
	decoded, err := base64.StdEncoding.DecodeString(publicKey)
	if err != nil {
		return publicKey
	}
	return base64.StdEncoding.EncodeToString(decoded)
}

func isPrivateOrLoopbackAddress(address string) bool {
	normalized := address
	if strings.HasPrefix(normalized, "::ffff:") {
		normalized = strings.TrimPrefix(normalized, "::ffff:")
	}
	if normalized == "::1" || normalized == "127.0.0.1" {
		return true
	}
	parts := strings.Split(normalized, ".")
	if len(parts) != 4 {
		return false
	}
	var octets [4]int
	for i, p := range parts {
		if p == "" {
			return false
		}
		n := 0
		for _, c := range p {
			if c < '0' || c > '9' {
				return false
			}
			n = n*10 + int(c-'0')
			if n > 255 {
				return false
			}
		}
		octets[i] = n
	}
	a, b := octets[0], octets[1]
	return a == 10 || a == 127 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168)
}

func stripPort(address string) string {
	if host, _, err := net.SplitHostPort(address); err == nil {
		return host
	}
	return address
}

func rightmostForwardedFor(header string) string {
	parts := strings.Split(header, ",")
	for i := len(parts) - 1; i >= 0; i-- {
		if v := strings.TrimSpace(parts[i]); v != "" {
			return v
		}
	}
	return ""
}

var (
	trustedProxyOnce sync.Once
	trustedProxyNets []*net.IPNet
)

// isTrustedProxyAddress reports whether address is an explicitly configured
// reverse proxy (TRUSTED_PROXY_CIDRS, default loopback).
func isTrustedProxyAddress(address string) bool {
	trustedProxyOnce.Do(func() {
		raw := strings.TrimSpace(os.Getenv("TRUSTED_PROXY_CIDRS"))
		if raw == "" {
			raw = "127.0.0.1/32,::1/128"
		}
		for _, item := range strings.Split(raw, ",") {
			item = strings.TrimSpace(item)
			if item == "" {
				continue
			}
			if _, network, err := net.ParseCIDR(item); err == nil {
				trustedProxyNets = append(trustedProxyNets, network)
			}
		}
	})
	ip := net.ParseIP(address)
	if ip == nil {
		return false
	}
	for _, network := range trustedProxyNets {
		if network.Contains(ip) {
			return true
		}
	}
	return false
}

func clientIPFromSocket(sock *socket.Socket) string {
	direct := ""
	if hs := sock.Handshake(); hs != nil {
		direct = hs.Address
		if direct == "" && sock.Conn() != nil {
			direct = sock.Conn().RemoteAddress()
		}
		direct = stripPort(direct)
		headers := http.Header(hs.Headers)
		xff := headers.Get("X-Forwarded-For")
		if xff != "" && isTrustedProxyAddress(direct) {
			if rightmost := rightmostForwardedFor(xff); rightmost != "" {
				return rightmost
			}
		}
	}
	if direct != "" {
		return direct
	}
	return "unknown"
}

func clientIPFromRequest(r *http.Request) string {
	direct := stripPort(r.RemoteAddr)
	xff := r.Header.Get("X-Forwarded-For")
	if xff != "" && isTrustedProxyAddress(direct) {
		if rightmost := rightmostForwardedFor(xff); rightmost != "" {
			return rightmost
		}
	}
	if direct != "" {
		return direct
	}
	return "unknown"
}

func (s *Server) isAuthenticated(sid string) bool {
	_, ok := s.authenticatedSockets[sid]
	return ok
}

func (s *Server) getAuthenticatedDevice(sid string) *authenticatedDevice {
	return s.authenticatedSockets[sid]
}

func (s *Server) getPairingCode(sid string) string {
	return s.pairingCodes[sid]
}

func (s *Server) setPairingCode(sid, code string) {
	if code == "" {
		delete(s.pairingCodes, sid)
		return
	}
	s.pairingCodes[sid] = code
}

// currentGroupMembershipLocked confirms that the authenticated device on sid
// still has a devices row in its claimed group. Stale in-memory pairing state
// for departed or removed devices is cleared so handlers fail closed.
func (s *Server) currentGroupMembershipLocked(sid string) (string, *store.DeviceRecord, bool) {
	pairingCode := s.pairingCodes[sid]
	device := s.authenticatedSockets[sid]
	if pairingCode == "" || device == nil {
		return "", nil, false
	}
	member, err := s.store.GetDeviceInGroup(device.DeviceID, pairingCode)
	if err != nil {
		log.Printf("[%s] Failed to verify group membership for %s: %v", isoNow(), device.DeviceID, err)
		return "", nil, false
	}
	if member == nil {
		log.Printf("[%s] Clearing stale pairing state for %s in group %s", isoNow(), device.DeviceID, redact.Code(pairingCode))
		if sock := s.socketByID(sid); sock != nil {
			sock.Leave(socket.Room(pairingCode))
		}
		delete(s.pairingCodes, sid)
		return "", nil, false
	}
	return pairingCode, member, true
}

// emitTo sends an event to one connection. The caller must hold s.mu.
//
// Never use a Socket.IO room broadcast (io.To or socket.To) instead: engine.io
// v2.5.0 drops every packet that is queued behind a broadcast frame, so replies
// to commands would get lost.
func (s *Server) emitTo(sid, event string, data map[string]any) {
	if sock := s.socketByID(sid); sock != nil {
		sock.Emit(event, data)
	}
}

// emitToGroupLocked sends an event to every connected member except one.
func (s *Server) emitToGroupLocked(code, exceptSID, event string, data map[string]any) {
	members, err := s.store.GetDevicesByGroup(code)
	if err != nil {
		log.Printf("[%s] Failed reading group devices: %v", isoNow(), err)
		return
	}
	for _, member := range members {
		if member.SocketID != nil && *member.SocketID != exceptSID {
			s.emitTo(*member.SocketID, event, data)
		}
	}
}

func (s *Server) socketByID(sid string) *socket.Socket {
	if sid == "" {
		return nil
	}
	if sock, ok := s.sockets[sid]; ok && sock != nil {
		return sock
	}
	// Fall back to the Socket.IO namespace socket map (e.g. tests/injected sockets).
	if m := s.io.Sockets().Sockets(); m != nil {
		if sock, ok := m.Load(socket.SocketId(sid)); ok {
			return sock
		}
	}
	return nil
}

// emitDevicesUpdatedForGroup sends devices-updated with full device info.
func (s *Server) emitDevicesUpdatedForGroup(pairingCode string) {
	s.emitDevicesUpdatedForGroupMode(pairingCode, true)
}

// emitDevicesUpdatedForGroupMinimal mirrors the disconnect handler variant.
func (s *Server) emitDevicesUpdatedForGroupMinimal(pairingCode string) {
	s.emitDevicesUpdatedForGroupMode(pairingCode, false)
}

func (s *Server) emitDevicesUpdatedForGroupMode(pairingCode string, includeIdentity bool) {
	s.emitDevicesUpdatedForGroupExcept(pairingCode, includeIdentity, "")
}

// The requester reconciles its mutation via the command ACK, not an unsolicited broadcast.
func (s *Server) emitDevicesUpdatedForGroupExcept(pairingCode string, includeIdentity bool, exceptSID string) {
	if pairingCode == "" {
		return
	}
	devices, err := s.store.GetDevicesByGroup(pairingCode)
	if err != nil {
		log.Printf("[%s] Failed to get devices for group %s: %v", isoNow(), redact.Code(pairingCode), err)
		return
	}
	for _, viewer := range devices {
		if viewer.SocketID == nil || *viewer.SocketID == "" || *viewer.SocketID == exceptSID {
			continue
		}
		list := make([]map[string]any, 0, len(devices))
		for _, d := range devices {
			var action any
			if kd, err := s.store.GetKnownDevice(d.DeviceID, viewer.DeviceID); err == nil && kd != nil {
				action = kd.Action
			}
			device := map[string]any{
				"deviceId":               d.DeviceID,
				"deviceName":             d.DeviceName,
				"platform":               d.Platform,
				"isConnected":            d.SocketID != nil,
				"incomingTransferAction": action,
			}
			if includeIdentity {
				device["publicKey"] = nullableStringValue(d.PublicKey)
				device["fingerprint"] = nullableStringValue(d.Fingerprint)
			}
			list = append(list, device)
		}
		s.emitTo(*viewer.SocketID, "devices-updated", map[string]any{"devices": list})
	}
}

func nullableStringValue(v *string) any {
	if v == nil {
		return nil
	}
	return *v
}
