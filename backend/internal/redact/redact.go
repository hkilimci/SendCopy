// Package redact keeps the process log safe: it turns group credentials into
// tags, and keeps each entry on one line.
package redact

import (
	"bytes"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"unicode"
)

// key is random per process, so a tag in a leaked log cannot be brute-forced
// back to the pairing code it stands for.
var key = func() []byte {
	k := make([]byte, 32)
	if _, err := rand.Read(k); err != nil {
		panic(err)
	}
	return k
}()

// Code returns a short tag that identifies the same code within one process.
func Code(code string) string {
	if code == "" {
		return "-"
	}
	mac := hmac.New(sha256.New, key)
	mac.Write([]byte(code))
	return "#" + hex.EncodeToString(mac.Sum(nil)[:4])
}

// OneLine returns a writer for the log package, which writes one entry at a
// time. Devices choose their names, and a line break in one of them must not
// look like an entry of its own.
func OneLine(w io.Writer) io.Writer { return oneLine{w} }

type oneLine struct{ out io.Writer }

func (l oneLine) Write(entry []byte) (int, error) {
	var line bytes.Buffer
	for _, r := range string(bytes.TrimSuffix(entry, []byte("\n"))) {
		if unicode.IsControl(r) || r == '\u2028' || r == '\u2029' {
			fmt.Fprintf(&line, "\\u%04x", r)
		} else {
			line.WriteRune(r)
		}
	}
	line.WriteByte('\n')
	if _, err := l.out.Write(line.Bytes()); err != nil {
		return 0, err
	}
	return len(entry), nil
}
