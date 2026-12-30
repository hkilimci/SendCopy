// Package e2etest makes signed objects as a device does. Only tests use it, and
// it writes the encoding on its own, so that it also checks package e2e.
package e2etest

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"

	"sendcopy-backend/internal/e2e"
)

func object(name string, fields ...[]byte) (out []byte) {
	for _, field := range append([][]byte{[]byte("sendcopy/e2e/1/" + name)}, fields...) {
		out = append(binary.BigEndian.AppendUint32(out, uint32(len(field))), field...)
	}
	return out
}

func number(n uint64) []byte { return binary.BigEndian.AppendUint64(nil, n) }

// Device can sign.
type Device struct {
	private ed25519.PrivateKey
	Key     e2e.Key
}

// New makes a device with a random key.
func New() *Device {
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		panic(err)
	}
	return &Device{private: private, Key: e2e.Key(public)}
}

func (d *Device) signed(content []byte) []byte {
	all := object("", content, ed25519.Sign(d.private, content))
	return all[4+len("sendcopy/e2e/1/"):]
}

// Card makes the card of the device.
func (d *Device) Card(name, platform string, version uint64) []byte {
	return d.signed(object("card", d.Key[:], []byte(name), []byte(platform), number(version)))
}

// Session makes a session announcement.
func (d *Device) Session(session [32]byte, counter uint64) []byte {
	return d.signed(object("session", d.Key[:], session[:], number(counter)))
}

// Login answers the challenge of a relay.
func (d *Device) Login(origin, challenge string) []byte {
	return ed25519.Sign(d.private, object("relay-login", []byte(origin), []byte(challenge)))
}

// Group is a member log as its devices know it.
type Group struct {
	ID, Head e2e.Hash
	Records  [][]byte
}

// NewGroup makes the first record.
func NewGroup(creator *Device) *Group {
	g := &Group{}
	g.Add(g.Next(creator, "create", creator, e2e.Hash{}))
	g.ID = g.Head
	return g
}

// Next signs the next record without a look at the rules.
func (g *Group) Next(actor *Device, action string, subject *Device, meeting e2e.Hash) []byte {
	nonce := make([]byte, 32)
	rand.Read(nonce)
	return actor.signed(object("record", g.ID[:], number(uint64(len(g.Records))), g.Head[:], []byte(action), subject.Key[:], actor.Key[:], meeting[:], nonce))
}

// Add takes a record over.
func (g *Group) Add(record []byte) {
	g.Records, g.Head = append(g.Records, record), sha256.Sum256(object("record-hash", record))
}

// Meeting makes the transcript of a new meeting.
func Meeting() (h e2e.Hash) {
	rand.Read(h[:])
	return h
}
