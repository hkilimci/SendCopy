package server

import (
	"encoding/json"
	"testing"

	"sendcopy-backend/internal/config"
)

// A large file needs many thousands of short answers on one connection.
func TestTheMeterDoesNotAddUpItsEstimates(t *testing.T) {
	meter := &connMeter{}
	answer := []any{map[string]any{"success": true, "phase": "accepted", "nextChunk": 7, "window": 16, "route": "paired", "epoch": "a"}}
	wire, err := json.Marshal(answer)
	if err != nil {
		t.Fatal(err)
	}
	for range 100_000 {
		meter.add(answer)
		meter.written.Add(int64(len(wire)))
	}
	if waiting := meter.waiting(); waiting != 0 {
		t.Fatalf("%d bytes wait, although everything is out", waiting)
	}
	for range 10 {
		meter.add([]any{make([]byte, config.ChunkSize)})
	}
	if waiting := meter.waiting(); waiting < 10*config.ChunkSize {
		t.Fatalf("only %d bytes wait", waiting)
	}
	meter.written.Add(5 * (config.ChunkSize + 100))
	if waiting := meter.waiting(); waiting > 6*config.ChunkSize || waiting < 4*config.ChunkSize {
		t.Fatalf("%d bytes wait after a half", waiting)
	}
}
