package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"slices"
	"time"

	"sendcopy-backend/internal/e2e"
)

// Peer is a device that another one may see and send to, with its card.
type Peer struct {
	DeviceID string
	Card     []byte
}

// SaveCard keeps the newest card of a device that signed in.
func (d *DB) SaveCard(card *e2e.Card) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, err := d.db.Exec(`
		INSERT INTO identities (device_id, card, version, name, platform, seen_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
		ON CONFLICT(device_id) DO UPDATE SET seen_at = excluded.seen_at,
			card = CASE WHEN excluded.version > version THEN excluded.card ELSE card END,
			name = CASE WHEN excluded.version > version THEN excluded.name ELSE name END,
			platform = CASE WHEN excluded.version > version THEN excluded.platform ELSE platform END,
			version = MAX(version, excluded.version)`,
		card.Key.DeviceID(), card.Bytes, int64(min(card.Version, 1<<62)), card.Name, card.Platform, nowMs())
	return err
}

// Two devices are related if both take part in the same group, if the second one
// allows the first one to send, or while a claimed one-time code connects them.
const (
	groupMates = `SELECT b.device_id FROM devices a JOIN devices b ON a.group_id = b.group_id
		WHERE a.device_id = ?1 AND b.device_id != ?1 AND a.active = 1 AND b.active = 1`
	codePartners = `SELECT CASE creator_id WHEN ?1 THEN claimer_id ELSE creator_id END FROM one_time_codes
		WHERE status = 'claimed' AND expires_at > ?2 AND (creator_id = ?1 OR claimer_id = ?1)`
)

// Peers lists the devices that this one may send to. Among those that allow it
// without a group, only the ones that it asks for count. Otherwise strangers
// could fill the list of a device by allowing it.
func (d *DB) Peers(deviceID string, asked []string) ([]Peer, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	names, err := json.Marshal(asked)
	if err != nil {
		return nil, err
	}
	return query(d, func(rows *sql.Rows, p *Peer) error { return rows.Scan(&p.DeviceID, &p.Card) },
		`SELECT device_id, card FROM identities WHERE device_id IN (`+groupMates+` UNION `+codePartners+`
		UNION SELECT owner_id FROM allowed_senders WHERE sender_id = ?1 AND owner_id IN (SELECT value FROM json_each(?3)))`, deviceID, nowMs(), string(names))
}

// Companions lists the other devices of the group and of a one-time code.
func (d *DB) Companions(deviceID string) ([]string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return query(d, scanOne[string], groupMates+` UNION `+codePartners, deviceID, nowMs())
}

// AllowedSenders lists the devices that an owner accepts without a group.
func (d *DB) AllowedSenders(owner string) ([]string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return query(d, scanOne[string], sendersTo, owner)
}

const sendersTo = `SELECT sender_id FROM allowed_senders WHERE owner_id = ?1`

// GroupMates lists the other devices of the group of a device.
func (d *DB) GroupMates(deviceID string) ([]string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return query(d, scanOne[string], groupMates, deviceID)
}

// Route tells how a message may go from one device to another one: "paired",
// "known", "one-time" or "" for not at all.
func (d *DB) Route(sender, receiver string) (string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if sender == receiver {
		return "", nil
	}
	var route string
	err := d.db.QueryRow(`SELECT CASE
		WHEN EXISTS (SELECT 1 FROM devices a JOIN devices b ON a.group_id = b.group_id
			WHERE a.device_id = ?1 AND b.device_id = ?2 AND a.active = 1 AND b.active = 1) THEN 'paired'
		WHEN EXISTS (SELECT 1 FROM allowed_senders WHERE owner_id = ?2 AND sender_id = ?1) THEN 'known'
		WHEN EXISTS (SELECT 1 FROM one_time_codes WHERE status = 'claimed' AND expires_at > ?3
			AND ((creator_id = ?1 AND claimer_id = ?2) OR (creator_id = ?2 AND claimer_id = ?1))) THEN 'one-time'
		ELSE '' END`, sender, receiver, nowMs()).Scan(&route)
	return route, err
}

// SetAllowedSenders replaces the list of the devices that may send to an owner
// and returns those that were added or removed. An entry that stays keeps its
// ID, which open transfers name.
func (d *DB) SetAllowedSenders(owner string, senders []string) (changed []string, err error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	err = d.inTx(func(tx *sql.Tx) error {
		before, err := collect(tx.Query, scanOne[string], sendersTo, owner)
		if err != nil {
			return err
		}
		for _, sender := range before {
			if !slices.Contains(senders, sender) {
				changed = append(changed, sender)
				if _, err := tx.Exec("DELETE FROM allowed_senders WHERE owner_id = ? AND sender_id = ?", owner, sender); err != nil {
					return err
				}
			}
		}
		for _, sender := range senders {
			if sender != owner && !slices.Contains(before, sender) && !slices.Contains(changed, sender) {
				changed = append(changed, sender)
				if _, err := tx.Exec("INSERT INTO allowed_senders (owner_id, sender_id) VALUES (?, ?)", owner, sender); err != nil {
					return err
				}
			}
		}
		return nil
	})
	return changed, err
}

// ForgetDevices deletes devices that nobody has seen since the given time, with
// their lists of allowed senders and the groups that have no other device. If
// such a device comes back, it brings its group with it.
func (d *DB) ForgetDevices(before time.Time) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.inTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM identities WHERE seen_at < ?", before.UnixMilli()); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM allowed_senders WHERE owner_id NOT IN (SELECT device_id FROM identities)"); err != nil {
			return err
		}
		// The log of an empty group stays as long, because a removed device may
		// come back with an older version of it.
		_, err := tx.Exec(`DELETE FROM device_groups WHERE changed_at < ? AND id NOT IN
			(SELECT m.group_id FROM devices m JOIN identities i ON i.device_id = m.device_id)`, before.UnixMilli())
		return err
	})
}

// partyLocked finds the current name of a device.
func (d *DB) partyLocked(id string) (Party, error) {
	p := Party{ID: id}
	err := d.db.QueryRow("SELECT name, platform FROM identities WHERE device_id = ?", id).Scan(&p.Name, &p.Platform)
	if errors.Is(err, sql.ErrNoRows) {
		return p, nil
	}
	return p, err
}
