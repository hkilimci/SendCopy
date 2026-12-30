package e2e

import (
	"bytes"
	"encoding/json"
	"os"
	"slices"
	"testing"
)

// The values come from the Rust core, see rust-core/src/e2e/vectors.rs. Relay
// and devices have to judge each of them in the same way: a record that only
// the relay accepts would stop a group on all of its devices.
type vectors struct {
	Encoding struct {
		Name   string
		Fields [][]byte
		Bytes  []byte
	}
	Device struct {
		PublicKey, Card []byte
		DeviceID        string `json:"deviceId"`
	}
	Session []byte
	Login   struct {
		Origin, Challenge    string
		PublicKey, Signature []byte
	}
	Keys []struct {
		Key   []byte
		Valid bool
	}
	Signatures []struct {
		Name                    string
		Key, Message, Signature []byte
		Valid                   bool
	}
	Logs []struct {
		Name         string
		Log          [][]byte
		Record, Head []byte
		Members      []string
	}
}

func load(t *testing.T) (v vectors) {
	t.Helper()
	data, err := os.ReadFile("../../../rust-core/testdata/e2e-vectors.json")
	if err == nil {
		err = json.Unmarshal(data, &v)
	}
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func TestEncoding(t *testing.T) {
	v := load(t).Encoding
	if !bytes.Equal(encode(v.Name, v.Fields...), v.Bytes) {
		t.Fatal("another encoding")
	}
	if fields, err := decode(v.Name, v.Bytes, 3); err != nil || !slices.EqualFunc(fields, v.Fields, bytes.Equal) {
		t.Fatal(fields, err)
	}
	for name, broken := range map[string][]byte{"cut": v.Bytes[:len(v.Bytes)-1], "left over": append(slices.Clone(v.Bytes), 0), "a length beyond the end": {0xff, 0xff, 0xff, 0xff, 1}} {
		if _, err := decode(v.Name, broken, 3); err == nil {
			t.Error(name)
		}
	}
	if _, err := decode(v.Name, v.Bytes, 2); err == nil {
		t.Error("another number of fields")
	}
	if _, err := decode(v.Name+"s", v.Bytes, 3); err == nil {
		t.Error("another name")
	}
}

func TestObjectsOfADevice(t *testing.T) {
	v := load(t)
	key, err := ParseKey(v.Device.PublicKey)
	if err != nil || key.DeviceID() != v.Device.DeviceID {
		t.Fatal(key.DeviceID(), err)
	}
	card, err := OpenCard(v.Device.Card)
	if err != nil || card.Key != key || card.Name != "MacBook Pro" || card.Platform != "macos" || card.Version != 1 {
		t.Fatal(card, err)
	}
	session, err := OpenAnnouncement(v.Session)
	if err != nil || session.Key != key || session.Counter != 7 || session.Session != [32]byte(bytes.Repeat([]byte{9}, 32)) {
		t.Fatal(session, err)
	}
	for _, object := range [][]byte{v.Device.Card, v.Session} {
		for at := range object {
			changed := slices.Clone(object)
			changed[at] ^= 1
			_, cardErr := OpenCard(changed)
			_, sessionErr := OpenAnnouncement(changed)
			if cardErr == nil || sessionErr == nil {
				t.Fatalf("byte %d", at)
			}
		}
	}
	login := v.Login
	if err := key.VerifyLogin(login.Origin, login.Challenge, login.Signature); err != nil {
		t.Fatal(err)
	}
	if key.VerifyLogin("wss://other.example", login.Challenge, login.Signature) == nil || key.VerifyLogin(login.Origin, "other", login.Signature) == nil {
		t.Fatal("the answer is good for another relay or challenge")
	}
}

func TestKeysAndSignatures(t *testing.T) {
	v := load(t)
	for _, c := range v.Keys {
		if _, err := ParseKey(c.Key); (err == nil) != c.Valid {
			t.Errorf("key %x: the devices say %t", c.Key, c.Valid)
		}
	}
	for _, c := range v.Signatures {
		key, err := ParseKey(c.Key)
		if err == nil {
			err = key.verify(c.Message, c.Signature)
		}
		if (err == nil) != c.Valid {
			t.Errorf("%s: the devices say %t", c.Name, c.Valid)
		}
	}
	if len(v.Keys) < 50 || len(v.Signatures) < 6 || len(v.Logs) < 20 {
		t.Fatal("cases are missing")
	}
}

func TestMemberLog(t *testing.T) {
	for _, c := range load(t).Logs {
		for _, isChecked := range []bool{false, true} {
			var log Log
			for _, record := range c.Log {
				r, err := OpenRecord(record, isChecked)
				if err == nil {
					err = log.Append(r)
				}
				if err != nil {
					t.Fatal(c.Name, err)
				}
			}
			r, err := OpenRecord(c.Record, false)
			if err == nil {
				err = log.Append(r)
			}
			if (err == nil) != (c.Members != nil) {
				t.Errorf("%s: %v, the devices say %v", c.Name, err, c.Members)
				continue
			}
			var members []string
			for _, key := range log.Members() {
				members = append(members, key.DeviceID())
			}
			if err == nil && (!slices.Equal(members, c.Members) || !bytes.Equal(log.Head[:], c.Head)) {
				t.Errorf("%s: %v, the devices say %v", c.Name, members, c.Members)
			}
		}
	}
}
