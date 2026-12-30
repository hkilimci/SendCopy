// Package e2e reads the signed parts of the end-to-end encryption: cards,
// session announcements and the member log. The relay checks them in exactly
// the same way as the devices do, but it can never read or change content.
// The protocol is in docs/encryption-protocol.md.
package e2e

import (
	"crypto/sha256"
	"encoding/binary"
	"errors"
)

const prefix = "sendcopy/e2e/1/"

// ErrMalformed means that bytes do not have the only form that is allowed.
var ErrMalformed = errors.New("malformed or wrongly signed data")

// Hash is a SHA-256 value.
type Hash [32]byte

func hash(b []byte) Hash { return sha256.Sum256(b) }

// join writes the fields one after the other, each with its length in front.
func join(fields ...[]byte) []byte {
	var out []byte
	for _, field := range fields {
		out = binary.BigEndian.AppendUint32(out, uint32(len(field)))
		out = append(out, field...)
	}
	return out
}

// split reads exactly n fields and accepts nothing that is left over.
func split(b []byte, n int) ([][]byte, error) {
	fields := make([][]byte, 0, n)
	for len(b) > 0 {
		if len(b) < 4 || len(fields) == n {
			return nil, ErrMalformed
		}
		length := uint64(binary.BigEndian.Uint32(b))
		b = b[4:]
		if uint64(len(b)) < length {
			return nil, ErrMalformed
		}
		fields = append(fields, b[:length])
		b = b[length:]
	}
	if len(fields) != n {
		return nil, ErrMalformed
	}
	return fields, nil
}

func encode(name string, fields ...[]byte) []byte {
	return join(append([][]byte{[]byte(prefix + name)}, fields...)...)
}

func decode(name string, b []byte, n int) ([][]byte, error) {
	fields, err := split(b, n+1)
	if err != nil || string(fields[0]) != prefix+name {
		return nil, ErrMalformed
	}
	return fields[1:], nil
}

func fixed(field []byte) (value [32]byte, err error) {
	if len(field) != len(value) {
		return value, ErrMalformed
	}
	return [32]byte(field), nil
}

func number(field []byte) (uint64, error) {
	if len(field) != 8 {
		return 0, ErrMalformed
	}
	return binary.BigEndian.Uint64(field), nil
}
