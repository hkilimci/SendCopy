package store

import (
	"database/sql"
	"path/filepath"
	"strings"
	"testing"
	"time"

	_ "modernc.org/sqlite"
)

func TestMigrationsFromLegacySchema(t *testing.T) {
	path := filepath.Join(t.TempDir(), "legacy.db")
	legacy, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	_, err = legacy.Exec(`
		CREATE TABLE device_groups (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			code TEXT UNIQUE NOT NULL,
			created_at TEXT NOT NULL
		);
		CREATE TABLE devices (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			group_id INTEGER NOT NULL,
			socket_id TEXT,
			device_id TEXT NOT NULL,
			device_name TEXT NOT NULL,
			platform TEXT NOT NULL,
			paired_at TEXT NOT NULL,
			FOREIGN KEY (group_id) REFERENCES device_groups(id) ON DELETE CASCADE
		);
		CREATE TABLE one_time_transfer_codes (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			code TEXT UNIQUE NOT NULL,
			creator_device_id TEXT NOT NULL,
			transfer_type TEXT NOT NULL CHECK (transfer_type IN ('CLIPBOARD', 'FILE')),
			file_name TEXT,
			file_size INTEGER,
			file_mime_type TEXT,
			status TEXT NOT NULL DEFAULT 'READY' CHECK (status IN ('READY', 'CLAIMED', 'COMPLETED', 'EXPIRED')),
			created_at TEXT NOT NULL,
			expires_at TEXT NOT NULL,
			claimed_by_device_id TEXT,
			claimed_at TEXT,
			completed_at TEXT
		);
		CREATE TABLE known_devices (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			owner_device_id TEXT NOT NULL,
			known_device_id TEXT NOT NULL,
			known_device_name TEXT NOT NULL,
			known_device_platform TEXT NOT NULL,
			known_device_fingerprint TEXT,
			transfer_type TEXT NOT NULL DEFAULT 'both' CHECK (transfer_type IN ('clipboard', 'file', 'both')),
			action TEXT NOT NULL DEFAULT 'ask' CHECK (action IN ('ask', 'allow', 'deny')),
			linked_at TEXT NOT NULL,
			last_transfer_at TEXT,
			total_transfers INTEGER NOT NULL DEFAULT 0,
			UNIQUE(owner_device_id, known_device_id)
		);
		CREATE TABLE api_keys (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			key TEXT UNIQUE NOT NULL,
			device_id TEXT NOT NULL,
			group_id INTEGER NOT NULL,
			name TEXT NOT NULL DEFAULT 'MCP',
			created_at TEXT NOT NULL,
			last_used_at TEXT,
			FOREIGN KEY (group_id) REFERENCES device_groups(id) ON DELETE CASCADE
		);
		INSERT INTO device_groups (code, created_at) VALUES ('a-b-c-d', '2026-01-01T00:00:00.000Z');
		INSERT INTO devices (group_id, device_id, device_name, platform, paired_at)
			VALUES (1, 'device-1', 'Laptop', 'macos', '2026-01-01T00:00:00.000Z');
		INSERT INTO api_keys (key, device_id, group_id, name, created_at)
			VALUES ('legacy-key', 'device-1', 1, 'MCP', '2026-01-01T00:00:00.000Z');
		INSERT INTO known_devices (owner_device_id, known_device_id, known_device_name, known_device_platform, linked_at)
			VALUES ('device-1', 'device-2', 'Phone', 'ios', '2026-01-01T00:00:00.000Z');
	`)
	if err != nil {
		t.Fatalf("create legacy schema: %v", err)
	}
	legacy.Close()

	db, err := Open(path)
	if err != nil {
		t.Fatalf("open legacy db: %v", err)
	}
	defer db.Close()

	var version int
	if err := db.db.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		t.Fatal(err)
	}
	if version != 8 {
		t.Fatalf("expected user_version 8, got %d", version)
	}
	columns, err := db.tableColumns("one_time_transfer_codes")
	if err != nil {
		t.Fatal(err)
	}
	for _, col := range []string{"failed_claim_attempts", "locked_until", "content"} {
		if !columns[col] {
			t.Fatalf("missing migrated column %s", col)
		}
	}
	deviceCols, err := db.tableColumns("devices")
	if err != nil {
		t.Fatal(err)
	}
	if !deviceCols["public_key"] || !deviceCols["fingerprint"] {
		t.Fatalf("missing device columns: %#v", deviceCols)
	}
	knownCols, err := db.tableColumns("known_devices")
	if err != nil {
		t.Fatal(err)
	}
	if !knownCols["tag"] {
		t.Fatalf("missing tag column")
	}

	// Legacy action 'oneTimeCode' should now be accepted by the CHECK constraint.
	_, err = db.AddKnownDevice("device-1", KnownDeviceInfoInput{
		DeviceID: "device-3", DeviceName: "Tablet", Platform: "android",
	}, "both", "oneTimeCode", nil)
	if err != nil {
		t.Fatalf("insert oneTimeCode known device: %v", err)
	}

	// Nothing uses API keys any more.
	if columns, err := db.tableColumns("api_keys"); err != nil || len(columns) != 0 {
		t.Fatalf("the API keys are still there: %v %v", columns, err)
	}
}

func TestOneTimeClaimLockout(t *testing.T) {
	db, err := Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()

	if _, err := db.CreateGroup("group-one"); err != nil {
		t.Fatal(err)
	}
	if _, err := db.CreateGroup("group-two"); err != nil {
		t.Fatal(err)
	}
	if _, err := db.AddDevice("group-one", DeviceInfoInput{SocketID: "s-a", DeviceID: "dev-a", DeviceName: "A", Platform: "macos"}); err != nil {
		t.Fatal(err)
	}
	if _, err := db.AddDevice("group-two", DeviceInfoInput{SocketID: "s-b", DeviceID: "dev-b", DeviceName: "B", Platform: "ios"}); err != nil {
		t.Fatal(err)
	}
	if _, err := db.AddDevice("group-one", DeviceInfoInput{SocketID: "s-c", DeviceID: "dev-c", DeviceName: "C", Platform: "linux"}); err != nil {
		t.Fatal(err)
	}

	// Same-group claim is rejected.
	sameGroupCode := "same-group"
	if createdSame, err := db.CreateOneTimeFileTransfer("dev-a", "a.txt", 1, nil); err != nil {
		t.Fatal(err)
	} else {
		sameGroupCode = createdSame.Code
		res, err := db.ClaimOneTimeTransfer(sameGroupCode, "dev-c")
		if err != nil {
			t.Fatal(err)
		}
		if res.Success || !strings.Contains(res.Error, "Cannot claim from devices in your own group") {
			t.Fatalf("unexpected same-group claim: %#v", res)
		}
	}

	created, err := db.CreateOneTimeFileTransfer("dev-a", "a.txt", 1, nil)
	if err != nil {
		t.Fatal(err)
	}
	// Self-claim failure increments attempts.
	res, err := db.ClaimOneTimeTransfer(created.Code, "dev-a")
	if err != nil {
		t.Fatal(err)
	}
	if res.Success || res.Error != "Cannot claim your own transfer" {
		t.Fatalf("unexpected self-claim result: %#v", res)
	}
	// Failure attempts eventually lock the code.
	var last *ClaimResult
	for i := 0; i < 4; i++ {
		last, err = db.ClaimOneTimeTransfer(created.Code, "dev-a")
		if err != nil {
			t.Fatal(err)
		}
	}
	if last == nil || last.Success || !strings.Contains(last.Error, "temporarily locked") {
		t.Fatalf("expected locked result, got %#v", last)
	}

	// A device of another group claims a new code, also twice.
	created2, err := db.CreateOneTimeFileTransfer("dev-a", "a.txt", 1, nil)
	if err != nil {
		t.Fatal(err)
	}
	claimed, err := db.ClaimOneTimeTransfer(created2.Code, "dev-b")
	if err != nil {
		t.Fatal(err)
	}
	if !claimed.Success || claimed.Transfer.Status != "CLAIMED" || claimed.Transfer.ClaimedByDeviceID == nil || *claimed.Transfer.ClaimedByDeviceID != "dev-b" {
		t.Fatalf("unexpected claim: %#v", claimed)
	}
	again, err := db.ClaimOneTimeTransfer(created2.Code, "dev-b")
	if err != nil {
		t.Fatal(err)
	}
	if !again.Success {
		t.Fatalf("a repeated claim should succeed: %#v", again)
	}

	// Expired rows are cleaned up.
	expiredAt := time.Now().UTC().Add(-2 * time.Hour).Format(isoLayout)
	if _, err := db.db.Exec(
		"INSERT INTO one_time_transfer_codes (code, creator_device_id, transfer_type, status, created_at, expires_at) VALUES (?, ?, 'CLIPBOARD', 'READY', ?, ?)",
		"999999", "dev-a", expiredAt, expiredAt,
	); err != nil {
		t.Fatal(err)
	}
	if _, err := db.CleanupExpiredOneTimeTransfers(); err != nil {
		t.Fatal(err)
	}
	var status string
	if err := db.db.QueryRow("SELECT status FROM one_time_transfer_codes WHERE code = '999999'").Scan(&status); err == nil {
		// Row is purged if older than 24h; with 2h it should be marked EXPIRED.
		if status != "EXPIRED" {
			t.Fatalf("expected EXPIRED, got %s", status)
		}
	}
}

func TestKnownDeviceCRUD(t *testing.T) {
	db, err := Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.CreateGroup("group-one"); err != nil {
		t.Fatal(err)
	}
	if _, err := db.AddDevice("group-one", DeviceInfoInput{SocketID: "s-a", DeviceID: "dev-a", DeviceName: "A", Platform: "macos"}); err != nil {
		t.Fatal(err)
	}
	if _, err := db.DisconnectDevice("s-a"); err != nil {
		t.Fatal(err)
	}
	devices, err := db.GetDevicesByGroup("group-one")
	if err != nil || len(devices) != 1 || devices[0].SocketID != nil {
		t.Fatalf("expected disconnected device with nil socket: %#v err=%v", devices, err)
	}
	tag := " Family "
	added, err := db.AddKnownDevice("dev-a", KnownDeviceInfoInput{
		DeviceID: "dev-b", DeviceName: "B", Platform: "ios",
	}, "both", "allow", &tag)
	if err != nil {
		t.Fatal(err)
	}
	if added.Tag == nil || *added.Tag != "Family" {
		t.Fatalf("unexpected added: %#v", added)
	}
	// Upsert keeps existing row but updates settings.
	upd, err := db.UpdateKnownDeviceSettings("dev-a", "dev-b", KnownDeviceSettingsUpdate{
		Action: NullableStringField{Set: true, Value: stringPtrForTest("ask")},
		Tag:    NullableStringField{Set: true, Value: nil},
	})
	if err != nil || !upd {
		t.Fatalf("update failed: %v %v", upd, err)
	}
	kd, err := db.GetKnownDevice("dev-a", "dev-b")
	if err != nil || kd == nil || kd.Action != "ask" || kd.Tag != nil {
		t.Fatalf("unexpected known device: %#v err=%v", kd, err)
	}
	all, err := db.GetKnownDevicesWithRemoteAction("dev-a")
	if err != nil || len(all) != 1 || all[0].RemoteAction != nil {
		t.Fatalf("unexpected list: %#v err=%v", all, err)
	}
	deleted, err := db.DeleteKnownDevice("dev-a", "dev-b")
	if err != nil || !deleted {
		t.Fatalf("delete known failed: %v %v", deleted, err)
	}
}

func stringPtrForTest(s string) *string { return &s }
