package store

import (
	"crypto/rand"
	"database/sql"
	"errors"
	"fmt"
	"math/big"
	"time"

	"sendcopy-backend/internal/config"
)

// OneTimeCode connects the sender of one file with whoever enters the code.
type OneTimeCode struct {
	ID        int64
	Creator   string
	ExpiresAt int64
}

// CreateOneTimeCode makes a new code. It replaces a code of the same device
// that nobody has used, because a device shows one code at a time.
func (d *DB) CreateOneTimeCode(creator string) (string, int64, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if _, err := d.db.Exec("DELETE FROM one_time_codes WHERE creator_id = ? AND status = 'ready'", creator); err != nil {
		return "", 0, err
	}
	expires := time.Now().Add(config.OneTimeTransferValidity).UnixMilli()
	for range config.MaxCodeGenerationAttempts {
		n, err := rand.Int(rand.Reader, big.NewInt(900_000))
		if err != nil {
			return "", 0, err
		}
		code := fmt.Sprint(100_000 + n.Int64())
		res, err := d.db.Exec("INSERT INTO one_time_codes (code, creator_id, status, expires_at) VALUES (?, ?, 'ready', ?) ON CONFLICT(code) DO NOTHING", code, creator, expires)
		if err != nil {
			return "", 0, err
		}
		if n, _ := res.RowsAffected(); n == 1 {
			return code, expires, nil
		}
	}
	return "", 0, errors.New("no free one-time code")
}

// ReadyOneTimeCode returns a code that nobody has claimed yet, or nil.
func (d *DB) ReadyOneTimeCode(code string) (*OneTimeCode, error) {
	return d.oneTimeCode("code = ? AND status = 'ready'", code)
}

// ClaimedOneTimeCode returns the code that connects these two devices, or nil.
func (d *DB) ClaimedOneTimeCode(code, creator, claimer string) (*OneTimeCode, error) {
	return d.oneTimeCode("code = ? AND status = 'claimed' AND creator_id = ? AND claimer_id = ?", code, creator, claimer)
}

func (d *DB) oneTimeCode(where string, args ...any) (*OneTimeCode, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var c OneTimeCode
	err := d.db.QueryRow("SELECT id, creator_id, expires_at FROM one_time_codes WHERE "+where+" AND expires_at > ?", append(args, nowMs())...).Scan(&c.ID, &c.Creator, &c.ExpiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return &c, err
}

// ClaimOneTimeCode binds a code to the first device that enters it.
func (d *DB) ClaimOneTimeCode(id int64, claimer string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec("UPDATE one_time_codes SET status = 'claimed', claimer_id = ?, expires_at = ? WHERE id = ? AND status = 'ready' AND expires_at > ?",
		claimer, time.Now().Add(config.OneTimeClaimValidity).UnixMilli(), id, nowMs())
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}

// CleanupOneTimeCodes deletes codes some minutes after their end. Until then
// nobody gets the same digits.
func (d *DB) CleanupOneTimeCodes() error {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, err := d.db.Exec("DELETE FROM one_time_codes WHERE expires_at < ?", time.Now().Add(-config.OneTimeTransferRetentionGrace).UnixMilli())
	return err
}
