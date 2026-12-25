package store

import (
	"path/filepath"
	"strings"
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
	for _, id := range []string{"a", "b", "c"} {
		if _, err := db.AddDevice("one-two-three-four", DeviceInfoInput{DeviceID: id, DeviceName: "Device " + id, Platform: "macos", SocketID: "socket-" + id}); err != nil {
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
	db.LogText("paired", PhaseCompleted, "a", []string{"b", "c"}, 10, started)
	db.LogText("known", PhaseRejected, "a", []string{"stranger"}, 5, started)
	if _, err := db.RemoveDeviceByDeviceID("b", "one-two-three-four"); err != nil {
		t.Fatal(err)
	}

	all := entries(t, db, LogFilter{}, 10)
	if len(all) != 3 {
		t.Fatalf("wrong log: %+v", all)
	}
	refused, toB := all[0], all[2]
	if refused.Receiver != (Party{ID: "stranger"}) || refused.GroupID != 0 || refused.Moved != 0 || refused.Transport != "" || refused.Size != 5 {
		t.Fatalf("wrong refused text: %+v", refused)
	}
	if toB.Receiver.Name != "Device b" || toB.GroupID == 0 || toB.Moved != 10 || toB.Transport != "relay" || toB.StartedAt != started.UnixMilli() {
		t.Fatalf("wrong text: %+v", toB)
	}

	stats, err := db.GetStats(started, 0, 0)
	if err != nil {
		t.Fatal(err)
	}
	// A refused text is no link between two devices.
	if len(stats.Groups) != 1 || len(stats.Devices) != 2 || len(stats.Links) != 2 || len(stats.Hours) != 2 || !stats.Devices[0].Online || stats.Devices[0].PairedAt == 0 {
		t.Fatalf("wrong statistics: %+v", stats)
	}
	if other, err := db.GetStats(started, toB.GroupID+1, 0); err != nil || len(other.Links) != 0 || len(other.Hours) != 0 || len(other.Groups) != 1 {
		t.Fatalf("wrong statistics of another group: %+v %v", other, err)
	}
	if later, err := db.GetStats(time.Now().Add(time.Minute), 0, 0); err != nil || len(later.Hours) != 0 || later.LoggedSince == 0 {
		t.Fatalf("wrong statistics of the future: %+v %v", later, err)
	}
}

func TestTransferLogFiltersAndPages(t *testing.T) {
	db := openLog(t)
	for range 5 {
		db.LogText("paired", PhaseCompleted, "a", []string{"b"}, 1, time.Now())
	}
	db.LogText("known", PhaseExpired, "c", []string{"a"}, 1, time.Now())
	first := entries(t, db, LogFilter{Outcome: PhaseCompleted}, 2)
	second := entries(t, db, LogFilter{Outcome: PhaseCompleted, Before: first[1].ID}, 10)
	if len(first) != 2 || len(second) != 3 || second[0].ID >= first[1].ID {
		t.Fatalf("wrong pages: %+v %+v", first, second)
	}
	for _, c := range []struct {
		filter LogFilter
		want   int
	}{
		{LogFilter{Device: "a"}, 6}, {LogFilter{Device: "c"}, 1}, {LogFilter{Kind: KindFile}, 0},
		{LogFilter{Route: "known"}, 1}, {LogFilter{Transport: "relay"}, 5}, {LogFilter{Group: first[0].GroupID}, 5},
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
	db.LogText("paired", PhaseCompleted, "a", []string{"b"}, 1, time.Now())
	if got := entries(t, db, LogFilter{}, 10); len(got) != 0 {
		t.Fatalf("a relay without the log keeps %+v", got)
	}
	db.logsTransfers = true
	for range 6 {
		db.LogText("paired", PhaseCompleted, "a", []string{"b"}, 1, time.Now())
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
	db.LogText("paired", PhaseCompleted, "a", []string{"b"}, 1, time.Now())
	for range 9 {
		db.LogText("paired", PhaseCompleted, "c", []string{"b"}, 1, time.Now())
	}
	if err := db.CleanupTransferLog(time.Now().Add(-time.Hour), 5); err != nil {
		t.Fatal(err)
	}
	if got := entries(t, db, LogFilter{}, 10); len(got) != 5 || got[4].Sender.ID != "a" || got[0].ID != 10 {
		t.Fatalf("wrong rows are left: %+v", got)
	}
}

func TestLoggedNamesAreShort(t *testing.T) {
	db := openLog(t)
	if _, err := db.AddKnownDevice("a", KnownDeviceInfoInput{DeviceID: "stranger", DeviceName: strings.Repeat("ş", 100000), Platform: strings.Repeat("x", 100000)}, "both", "ask", nil); err != nil {
		t.Fatal(err)
	}
	db.LogText("known", PhaseCompleted, "stranger", []string{"a"}, 1, time.Now())
	got := entries(t, db, LogFilter{}, 1)[0].Sender
	if got.Name != strings.Repeat("ş", 127) || len(got.Platform) != 64 {
		t.Fatalf("%d bytes of name and %d of platform", len(got.Name), len(got.Platform))
	}
}

func TestHoursStartWithTheHoursOfTheClient(t *testing.T) {
	db := openLog(t)
	db.LogText("paired", PhaseCompleted, "a", []string{"b"}, 1, time.Now())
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

func TestOpenTransfersSurviveTheUpdateOfTheRelay(t *testing.T) {
	path := filepath.Join(t.TempDir(), "old.db")
	db, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	if _, err := db.CreateResumableTransfer(ResumableTransfer{ID: "1", SenderID: "a", ReceiverID: "b", Size: 5, Phase: PhaseOffered, Route: "known", Transport: "relay",
		CreatedAt: now.UnixMilli(), ExpiresAt: now.Add(time.Hour).UnixMilli()}); err != nil {
		t.Fatal(err)
	}
	if _, err := db.db.Exec("ALTER TABLE resumable_transfers DROP COLUMN direct_bytes"); err != nil {
		t.Fatal(err)
	}
	db.Close()
	if db, err = Open(path); err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if got, err := db.GetResumableTransfer("1"); err != nil || got == nil || got.Size != 5 || got.Direct != 0 {
		t.Fatalf("the open transfer is gone: %+v %v", got, err)
	}
}
