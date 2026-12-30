package store

import (
	"database/sql"
	"errors"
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
	ID, SenderID, ReceiverID                          string
	GroupID, SenderMembershipID, ReceiverMembershipID int64
	Size, NextChunk, CreatedAt, ExpiresAt             int64
	Phase, Route, Transport                           string
	AuthorizationID                                   int64
	// Admitted transfers may use the relay for the whole rest of the file.
	Admitted bool
	// Direct is how many of the confirmed bytes did not use the relay.
	Direct int64
	// Sealed is the offer that only the receiver can read, and Session names the
	// key of the receiver that opens it.
	Sealed  []byte
	Session string
	// Receipt is the signed word of the receiver about the whole file.
	Receipt []byte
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

const resumableColumns = "id,sender_id,receiver_id,group_id,sender_membership_id,receiver_membership_id,file_size,next_chunk,created_at,expires_at,phase,route,transport,authorization_id,admitted,direct_bytes,sealed,session,receipt"

type rowScanner interface{ Scan(...any) error }

func scanResumable(row rowScanner) (*ResumableTransfer, error) {
	var t ResumableTransfer
	err := row.Scan(&t.ID, &t.SenderID, &t.ReceiverID,
		&t.GroupID, &t.SenderMembershipID, &t.ReceiverMembershipID, &t.Size, &t.NextChunk,
		&t.CreatedAt, &t.ExpiresAt, &t.Phase, &t.Route, &t.Transport, &t.AuthorizationID, &t.Admitted, &t.Direct,
		&t.Sealed, &t.Session, &t.Receipt)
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
		res, err := tx.Exec(`UPDATE one_time_codes SET expires_at=?
			WHERE id=? AND status='claimed' AND creator_id=? AND claimer_id=? AND expires_at>?
			AND NOT EXISTS(SELECT 1 FROM resumable_transfers WHERE route='one-time' AND authorization_id=?)`,
			t.ExpiresAt, t.AuthorizationID, t.SenderID, t.ReceiverID, now, t.AuthorizationID)
		if err != nil {
			return OfferClaimInvalid, err
		}
		if n, err := res.RowsAffected(); err != nil || n != 1 {
			return OfferClaimInvalid, err
		}
	}
	if _, err := tx.Exec("INSERT INTO resumable_transfers ("+resumableColumns+") VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
		t.ID, t.SenderID, t.ReceiverID,
		t.GroupID, t.SenderMembershipID, t.ReceiverMembershipID, t.Size, t.NextChunk,
		t.CreatedAt, t.ExpiresAt, t.Phase, t.Route, t.Transport, t.AuthorizationID, t.Admitted, t.Direct, t.Sealed, t.Session, []byte{}); err != nil {
		return OfferNoCapacity, err
	}
	return OfferCreated, tx.Commit()
}

// ResealOffer replaces the sealed offer after its receiver has got a new key.
// It reports false if the offer has been answered meanwhile.
func (d *DB) ResealOffer(id string, sealed []byte, session string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec("UPDATE resumable_transfers SET sealed=?,session=? WHERE id=? AND phase='offered' AND expires_at>?", sealed, session, id, nowMs())
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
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
	res, err := tx.Exec(`UPDATE resumable_transfers SET phase=?,next_chunk=?,expires_at=?,transport=?,admitted=?,direct_bytes=?,receipt=?,sealed=CASE WHEN ?='offered' THEN sealed ELSE x'' END
		WHERE id=? AND phase=? AND next_chunk=? AND transport=? AND expires_at>?`,
		next.Phase, next.NextChunk, next.ExpiresAt, next.Transport, next.Admitted, next.Direct, next.Receipt, next.Phase,
		old.ID, old.Phase, old.NextChunk, old.Transport, time.Now().UnixMilli())
	if err != nil {
		return false, err
	}
	if n, err := res.RowsAffected(); err != nil || n != 1 {
		return false, err
	}
	if old.Route == "one-time" && old.Open() {
		status := "claimed"
		if !next.Open() {
			status = "over"
		}
		res, err := tx.Exec("UPDATE one_time_codes SET status=?,expires_at=? WHERE id=? AND status='claimed' AND creator_id=? AND claimer_id=?",
			status, next.ExpiresAt, old.AuthorizationID, old.SenderID, old.ReceiverID)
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

// A removed membership, known device or one-time claim cancels its open
// transfers. A known device has no effect inside a group. Explicit
// removal invalidates the original membership generation even if that device
// later joins the same group again.
const revokedResumable = `phase IN ('offered','accepted') AND (
	 (route='paired' AND (
	  NOT EXISTS(SELECT 1 FROM devices WHERE id=sender_membership_id AND group_id=resumable_transfers.group_id AND device_id=sender_id AND active=1)
	  OR NOT EXISTS(SELECT 1 FROM devices WHERE id=receiver_membership_id AND group_id=resumable_transfers.group_id AND device_id=receiver_id AND active=1)
	 ))
	 OR (route='known' AND NOT EXISTS(SELECT 1 FROM allowed_senders WHERE id=authorization_id AND owner_id=receiver_id AND sender_id=resumable_transfers.sender_id))
	 OR (route='one-time' AND NOT EXISTS(SELECT 1 FROM one_time_codes WHERE id=authorization_id AND creator_id=sender_id AND claimer_id=receiver_id AND status='claimed' AND expires_at>?))
	)`

// SweepResumableTransfers expires overdue transfers, cancels revoked ones and
// drops old receipts. It returns the transfers that stopped being open, with
// the phase they had before.
func (d *DB) SweepResumableTransfers() ([]ResumableTransfer, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := time.Now().UnixMilli()
	if _, err := d.db.Exec("DELETE FROM resumable_transfers WHERE phase NOT IN ('offered','accepted') AND expires_at<=?", now); err != nil {
		return nil, err
	}
	// Finished transfers never stop new ones. Above the limit the busiest sender
	// loses its oldest ones.
	var rows int64
	if err := d.db.QueryRow("SELECT COUNT(*) FROM resumable_transfers").Scan(&rows); err != nil {
		return nil, err
	}
	if rows > config.TransferMaxRows {
		if _, err := d.db.Exec(`DELETE FROM resumable_transfers WHERE id IN (SELECT id FROM resumable_transfers WHERE phase NOT IN ('offered','accepted') AND sender_id=
			(SELECT sender_id FROM resumable_transfers WHERE phase NOT IN ('offered','accepted') GROUP BY sender_id ORDER BY COUNT(*) DESC LIMIT 1)
			ORDER BY created_at LIMIT ?)`, rows-config.TransferMaxRows); err != nil {
			return nil, err
		}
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
	revoked, err := d.queryResumableLocked(revokedResumable, now)
	if err != nil {
		return overdue, err
	}
	if len(revoked) > 0 {
		if _, err := d.db.Exec("UPDATE resumable_transfers SET phase='cancelled',expires_at=? WHERE "+revokedResumable, keep, now); err != nil {
			return overdue, err
		}
		for _, t := range revoked {
			d.logFileLocked(t, PhaseCancelled)
		}
	}
	return append(overdue, revoked...), nil
}

// KnownAuthorization returns the entry that lets the sender reach the
// receiver, or 0. An entry that was deleted and made again is another one.
func (d *DB) KnownAuthorization(sender, receiver string) (int64, error) {
	return d.authorization("SELECT id FROM allowed_senders WHERE owner_id=? AND sender_id=?", receiver, sender)
}

// OneTimeAuthorization reports whether the claimed code still authorizes a
// transfer between these two devices.
func (d *DB) OneTimeAuthorization(id int64, sender, receiver string) (bool, error) {
	found, err := d.authorization("SELECT id FROM one_time_codes WHERE id=? AND creator_id=? AND claimer_id=? AND status='claimed' AND expires_at>?", id, sender, receiver, nowMs())
	return found == id, err
}

func (d *DB) authorization(statement string, args ...any) (id int64, err error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	err = d.db.QueryRow(statement, args...).Scan(&id)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil
	}
	return id, err
}

// SharedGroup returns the group that both devices take part in and the entries
// of their memberships. A group of 0 means that there is none.
func (d *DB) SharedGroup(sender, receiver string) (group, senderEntry, receiverEntry int64, err error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	err = d.db.QueryRow(`SELECT a.group_id, a.id, b.id FROM devices a JOIN devices b ON a.group_id=b.group_id
		WHERE a.device_id=? AND b.device_id=? AND a.id!=b.id AND a.active=1 AND b.active=1`, sender, receiver).Scan(&group, &senderEntry, &receiverEntry)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, 0, 0, nil
	}
	return group, senderEntry, receiverEntry, err
}
