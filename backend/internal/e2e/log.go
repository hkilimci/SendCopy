package e2e

import (
	"errors"
	"slices"
)

const (
	// MostMembers is the size of a group.
	MostMembers = 5
	// MostRecords ends only the additions. Members can always be removed.
	MostRecords = 5000
)

// ErrConflict means that a record does not continue this log.
var ErrConflict = errors.New("the record does not continue the log")

// ErrRule means that a record breaks a rule of the member log.
var ErrRule = errors.New("the change of the group is not allowed")

type member struct {
	key Key
	// The meetings that brought it into the group: those of the member that
	// added it, then its own.
	lineage []Hash
}

// Record is one change of a group.
type Record struct {
	Action         string
	Subject, Actor Key
	Hash           Hash
	group          Hash
	index          uint64
	previous       Hash
	meeting        Hash
}

// OpenRecord reads a record. Only the store, which checked it before, leaves
// out the signature.
func OpenRecord(b []byte, isChecked bool) (*Record, error) {
	object, err := split(b, 2)
	if err != nil {
		return nil, err
	}
	f, err := decode("record", object[0], 8)
	if err != nil {
		return nil, err
	}
	r := Record{Action: string(f[3]), Hash: hash(encode("record-hash", b))}
	var errs [7]error
	r.group, errs[0] = fixed(f[0])
	r.index, errs[1] = number(f[1])
	r.previous, errs[2] = fixed(f[2])
	r.meeting, errs[3] = fixed(f[6])
	_, errs[4] = fixed(f[7])
	if isChecked && len(f[4]) == 32 && len(f[5]) == 32 {
		r.Subject, r.Actor = Key(f[4]), Key(f[5])
	} else {
		r.Subject, errs[5] = ParseKey(f[4])
		if r.Actor, errs[6] = ParseKey(f[5]); errs[6] == nil {
			errs[6] = r.Actor.verify(object[0], object[1])
		}
	}
	if err := errors.Join(errs[:]...); err != nil {
		return nil, ErrMalformed
	}
	switch r.Action {
	case "create", "remove", "leave":
		if r.meeting != (Hash{}) {
			return nil, ErrMalformed
		}
	case "add", "undo":
		if r.meeting == (Hash{}) {
			return nil, ErrMalformed
		}
	default:
		return nil, ErrMalformed
	}
	return &r, nil
}

// Log is a member log from its first record on.
type Log struct {
	Group  Hash
	Head   Hash
	Length uint64

	members []member
	adds    map[Hash]Key
}

// Members are the devices of the group now.
func (l *Log) Members() []Key {
	keys := make([]Key, len(l.members))
	for i, m := range l.members {
		keys[i] = m.key
	}
	return keys
}

// Has reports whether a device is a member now.
func (l *Log) Has(key Key) bool { return l.find(key) != nil }

func (l *Log) find(key Key) *member {
	for i := range l.members {
		if l.members[i].key == key {
			return &l.members[i]
		}
	}
	return nil
}

// Append adds the next record if the rules allow it.
func (l *Log) Append(r *Record) error {
	members, err := l.after(r)
	if err != nil {
		return err
	}
	if r.Action == "create" {
		l.Group, l.adds = r.Hash, map[Hash]Key{}
	}
	if r.Action == "add" {
		l.adds[r.meeting] = r.Subject
	}
	l.members, l.Head = members, r.Hash
	l.Length++
	return nil
}

func (l *Log) after(r *Record) ([]member, error) {
	if r.index != l.Length || r.previous != l.Head {
		return nil, ErrConflict
	}
	if r.Action == "create" {
		if r.index != 0 || r.group != (Hash{}) || r.Subject != r.Actor {
			return nil, ErrRule
		}
		return []member{{key: r.Actor}}, nil
	}
	actor := l.find(r.Actor)
	if l.Length == 0 || r.group != l.Group || actor == nil {
		return nil, ErrRule
	}
	without := func(gone func(member) bool) []member { return slices.DeleteFunc(slices.Clone(l.members), gone) }
	switch r.Action {
	case "add":
		if _, used := l.adds[r.meeting]; used || r.index >= MostRecords {
			return nil, ErrRule
		}
		if l.Has(r.Subject) {
			return l.members, nil
		}
		if len(l.members) == MostMembers {
			return nil, ErrRule
		}
		return append(slices.Clone(l.members), member{key: r.Subject, lineage: append(slices.Clone(actor.lineage), r.meeting)}), nil
	case "remove":
		if r.Subject == r.Actor || !l.Has(r.Subject) {
			return nil, ErrRule
		}
		return without(func(m member) bool { return m.key == r.Subject }), nil
	case "leave":
		if r.Subject != r.Actor {
			return nil, ErrRule
		}
		return without(func(m member) bool { return m.key == r.Actor }), nil
	case "undo":
		if added, known := l.adds[r.meeting]; !known || added != r.Subject || slices.Contains(actor.lineage, r.meeting) {
			return nil, ErrRule
		}
		members := without(func(m member) bool { return slices.Contains(m.lineage, r.meeting) })
		if len(members) == len(l.members) {
			return nil, ErrRule
		}
		return members, nil
	}
	return nil, ErrRule
}
