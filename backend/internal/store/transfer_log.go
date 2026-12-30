package store

import (
	"database/sql"
	"log"
	"strings"
	"time"
)

// Kinds of a logged transfer.
const (
	// An image from the clipboard looks like any other file to the relay.
	KindFile = "file"
	KindText = "text"
)

// Party is one side of a transfer, with the name that it had at that time.
type Party struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Platform string `json:"platform"`
}

// LoggedTransfer moved one item from one device to one other device. It never
// holds a file name, a text or the words of a group. Times are Unix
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

// EnableTransferLog starts the log. Without it the relay remembers no transfer
// for longer than its receipt.
func (d *DB) EnableTransferLog() {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.logsTransfers = true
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
	moved, transport := t.Confirmed(), "mixed"
	switch {
	case moved == 0:
		transport = ""
	case t.Direct == 0:
		transport = "relay"
	case t.Direct == moved:
		transport = "lan"
	}
	return LoggedTransfer{Kind: KindFile, Route: t.Route, Transport: transport, Outcome: t.Phase, GroupID: t.GroupID,
		Sender: Party{ID: t.SenderID}, Receiver: Party{ID: t.ReceiverID},
		Size: t.Size, Moved: moved, StartedAt: t.CreatedAt}
}

func (d *DB) logFileLocked(t ResumableTransfer, outcome string) {
	t.Phase = outcome
	entry := t.describe()
	entry.EndedAt = time.Now().UnixMilli()
	d.logTransferLocked(entry)
}

// LogText logs a text that the relay passed on, with its size after encryption.
// A text to several devices is one transfer for each of them.
func (d *DB) LogText(route, sender, receiver string, size int) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.logsTransfers {
		return
	}
	entry := LoggedTransfer{Kind: KindText, Route: route, Transport: "relay", Outcome: PhaseCompleted, Sender: Party{ID: sender},
		Receiver: Party{ID: receiver}, Size: int64(size), Moved: int64(size), StartedAt: nowMs(), EndedAt: nowMs()}
	if route == "paired" {
		if err := d.db.QueryRow("SELECT a.group_id FROM devices a JOIN devices b ON a.group_id=b.group_id WHERE a.device_id=? AND b.device_id=? ORDER BY a.id DESC", sender, receiver).Scan(&entry.GroupID); err != nil {
			log.Printf("[DB] Cannot log a text: %v", err)
			return
		}
	}
	d.logTransferLocked(entry)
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
