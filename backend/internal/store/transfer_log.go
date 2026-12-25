package store

import (
	"database/sql"
	"errors"
	"log"
	"strings"
	"time"
)

// Kinds of a logged transfer.
const (
	KindFile      = "file"
	KindClipboard = "clipboard" // an image or formatted text, which travels as a file
	KindText      = "text"
)

// clipboardBundle is the file name that every client uses for clipboard content.
const clipboardBundle = "sendcopy-clipboard.scclip"

// Party is one side of a transfer, with the name that it had at that time.
type Party struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
}

// short limits the texts of a row. A device can give any name to a device that
// it knows, and the log must stay small.
func (p Party) short() Party {
	limit := func(text string, most int) string {
		if len(text) > most {
			text = strings.ToValidUTF8(text[:most], "")
		}
		return text
	}
	return Party{ID: p.ID, Name: limit(p.Name, 255), Platform: limit(p.Platform, 64)}
}

// LoggedTransfer moved one item from one device to one other device. It never
// holds a file name, a digest, a text or a pairing code. Times are Unix
// milliseconds.
type LoggedTransfer struct {
	ID        int64  `json:"id"`
	Kind      string `json:"kind"`
	Route     string `json:"route"`
	Transport string `json:"transport"` // relay, lan or mixed, empty when nothing moved
	Outcome   string `json:"outcome"`   // the last phase
	GroupID   int64  `json:"groupId"`   // 0 without a group
	Sender    Party  `json:"sender"`
	Receiver  Party  `json:"receiver"`
	Size      int64  `json:"size"`
	Moved     int64  `json:"moved"` // bytes that the receiver confirmed
	StartedAt int64  `json:"startedAt"`
	EndedAt   int64  `json:"endedAt"` // 0 while it is open
}

const logColumns = `kind,route,transport,outcome,group_id,sender_id,sender_name,sender_platform,
	receiver_id,receiver_name,receiver_platform,size,moved,started_at,ended_at`

func (d *DB) createTransferLogSchema() error {
	_, err := d.db.Exec(`
	CREATE TABLE IF NOT EXISTS transfer_log (
	  id INTEGER PRIMARY KEY AUTOINCREMENT,
	  kind TEXT NOT NULL,
	  route TEXT NOT NULL,
	  transport TEXT NOT NULL,
	  outcome TEXT NOT NULL,
	  group_id INTEGER NOT NULL,
	  sender_id TEXT NOT NULL,
	  sender_name TEXT NOT NULL,
	  sender_platform TEXT NOT NULL,
	  receiver_id TEXT NOT NULL,
	  receiver_name TEXT NOT NULL,
	  receiver_platform TEXT NOT NULL,
	  size INTEGER NOT NULL,
	  moved INTEGER NOT NULL,
	  started_at INTEGER NOT NULL,
	  ended_at INTEGER NOT NULL
	);
	CREATE INDEX IF NOT EXISTS idx_transfer_log_ended ON transfer_log(ended_at);
	`)
	return err
}

// EnableTransferLog starts the log. Without it the relay remembers no transfer
// for longer than its receipt.
func (d *DB) EnableTransferLog() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.logsTransfers = true
}

// partyLocked finds the current name of a device. A device without a group is
// known only to the devices that met it.
func (d *DB) partyLocked(id string) (Party, error) {
	if p, left := d.departed[id]; left {
		return p, nil
	}
	p := Party{ID: id}
	err := d.db.QueryRow(`SELECT device_name, platform FROM devices WHERE device_id=?1
		UNION ALL SELECT known_device_name, known_device_platform FROM known_devices WHERE known_device_id=?1
		UNION ALL SELECT contact_name, contact_platform FROM device_contacts WHERE contact_id=?1
		LIMIT 1`, id).Scan(&p.Name, &p.Platform)
	if errors.Is(err, sql.ErrNoRows) {
		return p, nil
	}
	return p, err
}

// logTransferLocked adds a finished transfer. The log is only for statistics,
// so a problem with it never stops a transfer.
func (d *DB) logTransferLocked(t LoggedTransfer) {
	if !d.logsTransfers {
		return
	}
	sender, err := d.partyLocked(t.Sender.ID)
	if err == nil {
		t.Receiver, err = d.partyLocked(t.Receiver.ID)
	}
	if err == nil {
		if sender.Name == "" {
			sender.Name = t.Sender.Name
		}
		sender, t.Receiver = sender.short(), t.Receiver.short()
		_, err = d.db.Exec("INSERT INTO transfer_log ("+logColumns+") VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
			t.Kind, t.Route, t.Transport, t.Outcome, t.GroupID, sender.ID, sender.Name, sender.Platform,
			t.Receiver.ID, t.Receiver.Name, t.Receiver.Platform, t.Size, t.Moved, t.StartedAt, t.EndedAt)
	}
	if err != nil {
		log.Printf("[DB] Cannot log a transfer: %v", err)
	}
}

// describe turns a file transfer into its form for the log.
func (t *ResumableTransfer) describe() LoggedTransfer {
	kind, moved, transport := KindFile, t.Confirmed(), "mixed"
	if t.FileName == clipboardBundle {
		kind = KindClipboard
	}
	switch {
	case moved == 0:
		transport = ""
	case t.Direct == 0:
		transport = "relay"
	case t.Direct == moved:
		transport = "lan"
	}
	return LoggedTransfer{Kind: kind, Route: t.Route, Transport: transport, Outcome: t.Phase, GroupID: t.GroupID,
		Sender: Party{ID: t.SenderID, Name: t.SenderName}, Receiver: Party{ID: t.ReceiverID},
		Size: t.Size, Moved: moved, StartedAt: t.CreatedAt}
}

func (d *DB) logFileLocked(t ResumableTransfer, outcome string) {
	t.Phase = outcome
	entry := t.describe()
	entry.EndedAt = time.Now().UnixMilli()
	d.logTransferLocked(entry)
}

// LogText logs a text that the relay passed on, or that a receiver refused. A
// text to several devices is one transfer for each of them.
func (d *DB) LogText(route, outcome, sender string, receivers []string, size int, started time.Time) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.logTextLocked(route, outcome, sender, receivers, size, started)
}

func (d *DB) logTextLocked(route, outcome, sender string, receivers []string, size int, started time.Time) {
	if !d.logsTransfers || len(receivers) == 0 {
		return
	}
	entry := LoggedTransfer{Kind: KindText, Route: route, Outcome: outcome, Sender: Party{ID: sender},
		Size: int64(size), StartedAt: started.UnixMilli(), EndedAt: time.Now().UnixMilli()}
	if outcome == PhaseCompleted {
		entry.Transport, entry.Moved = "relay", entry.Size
	}
	if route == "paired" {
		if err := d.db.QueryRow("SELECT group_id FROM devices WHERE device_id=?", sender).Scan(&entry.GroupID); err != nil {
			log.Printf("[DB] Cannot log a text: %v", err)
			return
		}
	}
	for _, receiver := range receivers {
		entry.Receiver = Party{ID: receiver}
		d.logTransferLocked(entry)
	}
}

// CleanupTransferLog forgets old transfers. The limit of rows protects the disk
// from a client that floods the relay. Above it the busiest sender loses its
// oldest rows, so that a flood does not push out the transfers of the others.
func (d *DB) CleanupTransferLog(before time.Time, rows int64) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if _, err := d.db.Exec("DELETE FROM transfer_log WHERE ended_at<?", before.UnixMilli()); err != nil {
		return err
	}
	var count int64
	if err := d.db.QueryRow("SELECT COUNT(*) FROM transfer_log").Scan(&count); err != nil || count <= rows {
		return err
	}
	_, err := d.db.Exec(`DELETE FROM transfer_log WHERE id IN (SELECT id FROM transfer_log WHERE sender_id=
		(SELECT sender_id FROM transfer_log GROUP BY sender_id ORDER BY COUNT(*) DESC LIMIT 1) ORDER BY id LIMIT ?)`, count-rows)
	return err
}

// LogFilter selects transfers of the log. Empty fields select everything.
type LogFilter struct {
	Kind, Route, Transport, Outcome, Device string
	Group, Since, Before                    int64 // Before is an ID, for the next page
}

func (f LogFilter) where() (string, []any) {
	conditions, args := []string{"1=1"}, []any{}
	add := func(used bool, condition string, values ...any) {
		if used {
			conditions, args = append(conditions, condition), append(args, values...)
		}
	}
	add(f.Kind != "", "kind=?", f.Kind)
	add(f.Route != "", "route=?", f.Route)
	add(f.Transport != "", "transport=?", f.Transport)
	add(f.Outcome != "", "outcome=?", f.Outcome)
	add(f.Device != "", "(sender_id=? OR receiver_id=?)", f.Device, f.Device)
	add(f.Group != 0, "group_id=?", f.Group)
	add(f.Since != 0, "ended_at>=?", f.Since)
	add(f.Before != 0, "id<?", f.Before)
	return strings.Join(conditions, " AND "), args
}

// LoggedTransfers returns one page of the log, newest first.
func (d *DB) LoggedTransfers(f LogFilter, limit int) ([]LoggedTransfer, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	where, args := f.where()
	return query(d, func(rows *sql.Rows, t *LoggedTransfer) error {
		return rows.Scan(&t.ID, &t.Kind, &t.Route, &t.Transport, &t.Outcome, &t.GroupID, &t.Sender.ID, &t.Sender.Name, &t.Sender.Platform,
			&t.Receiver.ID, &t.Receiver.Name, &t.Receiver.Platform, &t.Size, &t.Moved, &t.StartedAt, &t.EndedAt)
	}, "SELECT id,"+logColumns+" FROM transfer_log WHERE "+where+" ORDER BY id DESC LIMIT ?", append(args, limit)...)
}

// query collects all rows, because the only connection is busy until then.
func query[T any](d *DB, scan func(*sql.Rows, *T) error, statement string, args ...any) ([]T, error) {
	rows, err := d.db.Query(statement, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	found := []T{}
	for rows.Next() {
		var item T
		if err := scan(rows, &item); err != nil {
			return nil, err
		}
		found = append(found, item)
	}
	return found, rows.Err()
}
