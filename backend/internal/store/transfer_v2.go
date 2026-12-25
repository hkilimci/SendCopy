package store

import (
	"database/sql"
	"errors"
	"strings"
	"time"

	"sendcopy-backend/internal/config"
)

// Transfer phases. Offered and accepted transfers are open; the others are
// terminal receipts that both participants may still read for a while.
const (
	PhaseOffered   = "offered"
	PhaseAccepted  = "accepted"
	PhaseCompleted = "completed"
	PhaseCancelled = "cancelled"
	PhaseRejected  = "rejected"
	PhaseExpired   = "expired"
)

// ResumableTransfer stores metadata and receiver-acknowledged progress only.
// File contents are never persisted by the relay.
type ResumableTransfer struct {
	ID, SenderID, ReceiverID, SenderName, FileName, SHA256 string
	GroupID, SenderMembershipID, ReceiverMembershipID      int64
	Size, NextChunk, CreatedAt, ExpiresAt                  int64
	Phase, Route, Transport                                string
	AuthorizationID                                        int64
	// Admitted transfers may use the relay for the whole rest of the file.
	Admitted bool
	// Direct is how many of the confirmed bytes did not use the relay.
	Direct int64
}

// Confirmed is how many bytes the receiver has saved.
func (t *ResumableTransfer) Confirmed() int64 { return min(t.Size, t.NextChunk*config.ChunkSize) }

// Open reports whether the transfer can still make progress.
func (t *ResumableTransfer) Open() bool {
	return t.Phase == PhaseOffered || t.Phase == PhaseAccepted
}

// OfferResult explains why an offer was not stored.
type OfferResult string

const (
	OfferCreated      OfferResult = ""
	OfferSenderBusy   OfferResult = "sender_busy"
	OfferReceiverBusy OfferResult = "receiver_busy"
	OfferNoCapacity   OfferResult = "capacity"
	OfferClaimInvalid OfferResult = "claim_unavailable"
)

const resumableColumns = "id,sender_id,receiver_id,sender_name,file_name,sha256,group_id,sender_membership_id,receiver_membership_id,file_size,next_chunk,created_at,expires_at,phase,route,transport,authorization_id,admitted,direct_bytes"

func (d *DB) createResumableSchema() error {
	// Transfers are short-lived. A table from another protocol version is
	// dropped rather than migrated.
	rows, err := d.db.Query("SELECT name FROM pragma_table_info('resumable_transfers') ORDER BY cid")
	if err != nil {
		return err
	}
	var existing []string
	for rows.Next() {
		var name string
		if err := rows.Scan(&name); err != nil {
			rows.Close()
			return err
		}
		existing = append(existing, name)
	}
	err = rows.Err()
	rows.Close()
	if err != nil {
		return err
	}
	// An update of the relay must not end the open transfers.
	if strings.Join(existing, ",")+",direct_bytes" == resumableColumns {
		if _, err := d.db.Exec("ALTER TABLE resumable_transfers ADD COLUMN direct_bytes INTEGER NOT NULL DEFAULT 0"); err != nil {
			return err
		}
		existing = append(existing, "direct_bytes")
	}
	if len(existing) > 0 && strings.Join(existing, ",") != resumableColumns {
		if _, err := d.db.Exec("DROP TABLE resumable_transfers"); err != nil {
			return err
		}
	}
	_, err = d.db.Exec(`
	CREATE TABLE IF NOT EXISTS resumable_transfers (
	  id TEXT PRIMARY KEY,
	  sender_id TEXT NOT NULL,
	  receiver_id TEXT NOT NULL,
	  sender_name TEXT NOT NULL,
	  file_name TEXT NOT NULL,
	  sha256 TEXT NOT NULL,
	  group_id INTEGER NOT NULL,
	  sender_membership_id INTEGER NOT NULL,
	  receiver_membership_id INTEGER NOT NULL,
	  file_size INTEGER NOT NULL CHECK(file_size > 0),
	  next_chunk INTEGER NOT NULL DEFAULT 0 CHECK(next_chunk >= 0),
	  created_at INTEGER NOT NULL,
	  expires_at INTEGER NOT NULL,
	  phase TEXT NOT NULL CHECK(phase IN ('offered','accepted','completed','cancelled','rejected','expired')),
	  route TEXT NOT NULL,
	  transport TEXT NOT NULL,
	  authorization_id INTEGER NOT NULL,
	  admitted INTEGER NOT NULL DEFAULT 0,
	  direct_bytes INTEGER NOT NULL DEFAULT 0
	);
	CREATE INDEX IF NOT EXISTS idx_resumable_expiry ON resumable_transfers(expires_at);
	CREATE INDEX IF NOT EXISTS idx_resumable_receiver ON resumable_transfers(receiver_id,phase);
	CREATE INDEX IF NOT EXISTS idx_resumable_sender ON resumable_transfers(sender_id,phase);
	`)
	return err
}

type rowScanner interface{ Scan(...any) error }

func scanResumable(row rowScanner) (*ResumableTransfer, error) {
	var t ResumableTransfer
	err := row.Scan(&t.ID, &t.SenderID, &t.ReceiverID, &t.SenderName, &t.FileName, &t.SHA256,
		&t.GroupID, &t.SenderMembershipID, &t.ReceiverMembershipID, &t.Size, &t.NextChunk,
		&t.CreatedAt, &t.ExpiresAt, &t.Phase, &t.Route, &t.Transport, &t.AuthorizationID, &t.Admitted, &t.Direct)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &t, nil
}

func (d *DB) queryResumableLocked(where string, args ...any) ([]ResumableTransfer, error) {
	rows, err := d.db.Query("SELECT "+resumableColumns+" FROM resumable_transfers WHERE "+where, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var found []ResumableTransfer
	for rows.Next() {
		t, err := scanResumable(rows)
		if err != nil {
			return nil, err
		}
		found = append(found, *t)
	}
	return found, rows.Err()
}

// GetResumableTransfer returns nil for an unknown ID or a receipt whose
// retention ended. An open transfer past its deadline reads as expired, even
// before the periodic sweep records that.
func (d *DB) GetResumableTransfer(id string) (*ResumableTransfer, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	t, err := scanResumable(d.db.QueryRow("SELECT "+resumableColumns+" FROM resumable_transfers WHERE id=?", id))
	if err != nil || t == nil {
		return nil, err
	}
	if t.ExpiresAt <= time.Now().UnixMilli() {
		if !t.Open() {
			return nil, nil
		}
		t.Phase = PhaseExpired
	}
	return t, nil
}

// CreateResumableTransfer is atomic with respect to all other store
// operations; existing IDs are handled by the caller. Waiting offers never
// block other transfers of the same devices: each side only has a cap.
func (d *DB) CreateResumableTransfer(t ResumableTransfer) (OfferResult, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := time.Now().UnixMilli()
	count := func(where string, args ...any) (n int, err error) {
		err = d.db.QueryRow("SELECT COUNT(*) FROM resumable_transfers WHERE "+where, args...).Scan(&n)
		return n, err
	}
	const open = "phase IN ('offered','accepted') AND expires_at>?"
	if n, err := count("1=1"); err != nil || n >= config.TransferMaxRows {
		return OfferNoCapacity, err
	}
	if n, err := count(open, now); err != nil || n >= config.TransferMaxOpen {
		return OfferNoCapacity, err
	}
	if n, err := count(open+" AND sender_id=?", now, t.SenderID); err != nil || n >= config.TransferMaxOpenPerSender {
		return OfferSenderBusy, err
	}
	if n, err := count("phase='offered' AND expires_at>? AND receiver_id=?", now, t.ReceiverID); err != nil || n >= config.TransferMaxOffersPerReceiver {
		return OfferReceiverBusy, err
	}
	tx, err := d.db.Begin()
	if err != nil {
		return OfferNoCapacity, err
	}
	defer tx.Rollback()
	// A claimed one-time code authorizes exactly one transfer ID. Its lifetime
	// follows the transfer from here on.
	if t.Route == "one-time" {
		res, err := tx.Exec(`UPDATE one_time_transfer_codes SET expires_at=?
			WHERE id=? AND transfer_type='FILE' AND status='CLAIMED' AND creator_device_id=?
			AND claimed_by_device_id=? AND file_name=? AND file_size=? AND expires_at>?
			AND NOT EXISTS(SELECT 1 FROM resumable_transfers WHERE route='one-time' AND authorization_id=?)`,
			formatISO(time.UnixMilli(t.ExpiresAt)), t.AuthorizationID, t.SenderID, t.ReceiverID, t.FileName, t.Size, isoNow(), t.AuthorizationID)
		if err != nil {
			return OfferClaimInvalid, err
		}
		if n, err := res.RowsAffected(); err != nil || n != 1 {
			return OfferClaimInvalid, err
		}
	}
	if _, err := tx.Exec("INSERT INTO resumable_transfers ("+resumableColumns+") VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
		t.ID, t.SenderID, t.ReceiverID, t.SenderName, t.FileName, t.SHA256,
		t.GroupID, t.SenderMembershipID, t.ReceiverMembershipID, t.Size, t.NextChunk,
		t.CreatedAt, t.ExpiresAt, t.Phase, t.Route, t.Transport, t.AuthorizationID, t.Admitted, t.Direct); err != nil {
		return OfferNoCapacity, err
	}
	return OfferCreated, tx.Commit()
}

// PendingResumableOffers lists the receiver's unanswered offers, oldest first.
func (d *DB) PendingResumableOffers(receiver string) ([]ResumableTransfer, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.queryResumableLocked("receiver_id=? AND phase='offered' AND expires_at>? ORDER BY created_at,rowid", receiver, time.Now().UnixMilli())
}

// UpdateResumableTransfer is a compare-and-swap, so a stale mutation cannot
// overwrite progress. A one-time code is renewed or consumed with its transfer.
func (d *DB) UpdateResumableTransfer(old, next ResumableTransfer) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	tx, err := d.db.Begin()
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	res, err := tx.Exec(`UPDATE resumable_transfers SET phase=?,next_chunk=?,expires_at=?,transport=?,admitted=?,direct_bytes=?
		WHERE id=? AND phase=? AND next_chunk=? AND transport=? AND expires_at>?`,
		next.Phase, next.NextChunk, next.ExpiresAt, next.Transport, next.Admitted, next.Direct,
		old.ID, old.Phase, old.NextChunk, old.Transport, time.Now().UnixMilli())
	if err != nil {
		return false, err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return false, err
	}
	if old.Route == "one-time" && old.Open() {
		status, completed := "CLAIMED", any(nil)
		if next.Phase == PhaseCompleted {
			status, completed = "COMPLETED", isoNow()
		} else if !next.Open() {
			status, completed = "EXPIRED", isoNow()
		}
		res, err := tx.Exec(`UPDATE one_time_transfer_codes SET status=?,completed_at=?,expires_at=?
			WHERE id=? AND status='CLAIMED' AND creator_device_id=? AND claimed_by_device_id=? AND transfer_type='FILE'`,
			status, completed, formatISO(time.UnixMilli(next.ExpiresAt)), old.AuthorizationID, old.SenderID, old.ReceiverID)
		if err != nil {
			return false, err
		}
		if n, err := res.RowsAffected(); err != nil || n != 1 {
			return false, err
		}
	}
	if err := tx.Commit(); err != nil {
		return false, err
	}
	if old.Open() && !next.Open() {
		d.logFileLocked(next, next.Phase)
	}
	return true, nil
}

// A removed membership, known-device record or one-time claim cancels its open
// transfers. A known-device record has no effect inside a group. Explicit
// removal invalidates the original membership generation even if that device
// later joins the same group again.
const revokedResumable = `phase IN ('offered','accepted') AND (
	 (route='paired' AND (
	  NOT EXISTS(SELECT 1 FROM devices WHERE id=sender_membership_id AND group_id=resumable_transfers.group_id AND device_id=sender_id)
	  OR NOT EXISTS(SELECT 1 FROM devices WHERE id=receiver_membership_id AND group_id=resumable_transfers.group_id AND device_id=receiver_id)
	 ))
	 OR (route='known' AND NOT EXISTS(SELECT 1 FROM known_devices WHERE id=authorization_id AND owner_device_id=receiver_id AND known_device_id=sender_id AND action IN ('allow','ask') AND transfer_type IN ('file','both')))
	 OR (route='one-time' AND NOT EXISTS(SELECT 1 FROM one_time_transfer_codes WHERE id=authorization_id AND creator_device_id=sender_id AND claimed_by_device_id=receiver_id AND transfer_type='FILE' AND status='CLAIMED' AND expires_at>?))
	)`

// SweepResumableTransfers expires overdue transfers, cancels revoked ones and
// drops old receipts. It returns the transfers that stopped being open, with
// the phase they had before.
func (d *DB) SweepResumableTransfers() ([]ResumableTransfer, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	defer clear(d.departed)
	now := time.Now().UnixMilli()
	if _, err := d.db.Exec("DELETE FROM resumable_transfers WHERE phase NOT IN ('offered','accepted') AND expires_at<=?", now); err != nil {
		return nil, err
	}
	overdue, err := d.queryResumableLocked("phase IN ('offered','accepted') AND expires_at<=?", now)
	if err != nil {
		return nil, err
	}
	keep := now + config.TransferReceiptRetention.Milliseconds()
	if len(overdue) > 0 {
		if _, err := d.db.Exec("UPDATE resumable_transfers SET phase='expired',expires_at=? WHERE phase IN ('offered','accepted') AND expires_at<=?", keep, now); err != nil {
			return nil, err
		}
		for _, t := range overdue {
			d.logFileLocked(t, PhaseExpired)
		}
	}
	revoked, err := d.queryResumableLocked(revokedResumable, isoNow())
	if err != nil {
		return overdue, err
	}
	if len(revoked) > 0 {
		if _, err := d.db.Exec("UPDATE resumable_transfers SET phase='cancelled',expires_at=? WHERE "+revokedResumable, keep, isoNow()); err != nil {
			return overdue, err
		}
		for _, t := range revoked {
			d.logFileLocked(t, PhaseCancelled)
		}
	}
	return append(overdue, revoked...), nil
}

// KnownFileAuthorization returns the known-device registration that lets the
// sender reach the receiver: a separate, revocable authorization generation.
func (d *DB) KnownFileAuthorization(sender, receiver string) (int64, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var id int64
	err := d.db.QueryRow(`SELECT id FROM known_devices WHERE owner_device_id=? AND known_device_id=? AND action IN ('allow','ask') AND transfer_type IN ('file','both')`, receiver, sender).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	return id, err
}

// OneTimeFileAuthorization reports whether the claimed code still authorizes
// a transfer between these two devices.
func (d *DB) OneTimeFileAuthorization(id int64, sender, receiver string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var valid bool
	err := d.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM one_time_transfer_codes WHERE id=? AND creator_device_id=? AND claimed_by_device_id=? AND transfer_type='FILE' AND status='CLAIMED' AND expires_at>?)`, id, sender, receiver, isoNow()).Scan(&valid)
	return valid, err
}

// ReattachResumableMembership updates only the exact existing membership. It
// cannot create a group or a replacement device if removal raced the read.
func (d *DB) ReattachResumableMembership(record DeviceRecord, socketID, publicKey string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec("UPDATE devices SET socket_id=? WHERE id=? AND group_id=? AND device_id=? AND public_key=?",
		socketID, record.ID, record.GroupID, record.DeviceID, publicKey)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}
