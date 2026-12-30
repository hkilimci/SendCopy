// Package store provides SQLite persistence for devices, member logs, one-time
// codes, transfers and statistics. It never holds content or file names.
package store

import (
	"database/sql"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sync"
	"time"

	_ "modernc.org/sqlite"
)

const isoLayout = "2006-01-02T15:04:05.000Z"

func isoNow() string { return time.Now().UTC().Format(isoLayout) }

// All times in the database are Unix milliseconds.
func nowMs() int64 { return time.Now().UnixMilli() }

// DB is a serialized wrapper around the SQLite connection.
type DB struct {
	db            *sql.DB
	mu            sync.Mutex
	logsTransfers bool
}

// schemaVersion 9 came with the end-to-end encryption. Older databases know
// devices without their own keys, so nothing of that can go on.
const schemaVersion = 9

// Open opens the database at path and creates what is missing.
func Open(path string) (*DB, error) {
	if dir := filepath.Dir(path); dir != "." && dir != "" {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			log.Printf("[DB] Failed to create database directory: %v", err)
		}
	}
	sqlDB, err := sql.Open("sqlite", path)
	if err != nil {
		return nil, err
	}
	sqlDB.SetMaxOpenConns(1)
	sqlDB.SetMaxIdleConns(1)
	d := &DB{db: sqlDB}
	if err := d.prepare(); err != nil {
		sqlDB.Close()
		return nil, err
	}
	log.Printf("[%s] Database initialized at: %s", isoNow(), path)
	return d, nil
}

func (d *DB) prepare() error {
	if _, err := d.db.Exec("PRAGMA foreign_keys = ON"); err != nil {
		return err
	}
	var version int
	if err := d.db.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		return err
	}
	if version > schemaVersion {
		return fmt.Errorf("the database has version %d, and this relay knows only version %d", version, schemaVersion)
	}
	if version < schemaVersion {
		// The traffic of this month and the statistics stay.
		for _, table := range []string{"resumable_transfers", "devices", "join_requests", "device_groups", "one_time_transfer_codes",
			"known_devices", "device_identities", "removed_devices", "device_contacts", "api_keys", "shared_items"} {
			if _, err := d.db.Exec("DROP TABLE IF EXISTS " + table); err != nil {
				return err
			}
		}
	}
	_, err := d.db.Exec(schema + fmt.Sprintf("PRAGMA user_version = %d;", schemaVersion))
	return err
}

const schema = `
CREATE TABLE IF NOT EXISTS identities (
  device_id TEXT PRIMARY KEY,
  card BLOB NOT NULL,
  version INTEGER NOT NULL,
  name TEXT NOT NULL,
  platform TEXT NOT NULL,
  seen_at INTEGER NOT NULL
) WITHOUT ROWID;

CREATE TABLE IF NOT EXISTS device_groups (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  hash BLOB UNIQUE NOT NULL,
  code TEXT UNIQUE NOT NULL,
  created_at INTEGER NOT NULL,
  changed_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS group_records (
  group_id INTEGER NOT NULL REFERENCES device_groups(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  record BLOB NOT NULL,
  PRIMARY KEY (group_id, position)
) WITHOUT ROWID;

-- Who is a member now, taken from the records. A device that comes back gets a
-- new ID, so transfers from before its removal do not continue. Anybody can make
-- a group and add the key of a stranger to it. So a membership counts only while
-- it is active: the device itself has asked for this group last.
CREATE TABLE IF NOT EXISTS devices (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  group_id INTEGER NOT NULL REFERENCES device_groups(id) ON DELETE CASCADE,
  device_id TEXT NOT NULL,
  paired_at INTEGER NOT NULL,
  active INTEGER NOT NULL DEFAULT 0,
  UNIQUE (group_id, device_id)
);
CREATE INDEX IF NOT EXISTS idx_devices_device_id ON devices(device_id);

-- The devices that may send to an owner without a group.
CREATE TABLE IF NOT EXISTS allowed_senders (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  owner_id TEXT NOT NULL,
  sender_id TEXT NOT NULL,
  UNIQUE (owner_id, sender_id)
);
CREATE INDEX IF NOT EXISTS idx_allowed_senders_sender ON allowed_senders(sender_id);

CREATE TABLE IF NOT EXISTS one_time_codes (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  code TEXT UNIQUE NOT NULL,
  creator_id TEXT NOT NULL,
  claimer_id TEXT,
  status TEXT NOT NULL CHECK (status IN ('ready', 'claimed', 'over')),
  expires_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS resumable_transfers (
  id TEXT PRIMARY KEY,
  sender_id TEXT NOT NULL,
  receiver_id TEXT NOT NULL,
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
  direct_bytes INTEGER NOT NULL DEFAULT 0,
  sealed BLOB NOT NULL,
  session TEXT NOT NULL,
  receipt BLOB NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_resumable_expiry ON resumable_transfers(expires_at);
CREATE INDEX IF NOT EXISTS idx_resumable_receiver ON resumable_transfers(receiver_id,phase);
CREATE INDEX IF NOT EXISTS idx_resumable_sender ON resumable_transfers(sender_id,phase);

-- Only a number of bytes per device: no receivers.
CREATE TABLE IF NOT EXISTS relay_usage (
  period TEXT NOT NULL,
  device_id TEXT NOT NULL,
  bytes INTEGER NOT NULL,
  PRIMARY KEY (period, device_id)
) WITHOUT ROWID;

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
`

// Close closes the underlying database connection.
func (d *DB) Close() error { return d.db.Close() }

// Check reports whether the database answers.
func (d *DB) Check() error {
	d.mu.Lock()
	defer d.mu.Unlock()
	var version int
	return d.db.QueryRow("PRAGMA user_version").Scan(&version)
}

// query collects all rows, because the only connection is busy until then.
func query[T any](d *DB, scan func(*sql.Rows, *T) error, statement string, args ...any) ([]T, error) {
	return collect(d.db.Query, scan, statement, args...)
}

func collect[T any](run func(string, ...any) (*sql.Rows, error), scan func(*sql.Rows, *T) error, statement string, args ...any) ([]T, error) {
	rows, err := run(statement, args...)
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

func scanOne[T any](rows *sql.Rows, item *T) error { return rows.Scan(item) }

// inTx runs fn in one transaction. The caller holds the lock.
func (d *DB) inTx(fn func(*sql.Tx) error) error {
	tx, err := d.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := fn(tx); err != nil {
		return err
	}
	return tx.Commit()
}
