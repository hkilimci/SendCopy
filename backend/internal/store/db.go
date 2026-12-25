// Package store provides SQLite persistence for device groups, devices,
// one-time transfers, known devices, and API keys.
package store

import (
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"math"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	_ "modernc.org/sqlite"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/redact"
)

const isoLayout = "2006-01-02T15:04:05.000Z"

func isoNow() string {
	return time.Now().UTC().Format(isoLayout)
}

func formatISO(t time.Time) string {
	return t.UTC().Format(isoLayout)
}

// DB is a serialized wrapper around the SQLite connection.
type DB struct {
	db            *sql.DB
	mu            sync.Mutex
	logsTransfers bool
	// departed has the names of devices that left a group since the last sweep,
	// which logs their transfers.
	departed map[string]Party
}

// Group is a device group identified by its pairing code.
type Group struct {
	ID        int64  `json:"id"`
	Code      string `json:"code"`
	CreatedAt string `json:"createdAt"`
}

// DeviceInfoInput describes a device being added to a group.
type DeviceInfoInput struct {
	SocketID    string
	DeviceID    string
	DeviceName  string
	Platform    string
	PublicKey   *string
	Fingerprint *string
}

// DeviceRecord is a device belonging to a group.
type DeviceRecord struct {
	ID          int64
	GroupID     int64
	SocketID    *string
	DeviceID    string
	DeviceName  string
	Platform    string
	PublicKey   *string
	Fingerprint *string
	PairedAt    string
	PairingCode string
}

// GroupDevice is the public shape returned by GetDevicesByGroup.
type GroupDevice struct {
	SocketID    *string `json:"socketId"`
	DeviceID    string  `json:"deviceId"`
	DeviceName  string  `json:"deviceName"`
	Platform    string  `json:"platform"`
	PublicKey   *string `json:"publicKey"`
	Fingerprint *string `json:"fingerprint"`
	PairedAt    string  `json:"pairedAt"`
}

// RemovedDevice is returned when a device is removed from a group.
type RemovedDevice struct {
	DeviceID   string
	DeviceName string
	Platform   string
}

// DisconnectedDevice is returned when a socket disconnects.
type DisconnectedDevice struct {
	DeviceID   string
	DeviceName string
	Platform   string
}

// OneTimeTransfer is a single-use transfer record.
type OneTimeTransfer struct {
	ID                  int64   `json:"id"`
	Code                string  `json:"code"`
	CreatorDeviceID     string  `json:"creatorDeviceId"`
	TransferType        string  `json:"transferType"`
	Content             *string `json:"content"`
	FileName            *string `json:"fileName"`
	FileSize            *int64  `json:"fileSize"`
	MimeType            *string `json:"mimeType"`
	Status              string  `json:"status"`
	CreatedAt           string  `json:"createdAt"`
	ExpiresAt           string  `json:"expiresAt"`
	ClaimedByDeviceID   *string `json:"claimedByDeviceId"`
	ClaimedAt           *string `json:"claimedAt"`
	FailedClaimAttempts int64   `json:"failedClaimAttempts"`
	LockedUntil         *string `json:"lockedUntil"`
	CompletedAt         *string `json:"completedAt"`
}

// OneTimeClipboardResult is returned when creating a clipboard transfer.
type OneTimeClipboardResult struct {
	Code            string `json:"code"`
	TransferType    string `json:"transferType"`
	ExpiresAt       string `json:"expiresAt"`
	ValiditySeconds int64  `json:"validitySeconds"`
}

// OneTimeFileResult is returned when creating a file transfer.
type OneTimeFileResult struct {
	Code            string  `json:"code"`
	TransferType    string  `json:"transferType"`
	FileName        string  `json:"fileName"`
	FileSize        int64   `json:"fileSize"`
	MimeType        *string `json:"mimeType"`
	ExpiresAt       string  `json:"expiresAt"`
	ValiditySeconds int64   `json:"validitySeconds"`
}

// ClaimResult is returned by ClaimOneTimeTransfer.
type ClaimResult struct {
	Success  bool
	Error    string
	Transfer *OneTimeTransfer
}

// KnownDevice is a saved device link owned by one device.
type KnownDevice struct {
	OwnerDeviceID          string  `json:"ownerDeviceId"`
	KnownDeviceID          string  `json:"knownDeviceId"`
	KnownDeviceName        string  `json:"knownDeviceName"`
	KnownDevicePlatform    string  `json:"knownDevicePlatform"`
	KnownDeviceFingerprint *string `json:"knownDeviceFingerprint"`
	TransferType           string  `json:"transferType"`
	Action                 string  `json:"action"`
	Tag                    *string `json:"tag"`
	LinkedAt               string  `json:"linkedAt"`
	LastTransferAt         *string `json:"lastTransferAt"`
	TotalTransfers         int64   `json:"totalTransfers"`
}

// KnownDeviceWithRemoteAction includes the reverse entry's action.
type KnownDeviceWithRemoteAction struct {
	// IsConnected is set by the server, which knows the live connections.
	IsConnected            bool    `json:"isConnected"`
	OwnerDeviceID          string  `json:"ownerDeviceId"`
	KnownDeviceID          string  `json:"knownDeviceId"`
	KnownDeviceName        string  `json:"knownDeviceName"`
	KnownDevicePlatform    string  `json:"knownDevicePlatform"`
	KnownDeviceFingerprint *string `json:"knownDeviceFingerprint"`
	TransferType           string  `json:"transferType"`
	Action                 string  `json:"action"`
	RemoteAction           *string `json:"remoteAction"`
	Tag                    *string `json:"tag"`
	LinkedAt               string  `json:"linkedAt"`
	LastTransferAt         *string `json:"lastTransferAt"`
	TotalTransfers         int64   `json:"totalTransfers"`
}

// KnownDeviceInfoInput is the device information passed when adding a known device.
type KnownDeviceInfoInput struct {
	DeviceID    string
	DeviceName  string
	Platform    string
	Fingerprint *string
}

// AddKnownDeviceResult is returned when adding a known device.
type AddKnownDeviceResult struct {
	OwnerDeviceID          string  `json:"ownerDeviceId"`
	KnownDeviceID          string  `json:"knownDeviceId"`
	KnownDeviceName        string  `json:"knownDeviceName"`
	KnownDevicePlatform    string  `json:"knownDevicePlatform"`
	KnownDeviceFingerprint *string `json:"knownDeviceFingerprint"`
	TransferType           string  `json:"transferType"`
	Action                 string  `json:"action"`
	Tag                    *string `json:"tag"`
	LinkedAt               string  `json:"linkedAt"`
	TotalTransfers         int64   `json:"totalTransfers"`
}

// NullableStringField distinguishes an absent JSON field from an explicit null.
type NullableStringField struct {
	Set   bool
	Value *string
}

// KnownDeviceSettingsUpdate describes partial updates to a known device entry.
type KnownDeviceSettingsUpdate struct {
	DeviceName   NullableStringField
	TransferType NullableStringField
	Action       NullableStringField
	Tag          NullableStringField
}

// APIKeyContext is the context returned by ValidateApiKey.
type APIKeyContext struct {
	DeviceID    string `json:"deviceId"`
	PairingCode string `json:"pairingCode"`
	Name        string `json:"name"`
	CreatedAt   string `json:"createdAt"`
}

// APIKeyCreation is returned when creating an API key.
type APIKeyCreation struct {
	Key         string `json:"key"`
	DeviceID    string `json:"deviceId"`
	PairingCode string `json:"pairingCode"`
	Name        string `json:"name"`
	CreatedAt   string `json:"createdAt"`
}

// APIKeyInfo is returned when listing API keys.
type APIKeyInfo struct {
	ID          int64   `json:"id"`
	DeviceID    string  `json:"deviceId"`
	PairingCode string  `json:"pairingCode"`
	Name        string  `json:"name"`
	CreatedAt   string  `json:"createdAt"`
	LastUsedAt  *string `json:"lastUsedAt"`
}

// Open opens the database at path, applies pragmas, schema, and migrations.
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

	if _, err := sqlDB.Exec("PRAGMA foreign_keys = ON"); err != nil {
		sqlDB.Close()
		return nil, err
	}

	d := &DB{db: sqlDB, departed: map[string]Party{}}
	if err := d.createSchema(); err != nil {
		sqlDB.Close()
		return nil, err
	}
	if err := d.createResumableSchema(); err != nil {
		sqlDB.Close()
		return nil, err
	}
	if err := d.createUsageSchema(); err != nil {
		sqlDB.Close()
		return nil, err
	}
	if err := d.createMembershipSchema(); err != nil {
		sqlDB.Close()
		return nil, err
	}
	if err := d.createTransferLogSchema(); err != nil {
		sqlDB.Close()
		return nil, err
	}
	if err := d.runMigrations(); err != nil {
		sqlDB.Close()
		return nil, err
	}
	log.Printf("[%s] Database initialized at: %s", isoNow(), path)
	return d, nil
}

// Close closes the underlying database connection.
func (d *DB) Close() error {
	return d.db.Close()
}

func (d *DB) createSchema() error {
	_, err := d.db.Exec(`
  CREATE TABLE IF NOT EXISTS device_groups (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    code TEXT UNIQUE NOT NULL,
    created_at TEXT NOT NULL
  );

  CREATE TABLE IF NOT EXISTS devices (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    group_id INTEGER NOT NULL,
    socket_id TEXT,
    device_id TEXT NOT NULL,
    device_name TEXT NOT NULL,
    platform TEXT NOT NULL,
    public_key TEXT,
    fingerprint TEXT,
    paired_at TEXT NOT NULL,
    FOREIGN KEY (group_id) REFERENCES device_groups(id) ON DELETE CASCADE
  );

  CREATE TABLE IF NOT EXISTS one_time_transfer_codes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    code TEXT UNIQUE NOT NULL,
    creator_device_id TEXT NOT NULL,
    transfer_type TEXT NOT NULL CHECK (transfer_type IN ('CLIPBOARD', 'FILE')),
    file_name TEXT,
    file_size INTEGER,
    file_mime_type TEXT,
    content TEXT,
    status TEXT NOT NULL DEFAULT 'READY' CHECK (status IN ('READY', 'CLAIMED', 'COMPLETED', 'EXPIRED')),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    claimed_by_device_id TEXT,
    claimed_at TEXT,
    failed_claim_attempts INTEGER NOT NULL DEFAULT 0,
    locked_until TEXT,
    completed_at TEXT,
    file_offered_at TEXT
  );

  CREATE TABLE IF NOT EXISTS known_devices (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    owner_device_id TEXT NOT NULL,
    known_device_id TEXT NOT NULL,
    known_device_name TEXT NOT NULL,
    known_device_platform TEXT NOT NULL,
    known_device_fingerprint TEXT,
    transfer_type TEXT NOT NULL DEFAULT 'both' CHECK (transfer_type IN ('clipboard', 'file', 'both')),
    action TEXT NOT NULL DEFAULT 'ask' CHECK (action IN ('ask', 'allow', 'deny', 'oneTimeCode')),
    tag TEXT,
    linked_at TEXT NOT NULL,
    last_transfer_at TEXT,
    total_transfers INTEGER NOT NULL DEFAULT 0,
    UNIQUE(owner_device_id, known_device_id)
  );

  CREATE TABLE IF NOT EXISTS api_keys (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    key TEXT UNIQUE NOT NULL,
    device_id TEXT NOT NULL,
    group_id INTEGER NOT NULL,
    name TEXT NOT NULL DEFAULT 'MCP',
    created_at TEXT NOT NULL,
    last_used_at TEXT,
    FOREIGN KEY (group_id) REFERENCES device_groups(id) ON DELETE CASCADE
  );

  CREATE INDEX IF NOT EXISTS idx_device_groups_code ON device_groups(code);
  CREATE INDEX IF NOT EXISTS idx_devices_socket_id ON devices(socket_id);
  CREATE INDEX IF NOT EXISTS idx_devices_group_id ON devices(group_id);
  CREATE INDEX IF NOT EXISTS idx_devices_device_id ON devices(device_id);
  CREATE INDEX IF NOT EXISTS idx_one_time_codes ON one_time_transfer_codes(code);
  CREATE INDEX IF NOT EXISTS idx_one_time_expires_status ON one_time_transfer_codes(expires_at, status);
  CREATE INDEX IF NOT EXISTS idx_known_devices_owner ON known_devices(owner_device_id);
  CREATE INDEX IF NOT EXISTS idx_known_devices_known ON known_devices(known_device_id);
  CREATE INDEX IF NOT EXISTS idx_api_keys_key ON api_keys(key);
  CREATE INDEX IF NOT EXISTS idx_api_keys_device ON api_keys(device_id);

  CREATE TABLE IF NOT EXISTS device_identities (
    device_id TEXT PRIMARY KEY,
    public_key TEXT NOT NULL UNIQUE,
    created_at TEXT NOT NULL
  );

  CREATE TABLE IF NOT EXISTS removed_devices (
    device_id TEXT NOT NULL,
    group_code TEXT NOT NULL,
    removed_at TEXT NOT NULL,
    PRIMARY KEY (device_id, group_code)
  );
`)
	if err != nil {
		return err
	}
	_, err = d.db.Exec(`DROP TABLE IF EXISTS shared_items;`)
	return err
}

func (d *DB) tableColumns(table string) (map[string]bool, error) {
	rows, err := d.db.Query(fmt.Sprintf("PRAGMA table_info(%s)", table))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	cols := map[string]bool{}
	for rows.Next() {
		var (
			cid       int64
			name      string
			typ       string
			notnull   int64
			dfltValue sql.NullString
			pk        int64
		)
		if err := rows.Scan(&cid, &name, &typ, &notnull, &dfltValue, &pk); err != nil {
			return nil, err
		}
		cols[name] = true
	}
	return cols, rows.Err()
}

func (d *DB) runMigrations() error {
	var currentVersion int
	if err := d.db.QueryRow("PRAGMA user_version").Scan(&currentVersion); err != nil {
		return err
	}

	if currentVersion < 1 {
		names, err := d.tableColumns("one_time_transfer_codes")
		if err != nil {
			return err
		}
		if !names["failed_claim_attempts"] {
			if _, err := d.db.Exec("ALTER TABLE one_time_transfer_codes ADD COLUMN failed_claim_attempts INTEGER NOT NULL DEFAULT 0"); err != nil {
				return err
			}
		}
		if !names["locked_until"] {
			if _, err := d.db.Exec("ALTER TABLE one_time_transfer_codes ADD COLUMN locked_until TEXT"); err != nil {
				return err
			}
		}
		if !names["content"] {
			if _, err := d.db.Exec("ALTER TABLE one_time_transfer_codes ADD COLUMN content TEXT"); err != nil {
				return err
			}
		}
		if _, err := d.db.Exec("DROP INDEX IF EXISTS idx_one_time_expires"); err != nil {
			return err
		}
		if _, err := d.db.Exec("CREATE INDEX IF NOT EXISTS idx_one_time_expires_status ON one_time_transfer_codes(expires_at, status)"); err != nil {
			return err
		}
		if _, err := d.db.Exec("PRAGMA user_version = 1"); err != nil {
			return err
		}
	}

	if currentVersion < 2 {
		if _, err := d.db.Exec(`
      CREATE TABLE IF NOT EXISTS known_devices_new (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        owner_device_id TEXT NOT NULL,
        known_device_id TEXT NOT NULL,
        known_device_name TEXT NOT NULL,
        known_device_platform TEXT NOT NULL,
        known_device_fingerprint TEXT,
        transfer_type TEXT NOT NULL DEFAULT 'both' CHECK (transfer_type IN ('clipboard', 'file', 'both')),
        action TEXT NOT NULL DEFAULT 'ask' CHECK (action IN ('ask', 'allow', 'deny', 'oneTimeCode')),
        linked_at TEXT NOT NULL,
        last_transfer_at TEXT,
        total_transfers INTEGER NOT NULL DEFAULT 0,
        UNIQUE(owner_device_id, known_device_id)
      );

      INSERT INTO known_devices_new (
        id, owner_device_id, known_device_id, known_device_name,
        known_device_platform, known_device_fingerprint, transfer_type,
        action, linked_at, last_transfer_at, total_transfers
      )
        SELECT
          id, owner_device_id, known_device_id, known_device_name,
          known_device_platform, known_device_fingerprint, transfer_type,
          action, linked_at, last_transfer_at, total_transfers
        FROM known_devices;

      DROP TABLE known_devices;

      ALTER TABLE known_devices_new RENAME TO known_devices;

      CREATE INDEX IF NOT EXISTS idx_known_devices_owner ON known_devices(owner_device_id);
      CREATE INDEX IF NOT EXISTS idx_known_devices_known ON known_devices(known_device_id);
    `); err != nil {
			return err
		}
		if _, err := d.db.Exec("PRAGMA user_version = 2"); err != nil {
			return err
		}
	}

	if currentVersion < 3 {
		cols, err := d.tableColumns("known_devices")
		if err != nil {
			return err
		}
		if !cols["tag"] {
			if _, err := d.db.Exec("ALTER TABLE known_devices ADD COLUMN tag TEXT"); err != nil {
				return err
			}
		}
		if _, err := d.db.Exec("PRAGMA user_version = 3"); err != nil {
			return err
		}
	}

	if currentVersion < 4 {
		deviceCols, err := d.tableColumns("devices")
		if err != nil {
			return err
		}
		if !deviceCols["public_key"] {
			if _, err := d.db.Exec("ALTER TABLE devices ADD COLUMN public_key TEXT"); err != nil {
				return err
			}
		}
		if !deviceCols["fingerprint"] {
			if _, err := d.db.Exec("ALTER TABLE devices ADD COLUMN fingerprint TEXT"); err != nil {
				return err
			}
		}

		rows, err := d.db.Query(`
			SELECT device_id, public_key, paired_at
			FROM devices
			WHERE public_key IS NOT NULL
			ORDER BY id ASC
		`)
		if err != nil {
			return err
		}
		type identityRow struct {
			deviceID  string
			publicKey string
			pairedAt  string
		}
		var identities []identityRow
		for rows.Next() {
			var r identityRow
			if err := rows.Scan(&r.deviceID, &r.publicKey, &r.pairedAt); err != nil {
				rows.Close()
				return err
			}
			identities = append(identities, r)
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()

		for _, r := range identities {
			if _, err := d.db.Exec(
				`INSERT OR IGNORE INTO device_identities (device_id, public_key, created_at) VALUES (?, ?, ?)`,
				r.deviceID, r.publicKey, r.pairedAt,
			); err != nil {
				return err
			}
		}

		keyRows, err := d.db.Query("SELECT id, key FROM api_keys WHERE key NOT LIKE 'sha256:%'")
		if err != nil {
			return err
		}
		type legacyKey struct {
			id  int64
			key string
		}
		var legacyKeys []legacyKey
		for keyRows.Next() {
			var k legacyKey
			if err := keyRows.Scan(&k.id, &k.key); err != nil {
				keyRows.Close()
				return err
			}
			legacyKeys = append(legacyKeys, k)
		}
		if err := keyRows.Err(); err != nil {
			keyRows.Close()
			return err
		}
		keyRows.Close()
		for _, k := range legacyKeys {
			digest := sha256.Sum256([]byte(k.key))
			if _, err := d.db.Exec("UPDATE api_keys SET key = ? WHERE id = ?", "sha256:"+hex.EncodeToString(digest[:]), k.id); err != nil {
				return err
			}
		}

		if _, err := d.db.Exec("PRAGMA user_version = 4"); err != nil {
			return err
		}
	}

	if currentVersion < 5 {
		names, err := d.tableColumns("one_time_transfer_codes")
		if err != nil {
			return err
		}
		if !names["file_offered_at"] {
			if _, err := d.db.Exec("ALTER TABLE one_time_transfer_codes ADD COLUMN file_offered_at TEXT"); err != nil {
				return err
			}
		}
		if _, err := d.db.Exec("PRAGMA user_version = 5"); err != nil {
			return err
		}
	}

	if currentVersion < 6 {
		// Enforce one group membership row per device_id. Keep the newest row
		// for legacy duplicates and revoke API keys that no longer match a
		// remaining membership.
		if _, err := d.db.Exec(`
			DELETE FROM devices
			WHERE id NOT IN (SELECT MAX(id) FROM devices GROUP BY device_id)
		`); err != nil {
			return err
		}
		if _, err := d.db.Exec(`
			DELETE FROM api_keys
			WHERE NOT EXISTS (
				SELECT 1 FROM devices d
				WHERE d.device_id = api_keys.device_id AND d.group_id = api_keys.group_id
			)
		`); err != nil {
			return err
		}
		if _, err := d.db.Exec(`
			CREATE UNIQUE INDEX IF NOT EXISTS idx_devices_device_id_unique
			ON devices(device_id)
		`); err != nil {
			return err
		}
		if _, err := d.db.Exec("PRAGMA user_version = 6"); err != nil {
			return err
		}
	}

	if currentVersion < 7 {
		names, err := d.tableColumns("device_groups")
		if err != nil {
			return err
		}
		// Existing groups stay closed until a member opens them.
		if !names["join_until"] {
			if _, err := d.db.Exec("ALTER TABLE device_groups ADD COLUMN join_until TEXT"); err != nil {
				return err
			}
		}
		if _, err := d.db.Exec("PRAGMA user_version = 7"); err != nil {
			return err
		}
	}
	return nil
}

// CreateGroup creates a new device group.
func (d *DB) CreateGroup(code string) (*Group, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	createdAt := isoNow()
	res, err := d.db.Exec("INSERT INTO device_groups (code, created_at) VALUES (?, ?)", code, createdAt)
	if err != nil {
		return nil, err
	}
	id, _ := res.LastInsertId()
	log.Printf("[DB] Created group: %s", redact.Code(code))
	return &Group{ID: id, Code: code, CreatedAt: createdAt}, nil
}

// OpenGroup lets new devices join with the group's code until the given time.
func (d *DB) OpenGroup(code string, until time.Time) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, err := d.db.Exec("UPDATE device_groups SET join_until = ? WHERE code = ?", formatISO(until), code)
	return err
}

// GetGroup finds a group by code.
func (d *DB) GetGroup(code string) (*Group, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var g Group
	err := d.db.QueryRow("SELECT id, code, created_at FROM device_groups WHERE code = ?", code).
		Scan(&g.ID, &g.Code, &g.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &g, nil
}

// Check reports whether the database answers.
func (d *DB) Check() error {
	d.mu.Lock()
	defer d.mu.Unlock()
	var version int
	return d.db.QueryRow("PRAGMA user_version").Scan(&version)
}

// DeleteGroup deletes a group by code.
func (d *DB) DeleteGroup(code string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec("DELETE FROM device_groups WHERE code = ?", code)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		log.Printf("[DB] Deleted group: %s", redact.Code(code))
		return true, nil
	}
	return false, nil
}

// AddDevice adds or reconnects a device in a group.
func (d *DB) AddDevice(groupCode string, info DeviceInfoInput) (*DeviceRecord, error) {
	d.mu.Lock()
	defer d.mu.Unlock()

	group, err := d.getGroupLocked(groupCode)
	if err != nil {
		return nil, err
	}
	if group == nil {
		group, err = d.createGroupLocked(groupCode)
		if err != nil {
			return nil, err
		}
	}

	var existing DeviceRecord
	err = d.db.QueryRow(`
		SELECT id, group_id, socket_id, device_id, device_name, platform, public_key, fingerprint, paired_at
		FROM devices WHERE group_id = ? AND device_id = ?
	`, group.ID, info.DeviceID).Scan(
		&existing.ID, &existing.GroupID, &existing.SocketID, &existing.DeviceID,
		&existing.DeviceName, &existing.Platform, &existing.PublicKey, &existing.Fingerprint, &existing.PairedAt,
	)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}
	if err == nil {
		if existing.PublicKey == nil || (info.PublicKey != nil && *existing.PublicKey != *info.PublicKey) {
			return nil, errors.New("Public key mismatch for existing device")
		}
		socketID := info.SocketID
		if _, err := d.db.Exec("UPDATE devices SET socket_id = ? WHERE id = ?", socketID, existing.ID); err != nil {
			return nil, err
		}
		existing.SocketID = &socketID
		log.Printf("[DB] Updated device: %s (%s)", info.DeviceName, info.DeviceID)
		return &existing, nil
	}

	pairedAt := isoNow()
	res, err := d.db.Exec(`
		INSERT INTO devices (group_id, socket_id, device_id, device_name, platform, public_key, fingerprint, paired_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
	`, group.ID, info.SocketID, info.DeviceID, info.DeviceName, info.Platform, info.PublicKey, info.Fingerprint, pairedAt)
	if err != nil {
		return nil, err
	}
	id, _ := res.LastInsertId()
	socketID := info.SocketID
	log.Printf("[DB] Added device: %s (%s) to group %s", info.DeviceName, info.DeviceID, redact.Code(groupCode))
	return &DeviceRecord{
		ID:          id,
		GroupID:     group.ID,
		SocketID:    &socketID,
		DeviceID:    info.DeviceID,
		DeviceName:  info.DeviceName,
		Platform:    info.Platform,
		PublicKey:   info.PublicKey,
		Fingerprint: info.Fingerprint,
		PairedAt:    pairedAt,
	}, nil
}

func (d *DB) createGroupLocked(code string) (*Group, error) {
	createdAt := isoNow()
	res, err := d.db.Exec("INSERT INTO device_groups (code, created_at) VALUES (?, ?)", code, createdAt)
	if err != nil {
		return nil, err
	}
	id, _ := res.LastInsertId()
	log.Printf("[DB] Created group: %s", redact.Code(code))
	return &Group{ID: id, Code: code, CreatedAt: createdAt}, nil
}

func (d *DB) getGroupLocked(code string) (*Group, error) {
	var g Group
	err := d.db.QueryRow("SELECT id, code, created_at FROM device_groups WHERE code = ?", code).
		Scan(&g.ID, &g.Code, &g.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &g, nil
}

// RemoveDeviceByDeviceID permanently removes a device from a group.
func (d *DB) RemoveDeviceByDeviceID(deviceID, groupCode string) (*RemovedDevice, error) {
	d.mu.Lock()
	defer d.mu.Unlock()

	var dev DeviceRecord
	err := d.db.QueryRow(`
		SELECT d.id, d.group_id, d.device_id, d.device_name, d.platform, g.code
		FROM devices d
		JOIN device_groups g ON d.group_id = g.id
		WHERE d.device_id = ? AND g.code = ?
	`, deviceID, groupCode).Scan(&dev.ID, &dev.GroupID, &dev.DeviceID, &dev.DeviceName, &dev.Platform, &dev.PairingCode)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}

	res, err := d.db.Exec(`
		DELETE FROM devices
		WHERE device_id = ? AND group_id = (SELECT id FROM device_groups WHERE code = ?)
	`, deviceID, groupCode)
	if err != nil {
		return nil, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		if _, err := d.db.Exec("DELETE FROM api_keys WHERE device_id = ?", deviceID); err != nil {
			return nil, err
		}
		d.departed[deviceID] = Party{ID: deviceID, Name: dev.DeviceName, Platform: dev.Platform}
		log.Printf("[DB] Removed device '%s' (%s) from group %s", dev.DeviceName, deviceID, redact.Code(dev.PairingCode))
		return &RemovedDevice{
			DeviceID:   dev.DeviceID,
			DeviceName: dev.DeviceName,
			Platform:   dev.Platform,
		}, nil
	}
	return nil, nil
}

// DisconnectDevice clears socket_id for a disconnected socket.
func (d *DB) DisconnectDevice(socketID string) (*DisconnectedDevice, error) {
	d.mu.Lock()
	defer d.mu.Unlock()

	var dev DeviceRecord
	err := d.db.QueryRow(`
		SELECT id, group_id, device_id, device_name, platform
		FROM devices WHERE socket_id = ? LIMIT 1
	`, socketID).Scan(&dev.ID, &dev.GroupID, &dev.DeviceID, &dev.DeviceName, &dev.Platform)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if _, err := d.db.Exec("UPDATE devices SET socket_id = NULL WHERE socket_id = ?", socketID); err != nil {
		return nil, err
	}
	log.Printf("[DB] Marked device '%s' as disconnected", dev.DeviceName)
	return &DisconnectedDevice{
		DeviceID:   dev.DeviceID,
		DeviceName: dev.DeviceName,
		Platform:   dev.Platform,
	}, nil
}

// GetDevicesByGroup returns all devices in a group.
func (d *DB) GetDevicesByGroup(groupCode string) ([]GroupDevice, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	rows, err := d.db.Query(`
		SELECT d.socket_id, d.device_id, d.device_name, d.platform, d.public_key, d.fingerprint, d.paired_at
		FROM devices d
		JOIN device_groups g ON d.group_id = g.id
		WHERE g.code = ?
	`, groupCode)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	devices := []GroupDevice{}
	for rows.Next() {
		var dev GroupDevice
		if err := rows.Scan(&dev.SocketID, &dev.DeviceID, &dev.DeviceName, &dev.Platform, &dev.PublicKey, &dev.Fingerprint, &dev.PairedAt); err != nil {
			return nil, err
		}
		devices = append(devices, dev)
	}
	return devices, rows.Err()
}

// BindDeviceIdentity binds a device ID to a public key globally.
func (d *DB) BindDeviceIdentity(deviceID, publicKey string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()

	var existingKey string
	err := d.db.QueryRow("SELECT public_key FROM device_identities WHERE device_id = ?", deviceID).Scan(&existingKey)
	if err == nil {
		return existingKey == publicKey, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}

	var keyOwner string
	err = d.db.QueryRow("SELECT device_id FROM device_identities WHERE public_key = ?", publicKey).Scan(&keyOwner)
	if err == nil {
		return keyOwner == deviceID, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}

	var conflicting int64
	err = d.db.QueryRow(`
		SELECT id FROM devices
		WHERE device_id = ? AND (public_key IS NULL OR public_key != ?)
		LIMIT 1
	`, deviceID, publicKey).Scan(&conflicting)
	if err == nil {
		return false, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}

	_, err = d.db.Exec(
		"INSERT INTO device_identities (device_id, public_key, created_at) VALUES (?, ?, ?)",
		deviceID, publicKey, isoNow(),
	)
	if err != nil {
		var stored string
		rowErr := d.db.QueryRow("SELECT public_key FROM device_identities WHERE device_id = ?", deviceID).Scan(&stored)
		if rowErr != nil {
			return false, nil
		}
		return stored == publicKey, nil
	}
	return true, nil
}

// GetDeviceInGroup returns the device row for deviceID within groupCode.
func (d *DB) GetDeviceInGroup(deviceID, groupCode string) (*DeviceRecord, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var dev DeviceRecord
	err := d.db.QueryRow(`
		SELECT d.id, d.group_id, d.socket_id, d.device_id, d.device_name, d.platform,
		       d.public_key, d.fingerprint, d.paired_at, g.code
		FROM devices d
		JOIN device_groups g ON d.group_id = g.id
		WHERE d.device_id = ? AND g.code = ?
		ORDER BY d.id DESC
		LIMIT 1
	`, deviceID, groupCode).Scan(
		&dev.ID, &dev.GroupID, &dev.SocketID, &dev.DeviceID, &dev.DeviceName,
		&dev.Platform, &dev.PublicKey, &dev.Fingerprint, &dev.PairedAt, &dev.PairingCode,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &dev, nil
}

// RemoveDeviceFromOtherGroups deletes membership rows for deviceID outside
// keepGroupCode so a device belongs to at most one group.
func (d *DB) RemoveDeviceFromOtherGroups(deviceID, keepGroupCode string) (int64, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	party, err := d.partyLocked(deviceID)
	if err != nil {
		return 0, err
	}
	res, err := d.db.Exec(`
		DELETE FROM devices
		WHERE device_id = ?
		  AND group_id != COALESCE((SELECT id FROM device_groups WHERE code = ?), -1)
	`, deviceID, keepGroupCode)
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		d.departed[deviceID] = party
		if _, err := d.db.Exec("DELETE FROM api_keys WHERE device_id = ?", deviceID); err != nil {
			return n, err
		}
	}
	return n, nil
}

// RecordRemovedDevice remembers that deviceID was removed from groupCode.
func (d *DB) RecordRemovedDevice(deviceID, groupCode string) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, err := d.db.Exec(`
		INSERT INTO removed_devices (device_id, group_code, removed_at)
		VALUES (?, ?, ?)
		ON CONFLICT(device_id, group_code) DO UPDATE SET removed_at = excluded.removed_at
	`, deviceID, groupCode, isoNow())
	return err
}

// RecordFailedClaimAttempt increments the failed claim counter for code.
func (d *DB) RecordFailedClaimAttempt(code string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	_, _, _ = d.registerFailedClaimAttemptLocked(code)
}

// GetDeviceByDeviceID returns the most recent device row for deviceID.
func (d *DB) GetDeviceByDeviceID(deviceID string) (*DeviceRecord, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var dev DeviceRecord
	err := d.db.QueryRow(`
		SELECT d.id, d.group_id, d.socket_id, d.device_id, d.device_name, d.platform,
		       d.public_key, d.fingerprint, d.paired_at, g.code
		FROM devices d
		JOIN device_groups g ON d.group_id = g.id
		WHERE d.device_id = ?
		ORDER BY d.id DESC
		LIMIT 1
	`, deviceID).Scan(
		&dev.ID, &dev.GroupID, &dev.SocketID, &dev.DeviceID, &dev.DeviceName,
		&dev.Platform, &dev.PublicKey, &dev.Fingerprint, &dev.PairedAt, &dev.PairingCode,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &dev, nil
}

// ClearAllSocketIDs marks all devices as offline on server startup.
func (d *DB) ClearAllSocketIDs() (int64, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec("UPDATE devices SET socket_id = NULL WHERE socket_id IS NOT NULL")
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		log.Printf("[DB] Cleared %d stale socket connections on startup", n)
	}
	return n, nil
}

// CleanupEmptyGroups deletes groups that have no devices.
func (d *DB) CleanupEmptyGroups() (int64, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec(`
		DELETE FROM device_groups
		WHERE id NOT IN (SELECT DISTINCT group_id FROM devices)
	`)
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		log.Printf("[DB] Cleaned up %d empty groups", n)
	}
	return n, nil
}

// generateOneTimeCodeLocked generates a unique 6-digit code.
func (d *DB) generateOneTimeCodeLocked() (string, error) {
	digits := config.OneTimeTransferCodeLength
	minVal := int64(math.Pow10(digits - 1))
	maxVal := int64(math.Pow10(digits))
	span := big.NewInt(maxVal - minVal)

	var code string
	for attempts := 0; attempts < config.MaxCodeGenerationAttempts; attempts++ {
		n, err := rand.Int(rand.Reader, span)
		if err != nil {
			return "", err
		}
		code = fmt.Sprintf("%0*d", digits, minVal+n.Int64())
		inUse, err := d.isOneTimeCodeInUseLocked(code)
		if err != nil {
			return "", err
		}
		if !inUse {
			return code, nil
		}
	}
	return "", errors.New("Could not generate a unique one-time code after max attempts")
}

func (d *DB) isOneTimeCodeInUseLocked(code string) (bool, error) {
	var count int64
	// Codes are retained for 24h (COMPLETED/EXPIRED) and the code column is
	// unique, so any existing row blocks reuse.
	err := d.db.QueryRow(`
		SELECT COUNT(*) FROM one_time_transfer_codes WHERE code = ?
	`, code).Scan(&count)
	return count > 0, err
}

// CreateOneTimeClipboardTransfer creates a one-time clipboard code.
func (d *DB) CreateOneTimeClipboardTransfer(creatorDeviceID string, text *string) (*OneTimeClipboardResult, error) {
	d.mu.Lock()
	defer d.mu.Unlock()

	now := time.Now().UTC()
	expiresAt := now.Add(config.OneTimeTransferValidity)
	code, err := d.generateOneTimeCodeLocked()
	if err != nil {
		return nil, err
	}
	var content any
	if text != nil {
		content = *text
	}
	if _, err := d.db.Exec(`
		INSERT INTO one_time_transfer_codes
		(code, creator_device_id, transfer_type, content, status, created_at, expires_at)
		VALUES (?, ?, 'CLIPBOARD', ?, 'READY', ?, ?)
	`, code, creatorDeviceID, content, formatISO(now), formatISO(expiresAt)); err != nil {
		return nil, err
	}
	log.Printf("[DB] ✅ Created one-time clipboard transfer")
	log.Printf("[DB]    Expires: %s", formatISO(expiresAt))
	return &OneTimeClipboardResult{
		Code:            code,
		TransferType:    "CLIPBOARD",
		ExpiresAt:       formatISO(expiresAt),
		ValiditySeconds: int64(config.OneTimeTransferValidity / time.Second),
	}, nil
}

// CreateOneTimeFileTransfer creates a one-time file code.
func (d *DB) CreateOneTimeFileTransfer(creatorDeviceID, fileName string, fileSize int64, mimeType *string) (*OneTimeFileResult, error) {
	d.mu.Lock()
	defer d.mu.Unlock()

	now := time.Now().UTC()
	expiresAt := now.Add(config.OneTimeTransferValidity)
	code, err := d.generateOneTimeCodeLocked()
	if err != nil {
		return nil, err
	}
	var mime any
	if mimeType != nil {
		mime = *mimeType
	}
	if _, err := d.db.Exec(`
		INSERT INTO one_time_transfer_codes
		(code, creator_device_id, transfer_type, file_name, file_size, file_mime_type, status, created_at, expires_at)
		VALUES (?, ?, 'FILE', ?, ?, ?, 'READY', ?, ?)
	`, code, creatorDeviceID, fileName, fileSize, mime, formatISO(now), formatISO(expiresAt)); err != nil {
		return nil, err
	}
	log.Printf("[DB] ✅ Created one-time file transfer")
	log.Printf("[DB]    Size: %d bytes", fileSize)
	log.Printf("[DB]    Expires: %s", formatISO(expiresAt))
	return &OneTimeFileResult{
		Code:            code,
		TransferType:    "FILE",
		FileName:        fileName,
		FileSize:        fileSize,
		MimeType:        mimeType,
		ExpiresAt:       formatISO(expiresAt),
		ValiditySeconds: int64(config.OneTimeTransferValidity / time.Second),
	}, nil
}

// GetOneTimeTransfer returns a non-expired one-time transfer by code.
func (d *DB) GetOneTimeTransfer(code string) (*OneTimeTransfer, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.getOneTimeTransferLocked(code)
}

func (d *DB) getOneTimeTransferLocked(code string) (*OneTimeTransfer, error) {
	var t OneTimeTransfer
	err := d.db.QueryRow(`
		SELECT id, code, creator_device_id, transfer_type, content, file_name, file_size,
		       file_mime_type, status, created_at, expires_at, claimed_by_device_id, claimed_at,
		       failed_claim_attempts, locked_until, completed_at
		FROM one_time_transfer_codes
		WHERE code = ? AND expires_at > ?
	`, code, isoNow()).Scan(
		&t.ID, &t.Code, &t.CreatorDeviceID, &t.TransferType, &t.Content, &t.FileName,
		&t.FileSize, &t.MimeType, &t.Status, &t.CreatedAt, &t.ExpiresAt,
		&t.ClaimedByDeviceID, &t.ClaimedAt, &t.FailedClaimAttempts, &t.LockedUntil, &t.CompletedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &t, nil
}

func (d *DB) areDevicesInSameGroupLocked(deviceID1, deviceID2 string) (bool, error) {
	var count int64
	err := d.db.QueryRow(`
		SELECT COUNT(*)
		FROM devices d1
		JOIN devices d2 ON d1.group_id = d2.group_id
		WHERE d1.device_id = ? AND d2.device_id = ?
	`, deviceID1, deviceID2).Scan(&count)
	return count > 0, err
}

func parseISOTime(s string) (time.Time, error) {
	return time.Parse(isoLayout, s)
}

func getTransferLockRetrySeconds(lockedUntil string) int64 {
	t, err := parseISOTime(lockedUntil)
	if err != nil {
		return 0
	}
	retryMs := t.Sub(time.Now().UTC()).Milliseconds()
	if retryMs <= 0 {
		return 0
	}
	return int64(math.Ceil(float64(retryMs) / 1000.0))
}

func createLockedTransferError(lockedUntil string) string {
	retrySeconds := getTransferLockRetrySeconds(lockedUntil)
	if retrySeconds > 0 {
		return fmt.Sprintf("Too many failed attempts. Transfer temporarily locked. Try again in %d seconds.", retrySeconds)
	}
	return "Too many failed attempts. Transfer temporarily locked."
}

func (d *DB) registerFailedClaimAttemptLocked(code string) (*int64, *string, error) {
	now := time.Now().UTC()
	nowISO := formatISO(now)
	lockUntil := formatISO(now.Add(config.OneTimeTransferLockDuration))
	if _, err := d.db.Exec(`
		UPDATE one_time_transfer_codes
		SET
			failed_claim_attempts = failed_claim_attempts + 1,
			locked_until = CASE
				WHEN failed_claim_attempts + 1 >= ? THEN ?
				ELSE locked_until
			END
		WHERE code = ?
			AND status = 'READY'
			AND expires_at > ?
	`, config.OneTimeTransferMaxFailedClaims, lockUntil, code, nowISO); err != nil {
		return nil, nil, err
	}
	var attempts int64
	var lockedUntil sql.NullString
	err := d.db.QueryRow(`
		SELECT failed_claim_attempts, locked_until
		FROM one_time_transfer_codes WHERE code = ?
	`, code).Scan(&attempts, &lockedUntil)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil, nil
	}
	if err != nil {
		return nil, nil, err
	}
	var lockedPtr *string
	if lockedUntil.Valid {
		v := lockedUntil.String
		lockedPtr = &v
	}
	return &attempts, lockedPtr, nil
}

func createClaimFailureResult(baseError string, lockedUntil *string) ClaimResult {
	if lockedUntil != nil && *lockedUntil > isoNow() {
		return ClaimResult{Success: false, Error: createLockedTransferError(*lockedUntil)}
	}
	return ClaimResult{Success: false, Error: baseError}
}

// ClaimOneTimeTransfer marks a transfer as claimed by a receiver.
func (d *DB) ClaimOneTimeTransfer(code, claimerDeviceID string) (*ClaimResult, error) {
	d.mu.Lock()
	defer d.mu.Unlock()

	transfer, err := d.getOneTimeTransferLocked(code)
	if err != nil {
		return nil, err
	}
	if transfer == nil {
		return &ClaimResult{Success: false, Error: "Transfer not found or expired"}, nil
	}

	nowISO := isoNow()
	if transfer.LockedUntil != nil && *transfer.LockedUntil > nowISO {
		return &ClaimResult{Success: false, Error: createLockedTransferError(*transfer.LockedUntil)}, nil
	}
	if transfer.Status == "CLAIMED" && transfer.ClaimedByDeviceID != nil && *transfer.ClaimedByDeviceID == claimerDeviceID {
		return &ClaimResult{Success: true, Transfer: transfer}, nil
	}
	if transfer.Status != "READY" {
		return &ClaimResult{Success: false, Error: "Transfer already " + strings.ToLower(transfer.Status)}, nil
	}
	if transfer.CreatorDeviceID == claimerDeviceID {
		_, locked, err := d.registerFailedClaimAttemptLocked(code)
		if err != nil {
			return nil, err
		}
		res := createClaimFailureResult("Cannot claim your own transfer", locked)
		return &res, nil
	}

	sameGroup, err := d.areDevicesInSameGroupLocked(transfer.CreatorDeviceID, claimerDeviceID)
	if err != nil {
		return nil, err
	}
	if sameGroup {
		log.Printf("[DB] ❌ Same-group claim blocked: %s tried to claim transfer from %s", claimerDeviceID, transfer.CreatorDeviceID)
		_, locked, err := d.registerFailedClaimAttemptLocked(code)
		if err != nil {
			return nil, err
		}
		res := createClaimFailureResult("Cannot claim from devices in your own group. Use send feature instead.", locked)
		return &res, nil
	}

	expiresAt := formatISO(time.Now().UTC().Add(config.OneTimeClaimValidity))
	res, err := d.db.Exec(`
		UPDATE one_time_transfer_codes
		SET
			status = 'CLAIMED',
			claimed_by_device_id = ?,
			claimed_at = ?,
			expires_at = ?,
			failed_claim_attempts = 0,
			locked_until = NULL
		WHERE code = ?
			AND status = 'READY'
			AND expires_at > ?
			AND (locked_until IS NULL OR locked_until <= ?)
	`, claimerDeviceID, nowISO, expiresAt, code, nowISO, nowISO)
	if err != nil {
		return nil, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		log.Printf("[DB] ✅ One-time transfer claimed")
		log.Printf("[DB]    Claimed by: %s", claimerDeviceID)
		claimedBy := claimerDeviceID
		claimedAt := nowISO
		transfer.Status = "CLAIMED"
		transfer.ClaimedByDeviceID = &claimedBy
		transfer.ClaimedAt = &claimedAt
		transfer.ExpiresAt = expiresAt
		transfer.FailedClaimAttempts = 0
		transfer.LockedUntil = nil
		return &ClaimResult{Success: true, Transfer: transfer}, nil
	}

	latest, err := d.getOneTimeTransferLocked(code)
	if err != nil {
		return nil, err
	}
	if latest != nil && latest.LockedUntil != nil && *latest.LockedUntil > nowISO {
		return &ClaimResult{Success: false, Error: createLockedTransferError(*latest.LockedUntil)}, nil
	}
	return &ClaimResult{Success: false, Error: "Failed to claim transfer"}, nil
}

// CompleteOneTimeText records the claimant's receipt for stored text and wipes
// the text. Repeating the receipt is not an error.
func (d *DB) CompleteOneTimeText(code, claimerDeviceID string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := isoNow()
	// Only the first receipt still finds the text.
	var creator, created string
	var size int
	if err := d.db.QueryRow(`
		SELECT creator_device_id, created_at, LENGTH(CAST(content AS BLOB)) FROM one_time_transfer_codes
		WHERE code = ? AND status = 'CLAIMED' AND content IS NOT NULL`, code).Scan(&creator, &created, &size); err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	res, err := d.db.Exec(`
		UPDATE one_time_transfer_codes
		SET status = 'COMPLETED', completed_at = COALESCE(completed_at, ?), content = NULL
		WHERE code = ?
			AND transfer_type = 'CLIPBOARD'
			AND status IN ('CLAIMED', 'COMPLETED')
			AND claimed_by_device_id = ?
			AND expires_at > ?
	`, now, code, claimerDeviceID, now)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	if n == 1 && creator != "" {
		d.logTextLocked("one-time", PhaseCompleted, creator, []string{claimerDeviceID}, size, time.UnixMilli(unixMilli(created)))
	}
	return n == 1, err
}

// CleanupExpiredOneTimeTransfers marks expired transfers and purges rows that
// are past expiry plus the retention grace window.
func (d *DB) CleanupExpiredOneTimeTransfers() (int64, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := time.Now().UTC()
	res, err := d.db.Exec(`
		UPDATE one_time_transfer_codes
		SET status = 'EXPIRED'
		WHERE expires_at < ? AND status NOT IN ('COMPLETED', 'EXPIRED')
	`, formatISO(now))
	if err != nil {
		return 0, err
	}
	marked, _ := res.RowsAffected()
	if marked > 0 {
		log.Printf("[DB] Cleaned up %d expired one-time transfers", marked)
	}

	cutoff := formatISO(now.Add(-config.OneTimeTransferRetentionGrace))
	purgeRes, err := d.db.Exec(`
		DELETE FROM one_time_transfer_codes
		WHERE expires_at < ?
	`, cutoff)
	if err != nil {
		return marked, err
	}
	if purged, _ := purgeRes.RowsAffected(); purged > 0 {
		log.Printf("[DB] Purged %d old one-time transfer rows", purged)
	}
	return marked, nil
}

// AddKnownDevice upserts a known device entry.
func (d *DB) AddKnownDevice(ownerDeviceID string, info KnownDeviceInfoInput, transferType, action string, tag *string) (*AddKnownDeviceResult, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if tag != nil {
		trimmed := strings.TrimSpace(*tag)
		if trimmed == "" {
			tag = nil
		} else {
			tag = &trimmed
		}
	}
	now := isoNow()
	_, err := d.db.Exec(`
		INSERT INTO known_devices
		(owner_device_id, known_device_id, known_device_name, known_device_platform,
		 known_device_fingerprint, transfer_type, action, tag, linked_at, total_transfers)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
		ON CONFLICT(owner_device_id, known_device_id) DO UPDATE SET
			known_device_name = excluded.known_device_name,
			known_device_platform = excluded.known_device_platform,
			known_device_fingerprint = excluded.known_device_fingerprint,
			transfer_type = excluded.transfer_type,
			action = excluded.action,
			tag = excluded.tag
	`, ownerDeviceID, info.DeviceID, info.DeviceName, info.Platform, info.Fingerprint, transferType, action, tag, now)
	if err != nil {
		log.Printf("[DB] ❌ Error adding known device: %v", err)
		return nil, err
	}
	log.Printf("[DB] ✅ Added known device: %s for owner %s", info.DeviceName, ownerDeviceID)
	return &AddKnownDeviceResult{
		OwnerDeviceID:          ownerDeviceID,
		KnownDeviceID:          info.DeviceID,
		KnownDeviceName:        info.DeviceName,
		KnownDevicePlatform:    info.Platform,
		KnownDeviceFingerprint: info.Fingerprint,
		TransferType:           transferType,
		Action:                 action,
		Tag:                    tag,
		LinkedAt:               now,
		TotalTransfers:         0,
	}, nil
}

// GetKnownDevices returns all known devices for an owner.
func (d *DB) GetKnownDevices(ownerDeviceID string) ([]KnownDevice, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	rows, err := d.db.Query(`
		SELECT owner_device_id, known_device_id, known_device_name, known_device_platform,
		       known_device_fingerprint, transfer_type, action, tag, linked_at, last_transfer_at, total_transfers
		FROM known_devices WHERE owner_device_id = ?
		ORDER BY linked_at DESC
	`, ownerDeviceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	devices := []KnownDevice{}
	for rows.Next() {
		var kd KnownDevice
		if err := rows.Scan(
			&kd.OwnerDeviceID, &kd.KnownDeviceID, &kd.KnownDeviceName, &kd.KnownDevicePlatform,
			&kd.KnownDeviceFingerprint, &kd.TransferType, &kd.Action, &kd.Tag, &kd.LinkedAt,
			&kd.LastTransferAt, &kd.TotalTransfers,
		); err != nil {
			return nil, err
		}
		devices = append(devices, kd)
	}
	return devices, rows.Err()
}

// GetKnownDevicesWithRemoteAction enriches known devices with the reverse action.
func (d *DB) GetKnownDevicesWithRemoteAction(ownerDeviceID string) ([]KnownDeviceWithRemoteAction, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	rows, err := d.db.Query(`
		SELECT kd.owner_device_id, kd.known_device_id, kd.known_device_name, kd.known_device_platform,
		       kd.known_device_fingerprint, kd.transfer_type, kd.action, rkd.action as remote_action,
		       kd.tag, kd.linked_at, kd.last_transfer_at, kd.total_transfers
		FROM known_devices kd
		LEFT JOIN known_devices rkd
			ON rkd.owner_device_id = kd.known_device_id
			AND rkd.known_device_id = kd.owner_device_id
		WHERE kd.owner_device_id = ?
		ORDER BY kd.linked_at DESC
	`, ownerDeviceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	devices := []KnownDeviceWithRemoteAction{}
	for rows.Next() {
		var kd KnownDeviceWithRemoteAction
		if err := rows.Scan(
			&kd.OwnerDeviceID, &kd.KnownDeviceID, &kd.KnownDeviceName, &kd.KnownDevicePlatform,
			&kd.KnownDeviceFingerprint, &kd.TransferType, &kd.Action, &kd.RemoteAction, &kd.Tag,
			&kd.LinkedAt, &kd.LastTransferAt, &kd.TotalTransfers,
		); err != nil {
			return nil, err
		}
		devices = append(devices, kd)
	}
	return devices, rows.Err()
}

// GetKnownDevice returns one known device entry.
func (d *DB) GetKnownDevice(ownerDeviceID, knownDeviceID string) (*KnownDevice, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var kd KnownDevice
	err := d.db.QueryRow(`
		SELECT owner_device_id, known_device_id, known_device_name, known_device_platform,
		       known_device_fingerprint, transfer_type, action, tag, linked_at, last_transfer_at, total_transfers
		FROM known_devices
		WHERE owner_device_id = ? AND known_device_id = ?
	`, ownerDeviceID, knownDeviceID).Scan(
		&kd.OwnerDeviceID, &kd.KnownDeviceID, &kd.KnownDeviceName, &kd.KnownDevicePlatform,
		&kd.KnownDeviceFingerprint, &kd.TransferType, &kd.Action, &kd.Tag, &kd.LinkedAt,
		&kd.LastTransferAt, &kd.TotalTransfers,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &kd, nil
}

// UpdateKnownDeviceSettings updates the provided fields of a known device.
func (d *DB) UpdateKnownDeviceSettings(ownerDeviceID, knownDeviceID string, update KnownDeviceSettingsUpdate) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var fields []string
	var params []any
	if update.DeviceName.Set {
		fields = append(fields, "known_device_name = ?")
		params = append(params, update.DeviceName.Value)
	}
	if update.TransferType.Set {
		fields = append(fields, "transfer_type = ?")
		params = append(params, update.TransferType.Value)
	}
	if update.Action.Set {
		fields = append(fields, "action = ?")
		params = append(params, update.Action.Value)
	}
	if update.Tag.Set {
		var normalized *string
		if update.Tag.Value != nil {
			trimmed := strings.TrimSpace(*update.Tag.Value)
			if trimmed != "" {
				normalized = &trimmed
			}
		}
		fields = append(fields, "tag = ?")
		params = append(params, normalized)
	}
	if len(fields) == 0 {
		return false, nil
	}
	params = append(params, ownerDeviceID, knownDeviceID)
	query := "UPDATE known_devices SET " + strings.Join(fields, ", ") + " WHERE owner_device_id = ? AND known_device_id = ?"
	res, err := d.db.Exec(query, params...)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		log.Printf("[DB] Updated known device settings: %s for %s", knownDeviceID, ownerDeviceID)
		return true, nil
	}
	return false, nil
}

// DeleteKnownDevice deletes a known device entry.
func (d *DB) DeleteKnownDevice(ownerDeviceID, knownDeviceID string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec("DELETE FROM known_devices WHERE owner_device_id = ? AND known_device_id = ?", ownerDeviceID, knownDeviceID)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		log.Printf("[DB] Deleted known device: %s for %s", knownDeviceID, ownerDeviceID)
		return true, nil
	}
	return false, nil
}

func hashAPIKey(key string) string {
	digest := sha256.Sum256([]byte(key))
	return "sha256:" + hex.EncodeToString(digest[:])
}

// CreateApiKey creates a new API key bound to a device and group.
func (d *DB) CreateApiKey(deviceID, pairingCode, name string) (*APIKeyCreation, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var groupID int64
	err := d.db.QueryRow("SELECT id FROM device_groups WHERE code = ?", pairingCode).Scan(&groupID)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, errors.New("Group not found")
	}
	if err != nil {
		return nil, err
	}
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return nil, err
	}
	key := hex.EncodeToString(raw)
	createdAt := isoNow()
	if _, err := d.db.Exec(`
		INSERT INTO api_keys (key, device_id, group_id, name, created_at)
		VALUES (?, ?, ?, ?, ?)
	`, hashAPIKey(key), deviceID, groupID, name, createdAt); err != nil {
		return nil, err
	}
	log.Printf("[DB] Created API key '%s' for device %s", name, deviceID)
	return &APIKeyCreation{
		Key:         key,
		DeviceID:    deviceID,
		PairingCode: pairingCode,
		Name:        name,
		CreatedAt:   createdAt,
	}, nil
}

// ValidateApiKey validates a key and returns its context.
func (d *DB) ValidateApiKey(key string) (*APIKeyContext, error) {
	if key == "" {
		return nil, nil
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	var id int64
	var ctx APIKeyContext
	err := d.db.QueryRow(`
		SELECT ak.id, ak.device_id, dg.code, ak.name, ak.created_at
		FROM api_keys ak
		JOIN device_groups dg ON ak.group_id = dg.id
		WHERE ak.key = ?
	`, hashAPIKey(key)).Scan(&id, &ctx.DeviceID, &ctx.PairingCode, &ctx.Name, &ctx.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if _, err := d.db.Exec("UPDATE api_keys SET last_used_at = ? WHERE id = ?", isoNow(), id); err != nil {
		return nil, err
	}
	return &ctx, nil
}

// GetApiKeysByDevice lists API keys for a device.
func (d *DB) GetApiKeysByDevice(deviceID string) ([]APIKeyInfo, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	rows, err := d.db.Query(`
		SELECT ak.id, ak.device_id, dg.code, ak.name, ak.created_at, ak.last_used_at
		FROM api_keys ak
		JOIN device_groups dg ON ak.group_id = dg.id
		WHERE ak.device_id = ?
		ORDER BY ak.created_at DESC
	`, deviceID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	keys := []APIKeyInfo{}
	for rows.Next() {
		var k APIKeyInfo
		if err := rows.Scan(&k.ID, &k.DeviceID, &k.PairingCode, &k.Name, &k.CreatedAt, &k.LastUsedAt); err != nil {
			return nil, err
		}
		keys = append(keys, k)
	}
	return keys, rows.Err()
}

// DeleteApiKey deletes an API key owned by a device.
func (d *DB) DeleteApiKey(id int64, deviceID string) (bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	res, err := d.db.Exec("DELETE FROM api_keys WHERE id = ? AND device_id = ?", id, deviceID)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	if n > 0 {
		log.Printf("[DB] Deleted API key %d for device %s", id, deviceID)
		return true, nil
	}
	return false, nil
}
