package store

import (
	"fmt"
	"path/filepath"
	"testing"
	"time"
)

func openLog(t *testing.T) *DB {
	t.Helper()
	db, err := Open(filepath.Join(t.TempDir(), "log.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	if _, err := db.db.Exec(`INSERT INTO device_groups (id, hash, code, created_at, changed_at) VALUES (1, x'00', 'one-two-three-four', 5, 5)`); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"a", "b", "c"} {
		if _, err := db.db.Exec(`INSERT INTO devices (group_id, device_id, paired_at, active) VALUES (1, ?1, 6, 1)`, id); err != nil {
			t.Fatal(err)
		}
		if _, err := db.db.Exec(`INSERT INTO identities (device_id, card, version, name, platform, seen_at) VALUES (?1, x'00', 1, 'Device ' || ?1, 'macos', 7)`, id); err != nil {
			t.Fatal(err)
		}
	}
	db.EnableTransferLog()
	return db
}

func entries(t *testing.T, db *DB, f LogFilter, limit int) []LoggedTransfer {
	t.Helper()
	found, err := db.LoggedTransfers(f, limit)
	if err != nil {
		t.Fatal(err)
	}
	return found
}

func TestTransferLogKeepsNamesAndLeavesOutOthers(t *testing.T) {
	db := openLog(t)
	started := time.Now().Add(-time.Minute)
	db.LogText("paired", "a", "b", 10)
	db.LogText("paired", "a", "c", 10)
	db.LogText("known", "a", "stranger", 5)
	if _, err := db.db.Exec("DELETE FROM devices WHERE device_id='b'"); err != nil {
		t.Fatal(err)
	}

	all := entries(t, db, LogFilter{}, 10)
	if len(all) != 3 {
		t.Fatalf("wrong log: %+v", all)
	}
	other, toB := all[0], all[2]
	if other.Receiver != (Party{ID: "stranger"}) || other.GroupID != 0 || other.Moved != 5 {
		t.Fatalf("wrong text without a group: %+v", other)
	}
	if toB.Receiver.Name != "Device b" || toB.GroupID != 1 || toB.Moved != 10 || toB.Transport != "relay" || toB.Outcome != PhaseCompleted {
		t.Fatalf("wrong text: %+v", toB)
	}

	stats, err := db.GetStats(started, 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(stats.Groups) != 1 || stats.Groups[0].CreatedAt != 5 || len(stats.Devices) != 2 || len(stats.Links) != 3 || len(stats.Hours) != 2 || stats.Devices[0].PairedAt != 6 || stats.Devices[0].Name != "Device a" {
		t.Fatalf("wrong statistics: %+v", stats)
	}
	if other, err := db.GetStats(started, 2, 0); err != nil || len(other.Links) != 0 || len(other.Hours) != 0 || len(other.Groups) != 1 {
		t.Fatalf("wrong statistics of another group: %+v %v", other, err)
	}
	if later, err := db.GetStats(time.Now().Add(time.Minute), 0, 0); err != nil || len(later.Hours) != 0 || later.LoggedSince == 0 {
		t.Fatalf("wrong statistics of the future: %+v %v", later, err)
	}
}

func TestTransferLogFiltersAndPages(t *testing.T) {
	db := openLog(t)
	for range 5 {
		db.LogText("paired", "a", "b", 1)
	}
	db.LogText("known", "c", "a", 1)
	first := entries(t, db, LogFilter{Route: "paired"}, 2)
	second := entries(t, db, LogFilter{Route: "paired", Before: first[1].ID}, 10)
	if len(first) != 2 || len(second) != 3 || second[0].ID >= first[1].ID {
		t.Fatalf("wrong pages: %+v %+v", first, second)
	}
	for _, c := range []struct {
		filter LogFilter
		want   int
	}{
		{LogFilter{Device: "a"}, 6}, {LogFilter{Device: "c"}, 1}, {LogFilter{Kind: KindFile}, 0},
		{LogFilter{Route: "known"}, 1}, {LogFilter{Transport: "relay"}, 6}, {LogFilter{Outcome: PhaseExpired}, 0}, {LogFilter{Group: first[0].GroupID}, 5},
		{LogFilter{Since: time.Now().Add(time.Hour).UnixMilli()}, 0},
	} {
		if got := entries(t, db, c.filter, 10); len(got) != c.want {
			t.Errorf("%+v: %d transfers instead of %d", c.filter, len(got), c.want)
		}
	}
}

func TestTransferLogIsOptionalAndLimited(t *testing.T) {
	db := openLog(t)
	db.logsTransfers = false
	db.LogText("paired", "a", "b", 1)
	if got := entries(t, db, LogFilter{}, 10); len(got) != 0 {
		t.Fatalf("a relay without the log keeps %+v", got)
	}
	db.logsTransfers = true
	for range 6 {
		db.LogText("paired", "a", "b", 1)
	}
	if err := db.CleanupTransferLog(time.Now().Add(-time.Hour), 4); err != nil {
		t.Fatal(err)
	}
	if got := entries(t, db, LogFilter{}, 10); len(got) != 4 {
		t.Fatalf("%d transfers instead of 4", len(got))
	}
	if err := db.CleanupTransferLog(time.Now().Add(time.Hour), 4); err != nil {
		t.Fatal(err)
	}
	if got := entries(t, db, LogFilter{}, 10); len(got) != 0 {
		t.Fatalf("old transfers are still there: %+v", got)
	}
}

func TestAFloodDoesNotPushOutOtherSenders(t *testing.T) {
	db := openLog(t)
	db.LogText("paired", "a", "b", 1)
	for range 9 {
		db.LogText("paired", "c", "b", 1)
	}
	if err := db.CleanupTransferLog(time.Now().Add(-time.Hour), 5); err != nil {
		t.Fatal(err)
	}
	if got := entries(t, db, LogFilter{}, 10); len(got) != 5 || got[4].Sender.ID != "a" || got[0].ID != 10 {
		t.Fatalf("wrong rows are left: %+v", got)
	}
}

func TestTheLimitAlsoHoldsWithoutABusySender(t *testing.T) {
	db := openLog(t)
	for i := range 40 {
		if _, err := db.db.Exec(`INSERT INTO transfer_log (`+logColumns+`) VALUES ('file','paired','relay','completed',1,?,'n','p','r','n','p',1,1,?,?)`, fmt.Sprint("s", i%20), nowMs(), nowMs()); err != nil {
			t.Fatal(err)
		}
	}
	if err := db.CleanupTransferLog(time.Now().Add(-time.Hour), 25); err != nil {
		t.Fatal(err)
	}
	var rows, senders int
	if err := db.db.QueryRow("SELECT COUNT(*), COUNT(DISTINCT sender_id) FROM transfer_log").Scan(&rows, &senders); err != nil || rows != 25 || senders != 20 {
		t.Fatalf("%d rows of %d senders are left: %v", rows, senders, err)
	}
}

func TestHoursStartWithTheHoursOfTheClient(t *testing.T) {
	db := openLog(t)
	db.LogText("paired", "a", "b", 1)
	// 18:40 UTC is 00:10 in India, so its hour starts at 18:30 UTC.
	at := time.Date(2026, 12, 24, 18, 40, 0, 0, time.UTC)
	if _, err := db.db.Exec("UPDATE transfer_log SET ended_at=?", at.UnixMilli()); err != nil {
		t.Fatal(err)
	}
	for shift, want := range map[time.Duration]string{0: "18:00", 30 * time.Minute: "18:30", 45 * time.Minute: "18:15"} {
		stats, err := db.GetStats(time.UnixMilli(0), 0, shift)
		if err != nil || len(stats.Hours) != 1 {
			t.Fatalf("%+v %v", stats, err)
		}
		if got := time.UnixMilli(stats.Hours[0].StartedAt).UTC().Format("15:04"); got != want {
			t.Errorf("shift %s: hour starts at %s instead of %s", shift, got, want)
		}
	}
}
