package server

import (
	"fmt"
	"log"
	"os"
	"strconv"
	"time"

	"github.com/zishang520/socket.io/v2/socket"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/store"
)

// relayQuota limits the file bytes that the relay passes on in one month. Zero
// means no limit, which is the default for a relay of one's own. Text and
// direct transfers on the same network never count.
type relayQuota struct {
	group, total int64
	resetDay     int
}

// Reasons why the relay does not carry a file. It can still go directly.
const (
	blockedSize  = "too_large"
	blockedGroup = "quota_exceeded"
	blockedTotal = "relay_full"
)

// v2UsageBatch is how many bytes of a transfer are counted in memory before
// they are stored. A crash of the relay forgets at most this much.
const v2UsageBatch = 4 * 1024 * 1024

func quotaFromEnv() relayQuota {
	number := func(name string, fallback, most float64) float64 {
		raw := os.Getenv(name)
		if raw == "" {
			return fallback
		}
		value, err := strconv.ParseFloat(raw, 64)
		if err != nil || !(value >= 0 && value <= most) {
			log.Fatalf("Invalid %s %q", name, raw)
		}
		return value
	}
	const gb = 1 << 30
	q := relayQuota{
		group:    int64(number("RELAY_GROUP_QUOTA_GB", 0, 1e6) * gb),
		total:    int64(number("RELAY_TOTAL_QUOTA_GB", 0, 1e6) * gb),
		resetDay: int(number("RELAY_QUOTA_RESET_DAY", 1, 28)),
	}
	q.resetDay = max(q.resetDay, 1)
	return q
}

// period returns the current month of the quota. Its days begin at 00:00 UTC.
func (q relayQuota) period(now time.Time) (key string, end time.Time) {
	now = now.UTC()
	start := time.Date(now.Year(), now.Month(), max(q.resetDay, 1), 0, 0, 0, 0, time.UTC)
	if now.Before(start) {
		start = start.AddDate(0, -1, 0)
	}
	return start.Format(time.DateOnly), start.AddDate(0, 1, 0)
}

// explain is the sentence that both users read. The two devices can always
// finish the transfer on the same network.
func (q relayQuota) explain(blocked string) string {
	_, end := q.period(time.Now())
	switch blocked {
	case blockedSize:
		return fmt.Sprintf("Files over %d GB are only sent directly. Connect both devices to the same network.", config.MaxRelayFileSize>>30)
	case blockedGroup:
		return "This file does not fit into what is left of the sender's relay traffic until " + end.Format("January 2") + ". Connect both devices to the same network."
	case blockedTotal:
		return "The relay has no traffic left until " + end.Format("January 2") + ". Connect both devices to the same network."
	}
	return ""
}

// v2Blocked tells why the relay does not carry the rest of this transfer. The
// quota is only checked when a sender asks for the relay.
func (s *Server) v2Blocked(t *store.ResumableTransfer) string {
	if t.Phase != store.PhaseAccepted || t.Admitted || t.NextChunk == v2Count(t.Size) {
		return ""
	}
	if t.Size > config.MaxRelayFileSize {
		return blockedSize
	}
	if live := s.v2Live[t.ID]; live != nil {
		return live.blocked
	}
	return ""
}

// v2Admit reserves the relay for the whole rest of a file, so that a file
// never stops halfway because of the quota.
func (s *Server) v2Admit(ack socket.Ack, t *store.ResumableTransfer) bool {
	if t.Admitted {
		return true
	}
	blocked := s.v2Blocked(t)
	if blocked != blockedSize {
		blocked = ""
		if s.quota.group > 0 || s.quota.total > 0 {
			period, _ := s.quota.period(time.Now())
			usage, err := s.store.GetRelayUsage(period, t.SenderID)
			if err != nil {
				ackFail(ack, "storage", "Transfer storage unavailable")
				return false
			}
			rest := t.Size - t.NextChunk*config.ChunkSize
			if s.quota.total > 0 && usage.Total+usage.TotalReserved+rest > s.quota.total {
				blocked = blockedTotal
			} else if s.quota.group > 0 && usage.Group+usage.GroupReserved+rest > s.quota.group {
				blocked = blockedGroup
			}
		}
	}
	next := *t
	next.Admitted = blocked == ""
	s.v2LiveFor(t.ID).blocked = blocked
	if blocked != "" {
		s.v2Renew(&next)
	}
	if !s.saveV2(ack, t, next) {
		return false
	}
	s.v2Changed(t)
	if blocked != "" {
		ackFail(ack, blocked, s.quota.explain(blocked))
		return false
	}
	return true
}

// v2Served counts a chunk that goes out to the receiver. Counting it here and
// not at the receipt also covers a receiver that never confirms.
func (s *Server) v2Served(t *store.ResumableTransfer, live *v2Live, bytes int64) {
	live.sender = t.SenderID
	live.served += bytes
	live.uncounted += bytes
	if live.uncounted >= v2UsageBatch {
		s.v2SaveUsage(live)
	}
}

// v2SaveUsage stores what was counted and warns the group once it has used
// most of its quota.
func (s *Server) v2SaveUsage(live *v2Live) {
	bytes := live.uncounted
	if bytes == 0 {
		return
	}
	period, _ := s.quota.period(time.Now())
	if err := s.store.AddRelayUsage(period, live.sender, bytes); err != nil {
		log.Printf("[%s] Cannot store relay usage: %v", isoNow(), err)
		return
	}
	live.uncounted = 0
	if s.quota.group == 0 {
		return
	}
	usage, err := s.store.GetRelayUsage(period, live.sender)
	limit := s.quota.group / 5 * 4
	if err != nil || usage.Group < limit || usage.Group-bytes >= limit {
		return
	}
	devices := []string{live.sender}
	if record, err := s.store.GetDeviceByDeviceID(live.sender); err == nil && record != nil {
		if group, err := s.store.GetDevicesByGroup(record.PairingCode); err == nil {
			devices = devices[:0]
			for _, device := range group {
				devices = append(devices, device.DeviceID)
			}
		}
	}
	for _, device := range devices {
		for sid := range s.socketIDsForDeviceLocked(device) {
			if sock := s.socketByID(sid); sock != nil {
				sock.Emit("relay-usage-warning", s.usageState(usage))
			}
		}
	}
}

// usageState is what users see: only the traffic of their own group. The admin
// API has the traffic of the whole relay.
func (s *Server) usageState(usage store.RelayUsage) map[string]any {
	_, end := s.quota.period(time.Now())
	state := map[string]any{"success": true, "groupBytes": usage.Group, "resetsAt": end.UnixMilli()}
	if s.quota.group > 0 {
		state["groupLimit"] = s.quota.group
	}
	return state
}

func (s *Server) handleRelayUsage(ack socket.Ack, d *authenticatedDevice) {
	period, _ := s.quota.period(time.Now())
	usage, err := s.store.GetRelayUsage(period, d.DeviceID)
	if err != nil {
		ackFail(ack, "storage", "Transfer storage unavailable")
		return
	}
	ackResponse(ack, s.usageState(usage))
}
