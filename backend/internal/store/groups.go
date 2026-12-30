package store

import (
	"bytes"
	"database/sql"
	"errors"
	"fmt"
	"log"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/e2e"
	"sendcopy-backend/internal/pairing"
	"sendcopy-backend/internal/redact"
)

// Group is a group of devices. The hash of its first record names it, and its
// words let a new device find it.
type Group struct {
	ID   int64
	Hash e2e.Hash
	Code string
}

// GroupPage is a part of a member log.
type GroupPage struct {
	Group
	Records [][]byte
	// Length is how many records the reader may see in total.
	Length uint64
	// IsMember is false for a device that was removed or has left.
	IsMember bool
	Joined   *Joined
}

func (d *DB) groupLocked(where string, value any) (*Group, error) {
	g, hash := Group{}, []byte{}
	err := d.db.QueryRow("SELECT id, hash, code FROM device_groups WHERE "+where, value).Scan(&g.ID, &hash, &g.Code)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	copy(g.Hash[:], hash)
	return &g, err
}

// GroupByCode finds a group by its words.
func (d *DB) GroupByCode(code string) (*Group, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.groupLocked("code = ?", code)
}

// GroupMembers lists the devices that take part in a group now.
func (d *DB) GroupMembers(id int64) ([]string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return query(d, scanOne[string], "SELECT device_id FROM devices WHERE group_id = ? AND active = 1 ORDER BY id", id)
}

// Joined says that a device takes part in a group only since now. Left has the
// devices of the group in which it took part before.
type Joined struct{ Left []string }

// activate makes a group the one that a device takes part in, if the device is
// a member of it. It returns nil if nothing has changed.
func (d *DB) activate(group int64, device string) (*Joined, error) {
	var isOld bool
	const changes = "WHERE device_id = ?2 AND active != (group_id = ?1)"
	if err := d.db.QueryRow("SELECT NOT EXISTS (SELECT 1 FROM devices "+changes+")", group, device).Scan(&isOld); err != nil || isOld {
		return nil, err
	}
	left, err := query(d, scanOne[string], groupMates, device)
	if err != nil {
		return nil, err
	}
	_, err = d.db.Exec("UPDATE devices SET active = (group_id = ?1) "+changes, group, device)
	return &Joined{Left: left}, err
}

func (d *DB) recordsLocked(id int64) ([][]byte, error) {
	return query(d, scanOne[[]byte], "SELECT record FROM group_records WHERE group_id = ? ORDER BY position", id)
}

// ReadGroup gives a device the records of its group from a position on. A
// device that is no member any more sees them up to its removal, so that it
// learns about it. Nil means that the device never was in such a group. By
// reading it the device takes part in this group and in no other one.
func (d *DB) ReadGroup(hash e2e.Hash, reader e2e.Key, from uint64) (*GroupPage, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	group, err := d.groupLocked("hash = ?", hash[:])
	if err != nil || group == nil {
		return nil, err
	}
	records, err := d.recordsLocked(group.ID)
	if err != nil {
		return nil, err
	}
	page := GroupPage{Group: *group}
	var members e2e.Log
	for i, record := range records {
		r, err := e2e.OpenRecord(record, true)
		if err != nil || members.Append(r) != nil {
			return nil, fmt.Errorf("group %d has a broken record %d", group.ID, i)
		}
		if isMember := members.Has(reader); isMember || page.IsMember {
			page.Length, page.IsMember = uint64(i+1), isMember
		}
	}
	if page.Length == 0 {
		return nil, nil
	}
	if page.IsMember {
		if page.Joined, err = d.activate(group.ID, reader.DeviceID()); err != nil {
			return nil, err
		}
	}
	first := min(from, page.Length)
	page.Records = records[first:min(first+config.GroupPageRecords, page.Length)]
	return &page, nil
}

// AppendResult tells what became of an upload.
type AppendResult struct {
	Group
	// Added is how many of the records are new.
	Added int
	// IsMember says whether the uploader is in the group now.
	IsMember bool
	Joined   *Joined
}

// AppendRecords adds records to a log, which begins with the first one. It
// checks every rule and signature. Records that are there already are fine, so
// a device can repeat the command after a lost answer. Only a member can make a
// group. mayAdd limits the additions to a group, and with 0 new groups. With ErrTooManyAdds the records before
// the refused one are stored.
func (d *DB) AppendRecords(hash e2e.Hash, uploader e2e.Key, from uint64, added [][]byte, mayAdd func(group int64) bool) (*AppendResult, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	group, err := d.groupLocked("hash = ?", hash[:])
	if err != nil {
		return nil, err
	}
	var stored [][]byte
	if group != nil {
		if stored, err = d.recordsLocked(group.ID); err != nil {
			return nil, err
		}
	}
	var members e2e.Log
	for _, b := range stored {
		r, err := e2e.OpenRecord(b, true)
		if err == nil {
			err = members.Append(r)
		}
		if err != nil {
			return nil, fmt.Errorf("the stored log is broken: %w", err)
		}
	}
	if from > members.Length || len(added) == 0 {
		return nil, e2e.ErrConflict
	}
	isNew, hasLost := group == nil, false
	result := AppendResult{}
	var stopped error
	err = d.inTx(func(tx *sql.Tx) error {
		for i, b := range added {
			position := from + uint64(i)
			if position < uint64(len(stored)) {
				if !bytes.Equal(stored[position], b) {
					return e2e.ErrConflict
				}
				continue
			}
			r, err := e2e.OpenRecord(b, false)
			if err != nil {
				return err
			}
			before, next := members.Members(), members
			if err := next.Append(r); err != nil {
				return err
			}
			// The first upload of a group can be the history of a longer one.
			if !isNew && r.Action == "add" && !mayAdd(group.ID) {
				stopped = ErrTooManyAdds
				break
			}
			members = next
			hasLost = hasLost || len(members.Members()) < len(before)
			if group == nil {
				if !mayAdd(0) {
					return ErrTooManyAdds
				}
				if group, err = createGroup(tx, hash, members.Group); err != nil {
					return err
				}
			}
			if _, err := tx.Exec("INSERT INTO group_records (group_id, position, record) VALUES (?, ?, ?)", group.ID, position, b); err != nil {
				return err
			}
			if err := updateMembers(tx, group.ID, before, members); err != nil {
				return err
			}
			result.Added++
		}
		if isNew && !members.Has(uploader) {
			return e2e.ErrRule
		}
		if result.Added == 0 {
			return nil
		}
		// Who left knows the words, so they find the group no longer.
		if hasLost && !isNew {
			if group.Code, err = newWords(tx, group.ID); err != nil {
				return err
			}
		}
		_, err := tx.Exec("UPDATE device_groups SET changed_at = ? WHERE id = ?", nowMs(), group.ID)
		return err
	})
	if err != nil {
		return nil, err
	}
	result.Group, result.IsMember = *group, members.Has(uploader)
	if result.IsMember {
		if result.Joined, err = d.activate(group.ID, uploader.DeviceID()); err != nil {
			return nil, err
		}
	}
	return &result, stopped
}

// ErrTooManyAdds means that a device adds others too fast.
var ErrTooManyAdds = errors.New("too many devices were added")

func createGroup(tx *sql.Tx, asked, hash e2e.Hash) (*Group, error) {
	if asked != hash {
		return nil, e2e.ErrRule
	}
	res, err := tx.Exec("INSERT INTO device_groups (hash, code, created_at, changed_at) VALUES (?1, hex(?1), ?2, ?2)", hash[:], nowMs())
	if err != nil {
		return nil, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return nil, err
	}
	code, err := newWords(tx, id)
	log.Printf("[DB] Created group: %s", redact.Code(code))
	return &Group{ID: id, Hash: hash, Code: code}, err
}

// newWords gives a group four words that no other group has.
func newWords(tx *sql.Tx, group int64) (string, error) {
	for range config.MaxCodeGenerationAttempts {
		code, err := pairing.GeneratePairingCode()
		if err != nil {
			return "", err
		}
		res, err := tx.Exec("UPDATE OR IGNORE device_groups SET code = ? WHERE id = ?", code, group)
		if err != nil {
			return "", err
		}
		if n, _ := res.RowsAffected(); n == 1 {
			return code, nil
		}
	}
	return "", errors.New("no free words for a group")
}

func updateMembers(tx *sql.Tx, group int64, before []e2e.Key, after e2e.Log) error {
	known := map[e2e.Key]bool{}
	for _, key := range before {
		known[key] = true
		if !after.Has(key) {
			if _, err := tx.Exec("DELETE FROM devices WHERE group_id = ? AND device_id = ?", group, key.DeviceID()); err != nil {
				return err
			}
		}
	}
	for _, key := range after.Members() {
		if !known[key] {
			if _, err := tx.Exec("INSERT INTO devices (group_id, device_id, paired_at) VALUES (?, ?, ?)", group, key.DeviceID(), nowMs()); err != nil {
				return err
			}
		}
	}
	return nil
}

// MembersOf lists the devices that take part in a group, by its hash.
func (d *DB) MembersOf(hash e2e.Hash) ([]string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return query(d, scanOne[string], "SELECT device_id FROM devices WHERE active = 1 AND group_id = (SELECT id FROM device_groups WHERE hash = ?) ORDER BY id", hash[:])
}
