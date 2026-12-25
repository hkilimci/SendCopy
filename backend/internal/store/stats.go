package store

import (
	"database/sql"
	"time"
)

// Stats is what the operator of the relay may see. It has numbers and device
// names, but no pairing code, because a code lets a device ask to join.
type Stats struct {
	Groups  []GroupStat  `json:"groups"`
	Devices []DeviceStat `json:"devices"`
	Links   []LinkStat   `json:"links"`
	Hours   []HourStat   `json:"hours"`
	// Running holds the newest open transfers. They have no ID yet.
	Running []LoggedTransfer `json:"running"`
	// LoggedSince is the time of the oldest transfer in the log, 0 without one.
	LoggedSince int64 `json:"loggedSince"`
}

// GroupStat is a group that exists now.
type GroupStat struct {
	ID        int64 `json:"id"`
	CreatedAt int64 `json:"createdAt"`
}

// DeviceStat is a device that is in a group now.
type DeviceStat struct {
	Party
	GroupID  int64 `json:"groupId"`
	PairedAt int64 `json:"pairedAt"`
	Online   bool  `json:"online"`
}

// LinkStat adds up the completed transfers from one device to another.
type LinkStat struct {
	GroupID  int64 `json:"groupId"`
	Sender   Party `json:"sender"`
	Receiver Party `json:"receiver"`
	Count    int64 `json:"count"`
	Bytes    int64 `json:"bytes"`
	LastAt   int64 `json:"lastAt"`
}

// HourStat adds up the transfers of one way that ended in the same hour. The
// client makes days of its own time zone from the hours. In some zones an hour
// starts in the middle of a UTC hour, so the client can shift them.
type HourStat struct {
	StartedAt int64  `json:"startedAt"`
	Kind      string `json:"kind"`
	Route     string `json:"route"`
	Transport string `json:"transport"`
	Outcome   string `json:"outcome"`
	Count     int64  `json:"count"`
	Bytes     int64  `json:"bytes"`
}

func unixMilli(iso string) int64 {
	at, err := parseISOTime(iso)
	if err != nil {
		return 0
	}
	return at.UnixMilli()
}

// GetStats describes the relay now, and its transfers since the given time. A
// group limits only the transfers. The hours start shift before the hours of UTC.
func (d *DB) GetStats(since time.Time, group int64, shift time.Duration) (Stats, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var s Stats
	var err error
	if s.Groups, err = query(d, func(rows *sql.Rows, g *GroupStat) error {
		var created string
		defer func() { g.CreatedAt = unixMilli(created) }()
		return rows.Scan(&g.ID, &created)
	}, "SELECT id, created_at FROM device_groups ORDER BY id"); err != nil {
		return s, err
	}
	if s.Devices, err = query(d, func(rows *sql.Rows, m *DeviceStat) error {
		var paired string
		defer func() { m.PairedAt = unixMilli(paired) }()
		return rows.Scan(&m.ID, &m.Name, &m.Platform, &m.GroupID, &paired, &m.Online)
	}, "SELECT device_id, device_name, platform, group_id, paired_at, socket_id IS NOT NULL FROM devices ORDER BY id"); err != nil {
		return s, err
	}
	where, args := LogFilter{Since: since.UnixMilli(), Group: group}.where()
	// With MAX, SQLite takes the names from the newest transfer.
	if s.Links, err = query(d, func(rows *sql.Rows, l *LinkStat) error {
		return rows.Scan(&l.GroupID, &l.Sender.ID, &l.Sender.Name, &l.Sender.Platform, &l.Receiver.ID, &l.Receiver.Name, &l.Receiver.Platform, &l.Count, &l.Bytes, &l.LastAt)
	}, `SELECT group_id, sender_id, sender_name, sender_platform, receiver_id, receiver_name, receiver_platform, COUNT(*), SUM(moved), MAX(ended_at)
		FROM transfer_log WHERE outcome='completed' AND `+where+` GROUP BY group_id, sender_id, receiver_id`, args...); err != nil {
		return s, err
	}
	if s.Hours, err = query(d, func(rows *sql.Rows, h *HourStat) error {
		return rows.Scan(&h.StartedAt, &h.Kind, &h.Route, &h.Transport, &h.Outcome, &h.Count, &h.Bytes)
	}, `SELECT (ended_at+?)/3600000*3600000-? AS hour, kind, route, transport, outcome, COUNT(*), SUM(moved)
		FROM transfer_log WHERE `+where+` GROUP BY hour, kind, route, transport, outcome ORDER BY hour`, append([]any{shift.Milliseconds(), shift.Milliseconds()}, args...)...); err != nil {
		return s, err
	}
	open, err := d.queryResumableLocked("phase IN ('offered','accepted') AND expires_at>? ORDER BY created_at DESC LIMIT 50", time.Now().UnixMilli())
	if err != nil {
		return s, err
	}
	s.Running = []LoggedTransfer{}
	for i := range open {
		t := open[i].describe()
		sender, err := d.partyLocked(t.Sender.ID)
		if err != nil {
			return s, err
		}
		t.Sender.Platform = sender.Platform
		if t.Receiver, err = d.partyLocked(t.Receiver.ID); err != nil {
			return s, err
		}
		s.Running = append(s.Running, t)
	}
	err = d.db.QueryRow("SELECT COALESCE(MIN(ended_at),0) FROM transfer_log").Scan(&s.LoggedSince)
	return s, err
}
