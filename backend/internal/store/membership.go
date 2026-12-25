package store

import (
	"database/sql"
	"errors"
	"time"
)

// Admission says how a device that knows a group's code may enter the group.
type Admission string

const (
	// AdmissionGranted lets the device in now: it is a member, the group is
	// empty, a member approved the device, or the group is open for new devices.
	AdmissionGranted Admission = "granted"
	// AdmissionNeedsApproval means that a member has to accept the device first.
	AdmissionNeedsApproval Admission = "approval"
)

// JoinRequest is a device that entered a group's code and waits for a member.
type JoinRequest struct {
	DeviceID    string `json:"deviceId"`
	DeviceName  string `json:"deviceName"`
	Platform    string `json:"platform"`
	Fingerprint string `json:"fingerprint"`
	ExpiresAt   string `json:"expiresAt"`
}

// Contact is a device that exchanged a one-time code with another one.
type Contact struct {
	DeviceID    string `json:"deviceId"`
	DeviceName  string `json:"deviceName"`
	Platform    string `json:"platform"`
	Fingerprint string `json:"fingerprint"`
	MetAt       string `json:"metAt"`
}

func (d *DB) createMembershipSchema() error {
	_, err := d.db.Exec(`
  CREATE TABLE IF NOT EXISTS join_requests (
    device_id TEXT PRIMARY KEY,
    group_id INTEGER NOT NULL,
    device_name TEXT NOT NULL,
    platform TEXT NOT NULL,
    fingerprint TEXT NOT NULL,
    approved INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    FOREIGN KEY (group_id) REFERENCES device_groups(id) ON DELETE CASCADE
  );
  CREATE INDEX IF NOT EXISTS idx_join_requests_group ON join_requests(group_id);

  CREATE TABLE IF NOT EXISTS device_contacts (
    device_id TEXT NOT NULL,
    contact_id TEXT NOT NULL,
    contact_name TEXT NOT NULL,
    contact_platform TEXT NOT NULL,
    contact_fingerprint TEXT NOT NULL,
    met_at TEXT NOT NULL,
    PRIMARY KEY (device_id, contact_id)
  );
  CREATE INDEX IF NOT EXISTS idx_device_contacts_contact ON device_contacts(contact_id);
`)
	return err
}

// AdmitDevice decides whether a device may enter the group with its code. A
// device that a member removed always needs a new approval, also while the group
// is open, because the member opened it for another device.
func (d *DB) AdmitDevice(code, deviceID string) (Admission, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := isoNow()
	var granted bool
	err := d.db.QueryRow(`
		SELECT EXISTS (SELECT 1 FROM devices d WHERE d.group_id = g.id AND d.device_id = ?1)
			OR NOT EXISTS (SELECT 1 FROM devices d WHERE d.group_id = g.id)
			OR EXISTS (SELECT 1 FROM join_requests j WHERE j.group_id = g.id AND j.device_id = ?1 AND j.approved = 1 AND j.expires_at > ?2)
			OR (COALESCE(g.join_until, '') > ?2
				AND NOT EXISTS (SELECT 1 FROM removed_devices r WHERE r.group_code = g.code AND r.device_id = ?1))
		FROM device_groups g WHERE g.code = ?3`, deviceID, now, code).Scan(&granted)
	if err != nil {
		return AdmissionNeedsApproval, err
	}
	if granted {
		return AdmissionGranted, nil
	}
	return AdmissionNeedsApproval, nil
}

// RequestJoin saves that a device wants to enter a group. A device waits for
// one group at a time. It reports false when the group has too many requests.
func (d *DB) RequestJoin(code string, request JoinRequest, until time.Time, limit int) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec(`
		INSERT INTO join_requests (device_id, group_id, device_name, platform, fingerprint, approved, created_at, expires_at)
		SELECT ?1, g.id, ?2, ?3, ?4, 0, ?5, ?6 FROM device_groups g
		WHERE g.code = ?7 AND (
			SELECT COUNT(*) FROM join_requests j WHERE j.group_id = g.id AND j.device_id != ?1 AND j.expires_at > ?5
		) < ?8
		ON CONFLICT(device_id) DO UPDATE SET group_id = excluded.group_id, device_name = excluded.device_name,
			platform = excluded.platform, fingerprint = excluded.fingerprint, approved = 0,
			created_at = excluded.created_at, expires_at = excluded.expires_at
	`, request.DeviceID, request.DeviceName, request.Platform, request.Fingerprint, isoNow(), formatISO(until), code, limit)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}

// JoinRequests lists the devices that wait for an answer of this group.
func (d *DB) JoinRequests(code string) ([]JoinRequest, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	rows, err := d.db.Query(`
		SELECT j.device_id, j.device_name, j.platform, j.fingerprint, j.expires_at
		FROM join_requests j JOIN device_groups g ON g.id = j.group_id
		WHERE g.code = ? AND j.approved = 0 AND j.expires_at > ? ORDER BY j.created_at`, code, isoNow())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	requests := []JoinRequest{}
	for rows.Next() {
		var r JoinRequest
		if err := rows.Scan(&r.DeviceID, &r.DeviceName, &r.Platform, &r.Fingerprint, &r.ExpiresAt); err != nil {
			return nil, err
		}
		requests = append(requests, r)
	}
	return requests, rows.Err()
}

// OpenApprovals counts the devices that a member accepted and that have not
// entered the group yet. Each of them needs a place.
func (d *DB) OpenApprovals(code string) (int, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var count int
	err := d.db.QueryRow(`
		SELECT COUNT(*) FROM join_requests j JOIN device_groups g ON g.id = j.group_id
		WHERE g.code = ? AND j.approved = 1 AND j.expires_at > ?`, code, isoNow()).Scan(&count)
	return count, err
}

// AnswerJoin approves or declines a waiting device. It reports false when the
// device no longer waits, for example because another member was faster.
func (d *DB) AnswerJoin(code, deviceID string, accept bool, until time.Time) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	const waiting = `device_id = ? AND approved = 0 AND expires_at > ? AND group_id = (SELECT id FROM device_groups WHERE code = ?)`
	var res sql.Result
	var err error
	if accept {
		res, err = d.db.Exec(`UPDATE join_requests SET approved = 1, expires_at = ? WHERE `+waiting, formatISO(until), deviceID, isoNow(), code)
	} else {
		res, err = d.db.Exec(`DELETE FROM join_requests WHERE `+waiting, deviceID, isoNow(), code)
	}
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}

// JoinState tells a device what became of its request: "pending", "approved",
// or "none" after a refusal or when the time is over.
func (d *DB) JoinState(code, deviceID string) (string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var approved bool
	err := d.db.QueryRow(`
		SELECT j.approved FROM join_requests j JOIN device_groups g ON g.id = j.group_id
		WHERE j.device_id = ? AND g.code = ? AND j.expires_at > ?`, deviceID, code, isoNow()).Scan(&approved)
	if errors.Is(err, sql.ErrNoRows) {
		return "none", nil
	}
	if err != nil {
		return "", err
	}
	if approved {
		return "approved", nil
	}
	return "pending", nil
}

// EndJoin deletes the request of a device and returns the code of its group,
// or "" when there was none.
func (d *DB) EndJoin(deviceID string) (string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var code string
	err := d.db.QueryRow(`SELECT g.code FROM join_requests j JOIN device_groups g ON g.id = j.group_id WHERE j.device_id = ?`, deviceID).Scan(&code)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	if err != nil {
		return "", err
	}
	_, err = d.db.Exec(`DELETE FROM join_requests WHERE device_id = ?`, deviceID)
	return code, err
}

// ForgetRemoval ends the memory of a removal after the device was let in again.
func (d *DB) ForgetRemoval(deviceID, code string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, err := d.db.Exec(`DELETE FROM removed_devices WHERE device_id = ? AND group_code = ?`, deviceID, code)
	return err
}

// CleanupMembership deletes requests and contacts whose time is over.
func (d *DB) CleanupMembership(contactsBefore time.Time) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if _, err := d.db.Exec(`DELETE FROM join_requests WHERE expires_at <= ?`, isoNow()); err != nil {
		return err
	}
	_, err := d.db.Exec(`DELETE FROM device_contacts WHERE met_at < ?`, formatISO(contactsBefore))
	return err
}

// RecordContact remembers for both devices that they exchanged a one-time code.
func (d *DB) RecordContact(a, b Contact) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := isoNow()
	for _, pair := range [][2]Contact{{a, b}, {b, a}} {
		owner, met := pair[0], pair[1]
		if _, err := d.db.Exec(`
			INSERT INTO device_contacts (device_id, contact_id, contact_name, contact_platform, contact_fingerprint, met_at)
			VALUES (?, ?, ?, ?, ?, ?)
			ON CONFLICT(device_id, contact_id) DO UPDATE SET contact_name = excluded.contact_name,
				contact_platform = excluded.contact_platform, contact_fingerprint = excluded.contact_fingerprint, met_at = excluded.met_at
		`, owner.DeviceID, met.DeviceID, met.DeviceName, met.Platform, met.Fingerprint, now); err != nil {
			return err
		}
	}
	return nil
}

// HasContact reports whether the two devices exchanged a one-time code.
func (d *DB) HasContact(a, b string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var found bool
	err := d.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM device_contacts WHERE device_id = ? AND contact_id = ?)`, a, b).Scan(&found)
	return found, err
}

// ForgetContact deletes the contact on both sides, so that only a new one-time
// code can bring the devices together again.
func (d *DB) ForgetContact(a, b string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, err := d.db.Exec(`DELETE FROM device_contacts WHERE (device_id = ?1 AND contact_id = ?2) OR (device_id = ?2 AND contact_id = ?1)`, a, b)
	return err
}

// UnsavedContacts lists the contacts that a device can still save as known
// devices, newest first. Devices of its own group are not among them.
func (d *DB) UnsavedContacts(deviceID string) ([]Contact, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	rows, err := d.db.Query(`
		SELECT c.contact_id, c.contact_name, c.contact_platform, c.contact_fingerprint, c.met_at
		FROM device_contacts c
		WHERE c.device_id = ?1
			AND NOT EXISTS (SELECT 1 FROM known_devices k WHERE k.owner_device_id = ?1 AND k.known_device_id = c.contact_id)
			AND NOT EXISTS (SELECT 1 FROM devices m JOIN devices o ON o.group_id = m.group_id WHERE m.device_id = ?1 AND o.device_id = c.contact_id)
		ORDER BY c.met_at DESC LIMIT 20`, deviceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	contacts := []Contact{}
	for rows.Next() {
		var c Contact
		if err := rows.Scan(&c.DeviceID, &c.DeviceName, &c.Platform, &c.Fingerprint, &c.MetAt); err != nil {
			return nil, err
		}
		contacts = append(contacts, c)
	}
	return contacts, rows.Err()
}

// RenameDevice applies the current name of a device everywhere that other
// devices see it. It reports whether anything changed.
func (d *DB) RenameDevice(deviceID, name, platform string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	changed := false
	for _, statement := range []string{
		`UPDATE devices SET device_name = ?1, platform = ?2 WHERE device_id = ?3 AND (device_name != ?1 OR platform != ?2)`,
		`UPDATE known_devices SET known_device_name = ?1, known_device_platform = ?2 WHERE known_device_id = ?3 AND (known_device_name != ?1 OR known_device_platform != ?2)`,
		`UPDATE device_contacts SET contact_name = ?1, contact_platform = ?2 WHERE contact_id = ?3 AND (contact_name != ?1 OR contact_platform != ?2)`,
		`UPDATE join_requests SET device_name = ?1, platform = ?2 WHERE device_id = ?3 AND (device_name != ?1 OR platform != ?2)`,
	} {
		res, err := d.db.Exec(statement, name, platform, deviceID)
		if err != nil {
			return changed, err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			changed = true
		}
	}
	return changed, nil
}

// MutualOwners lists the devices that saved this device and that it saved too.
// Only they may see whether it is online.
func (d *DB) MutualOwners(deviceID string) ([]string, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	rows, err := d.db.Query(`
		SELECT k.owner_device_id FROM known_devices k
		WHERE k.known_device_id = ?1
			AND EXISTS (SELECT 1 FROM known_devices r WHERE r.owner_device_id = ?1 AND r.known_device_id = k.owner_device_id)`, deviceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	owners := []string{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		owners = append(owners, id)
	}
	return owners, rows.Err()
}
