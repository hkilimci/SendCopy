package store

import (
	"path/filepath"
	"testing"
)

func TestRelayUsageSurvivesARestartAndEndsWithItsPeriod(t *testing.T) {
	path := filepath.Join(t.TempDir(), "usage.db")
	open := func() *DB {
		db, err := Open(path)
		if err != nil {
			t.Fatal(err)
		}
		return db
	}
	db := open()
	for _, bytes := range []int64{5, 7} {
		if err := db.AddRelayUsage("2026-12-01", "a", bytes); err != nil {
			t.Fatal(err)
		}
	}
	if err := db.AddRelayUsage("2026-12-01", "b", 100); err != nil {
		t.Fatal(err)
	}
	db.Close()
	db = open()
	defer db.Close()
	if got, err := db.GetRelayUsage("2026-12-01", "a"); err != nil || got != (RelayUsage{Group: 12, Total: 112}) {
		t.Fatalf("wrong usage: %+v %v", got, err)
	}
	if got, err := db.GetRelayUsage("2027-01-01", "a"); err != nil || got != (RelayUsage{}) {
		t.Fatalf("a new period is not empty: %+v %v", got, err)
	}
	if err := db.CleanupRelayUsage("2027-01-01"); err != nil {
		t.Fatal(err)
	}
	if got, _ := db.GetRelayUsage("2026-12-01", "a"); got != (RelayUsage{}) {
		t.Fatalf("an old period is still there: %+v", got)
	}
}
