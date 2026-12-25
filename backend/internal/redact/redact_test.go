package redact

import (
	"bytes"
	"log"
	"testing"
)

func TestEachLogEntryIsOneLine(t *testing.T) {
	var out bytes.Buffer
	log.New(OneLine(&out), "", 0).Printf("Device: %s", "Mac\n[DB] Deleted group\r\x1b[2J\u2028 ğüş 👨‍👩‍👧")
	if want := "Device: Mac\\u000a[DB] Deleted group\\u000d\\u001b[2J\\u2028 ğüş 👨‍👩‍👧\n"; out.String() != want {
		t.Fatalf("got %q instead of %q", out.String(), want)
	}
}
