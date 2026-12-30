package store

import (
	"path/filepath"
	"testing"
	"time"

	"sendcopy-backend/internal/config"
	"sendcopy-backend/internal/e2e"
	"sendcopy-backend/internal/e2e/e2etest"
)

func open(t *testing.T, path string) *DB {
	t.Helper()
	db, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	return db
}

func exec(t *testing.T, db *DB, statement string, args ...any) {
	t.Helper()
	if _, err := db.db.Exec(statement, args...); err != nil {
		t.Fatal(err)
	}
}

func saveCard(t *testing.T, db *DB, device *e2etest.Device, name string, version uint64) {
	t.Helper()
	card, err := e2e.OpenCard(device.Card(name, "macos", version))
	if err == nil {
		err = db.SaveCard(card)
	}
	if err != nil {
		t.Fatal(err)
	}
}

// Devices and groups from before the encryption cannot go on. The numbers of
// the operator can.
func TestAnOldDatabaseKeepsOnlyItsNumbers(t *testing.T) {
	path := filepath.Join(t.TempDir(), "old.db")
	db := open(t, path)
	db.EnableTransferLog()
	db.LogText("known", "a", "b", 5)
	if err := db.AddRelayUsage("2026-12-01", "a", 7); err != nil {
		t.Fatal(err)
	}
	exec(t, db, "DROP TABLE devices")
	exec(t, db, "DROP TABLE group_records")
	exec(t, db, "DROP TABLE device_groups")
	exec(t, db, "CREATE TABLE device_groups (id INTEGER PRIMARY KEY, code TEXT)")
	exec(t, db, "CREATE TABLE devices (id INTEGER PRIMARY KEY, group_id INTEGER, device_id TEXT, socket_id TEXT, FOREIGN KEY (group_id) REFERENCES device_groups(id))")
	exec(t, db, "CREATE TABLE one_time_transfer_codes (code TEXT)")
	exec(t, db, "INSERT INTO device_groups VALUES (1, 'one-two-three-four')")
	exec(t, db, "INSERT INTO devices VALUES (1, 1, 'a', NULL)")
	exec(t, db, "PRAGMA user_version = 8")
	db.Close()

	db = open(t, path)
	if members, err := db.GroupMembers(1); err != nil || len(members) != 0 {
		t.Fatalf("old members: %v %v", members, err)
	}
	if got := entries(t, db, LogFilter{}, 10); len(got) != 1 {
		t.Fatalf("the statistics are gone: %+v", got)
	}
	if got, err := db.GetRelayUsage("2026-12-01", "a"); err != nil || got.Total != 7 {
		t.Fatalf("the traffic is gone: %+v %v", got, err)
	}
	exec(t, db, "PRAGMA user_version = 10")
	db.Close()
	if _, err := Open(path); err == nil {
		t.Fatal("a relay opened a database that it does not know")
	}
}

func TestTheNewestCardCounts(t *testing.T) {
	db := open(t, filepath.Join(t.TempDir(), "cards.db"))
	a, b := e2etest.New(), e2etest.New()
	saveCard(t, db, a, "New", 2)
	saveCard(t, db, a, "Old", 1)
	saveCard(t, db, b, "B", 1)
	if _, err := db.SetAllowedSenders(a.Key.DeviceID(), []string{b.Key.DeviceID()}); err != nil {
		t.Fatal(err)
	}
	peers, err := db.Peers(b.Key.DeviceID(), []string{a.Key.DeviceID()})
	if err != nil || len(peers) != 1 {
		t.Fatalf("%+v %v", peers, err)
	}
	if card, err := e2e.OpenCard(peers[0].Card); err != nil || card.Name != "New" {
		t.Fatalf("%+v %v", card, err)
	}

	// Who does not come back is forgotten, with the devices that it allowed.
	exec(t, db, "UPDATE identities SET seen_at = 5 WHERE device_id = ?", a.Key.DeviceID())
	if err := db.ForgetDevices(time.UnixMilli(6)); err != nil {
		t.Fatal(err)
	}
	if peers, err := db.Peers(b.Key.DeviceID(), []string{a.Key.DeviceID()}); err != nil || len(peers) != 0 {
		t.Fatalf("%+v %v", peers, err)
	}
	if route, err := db.Route(b.Key.DeviceID(), a.Key.DeviceID()); err != nil || route != "" {
		t.Fatalf("%q %v", route, err)
	}
}

func TestAReturningMemberIsANewEntry(t *testing.T) {
	db := open(t, filepath.Join(t.TempDir(), "groups.db"))
	a, b := e2etest.New(), e2etest.New()
	g := e2etest.NewGroup(a)
	add := func(action string) {
		t.Helper()
		meeting := e2e.Hash{}
		if action == "add" {
			meeting = e2etest.Meeting()
		}
		record := g.Next(a, action, b, meeting)
		g.Add(record)
	}
	add("add")
	saveCard(t, db, a, "A", 1)
	mayAdd := func(int64) bool { return true }
	upload := func(from int) (*AppendResult, error) {
		result, err := db.AppendRecords(g.ID, a.Key, uint64(from), g.Records[from:], mayAdd)
		if err == nil && result.IsMember {
			_, err = db.ReadGroup(g.ID, b.Key, 0)
		}
		return result, err
	}
	group, err := upload(0)
	if err != nil {
		t.Fatal(err)
	}
	words := group.Code
	entry := func() int64 {
		t.Helper()
		_, _, id, err := db.SharedGroup(a.Key.DeviceID(), b.Key.DeviceID())
		if err != nil || id == 0 {
			t.Fatalf("not in one group: %v", err)
		}
		return id
	}
	before := entry()
	// Meeting again keeps the membership.
	add("add")
	if result, err := upload(2); err != nil || result.Code != words || entry() != before {
		t.Fatalf("%d instead of %d: %+v %v", entry(), before, result, err)
	}
	// Both changes arrive at once, and the membership is still another one.
	add("remove")
	add("add")
	if result, err := upload(3); err != nil || entry() == before || result.Code == words {
		t.Fatalf("the old membership goes on: %+v %v", result, err)
	}

	// A refused batch leaves nothing behind.
	add("remove")
	good := len(g.Records)
	add("remove")
	if _, err := upload(good - 1); err != e2e.ErrRule {
		t.Fatal(err)
	}
	if page, err := db.ReadGroup(g.ID, a.Key, 0); err != nil || page.Length != uint64(good-1) {
		t.Fatalf("%+v %v", page, err)
	}
	if members, err := db.GroupMembers(group.ID); err != nil || len(members) != 2 {
		t.Fatal(members, err)
	}

	// The group stays as long as one of its devices. Its removals do not get
	// lost earlier, also if nobody is left in it.
	exec(t, db, "UPDATE device_groups SET changed_at = 5")
	forget := func() *GroupPage {
		t.Helper()
		if err := db.ForgetDevices(time.UnixMilli(6)); err != nil {
			t.Fatal(err)
		}
		page, err := db.ReadGroup(g.ID, a.Key, 0)
		if err != nil {
			t.Fatal(err)
		}
		return page
	}
	if forget() == nil {
		t.Fatal("a living group was deleted")
	}
	exec(t, db, "UPDATE identities SET seen_at = 5")
	if forget() != nil {
		t.Fatal("a dead group is still there")
	}
}

func TestFinishedTransfersNeverStopNewOnes(t *testing.T) {
	db := open(t, filepath.Join(t.TempDir(), "rows.db"))
	exec(t, db, `WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < ?1)
		INSERT INTO resumable_transfers (`+resumableColumns+`)
		SELECT 'old-'||i, CASE WHEN i <= 5 THEN 'honest' ELSE 'flood' END, 'b', 0, 0, 0, 1, 1, i, ?2, 'completed', 'known', 'lan', 0, 0, 0, x'', '', x'01' FROM n`,
		config.TransferMaxRows+10, time.Now().Add(time.Hour).UnixMilli())
	now := time.Now().UnixMilli()
	result, err := db.CreateResumableTransfer(ResumableTransfer{ID: "new", SenderID: "a", ReceiverID: "b", Size: 1,
		CreatedAt: now, ExpiresAt: now + 60000, Phase: PhaseOffered, Route: "known", Transport: "relay", Sealed: []byte("x")})
	if err != nil || result != OfferCreated {
		t.Fatalf("%q %v", result, err)
	}
	if _, err := db.SweepResumableTransfers(); err != nil {
		t.Fatal(err)
	}
	var rows, honest int
	if err := db.db.QueryRow("SELECT COUNT(*), SUM(sender_id = 'honest') FROM resumable_transfers").Scan(&rows, &honest); err != nil || rows != config.TransferMaxRows || honest != 5 {
		t.Fatalf("%d rows, %d of the honest device: %v", rows, honest, err)
	}
}
