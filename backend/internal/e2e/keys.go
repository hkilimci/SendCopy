package e2e

import (
	"crypto/ed25519"
	"encoding/hex"
	"fmt"
	"math/big"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Key is the public identity key of a device.
type Key [32]byte

var (
	fieldPrime = new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), 255), big.NewInt(19))
	// d of the curve -x² + y² = 1 + d·x²·y².
	curveD, _ = new(big.Int).SetString("37095705934669439343138083508754565189542113879843219016388785533085940283555", 10)
	// smallOrder has every encoding of the points of small order without the
	// sign of x. Anybody can sign for such a key.
	smallOrder = func() (all [][32]byte) {
		for _, text := range []string{
			"0000000000000000000000000000000000000000000000000000000000000000",
			"0100000000000000000000000000000000000000000000000000000000000000",
			"26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05",
			"c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
			"ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
			"edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
			"eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
		} {
			b, err := hex.DecodeString(text)
			if err != nil {
				panic(err)
			}
			all = append(all, [32]byte(b))
		}
		return all
	}()
)

func hasSmallOrder(point [32]byte) bool {
	point[31] &= 0x7f
	return slices.Contains(smallOrder, point)
}

// ParseKey accepts what the devices accept: a point of the curve that has not a
// small order. A record with another key would stop the group on every device.
func ParseKey(b []byte) (Key, error) {
	point, err := fixed(b)
	if err != nil || hasSmallOrder(point) {
		return Key{}, ErrMalformed
	}
	// x² = (y²-1) / (d·y²+1) needs a root. A quotient has one if the product
	// has one.
	little := point
	little[31] &= 0x7f
	slices.Reverse(little[:])
	y2 := new(big.Int).SetBytes(little[:])
	y2.Mod(y2.Mul(y2, y2), fieldPrime)
	one := big.NewInt(1)
	above := new(big.Int).Sub(y2, one)
	below := new(big.Int).Add(new(big.Int).Mul(curveD, y2), one)
	if big.Jacobi(above.Mod(above.Mul(above, below), fieldPrime), fieldPrime) != 1 {
		return Key{}, ErrMalformed
	}
	return Key(point), nil
}

// DeviceID is the name of the device for routing. It gives no trust.
func (k Key) DeviceID() string {
	d := hash(encode("device-id", k[:]))
	return fmt.Sprintf("%x-%x-%x-%x-%x", d[0:4], d[4:6], d[6:8], d[8:10], d[10:16])
}

func (k Key) verify(message, signature []byte) error {
	if len(signature) != ed25519.SignatureSize || hasSmallOrder([32]byte(signature[:32])) || !ed25519.Verify(k[:], message, signature) {
		return ErrMalformed
	}
	return nil
}

// VerifyLogin checks the answer to the challenge of this relay.
func (k Key) VerifyLogin(origin, challenge string, signature []byte) error {
	return k.verify(encode("relay-login", []byte(origin), []byte(challenge)), signature)
}

// Card is the name of a device, signed by itself.
type Card struct {
	Key            Key
	Name, Platform string
	Version        uint64
	Bytes          []byte
}

// OpenCard reads a card and checks its signature.
func OpenCard(b []byte) (*Card, error) {
	fields, err := openObject("card", b, 4)
	if err != nil {
		return nil, err
	}
	key, err := ParseKey(fields[0])
	if err != nil {
		return nil, err
	}
	version, err := number(fields[3])
	if err != nil || !validLabel(fields[1], 255) || !validLabel(fields[2], 64) {
		return nil, ErrMalformed
	}
	return &Card{Key: key, Name: string(fields[1]), Platform: string(fields[2]), Version: version, Bytes: b}, nil
}

func validLabel(field []byte, longest int) bool {
	text := string(field)
	return utf8.ValidString(text) && strings.TrimSpace(text) != "" && len(text) <= longest && !strings.ContainsFunc(text, unicode.IsControl)
}

// Announcement has the key that content for a device is sealed to now.
type Announcement struct {
	Key     Key
	Session [32]byte
	Counter uint64
	Bytes   []byte
}

// OpenAnnouncement reads a session announcement and checks its signature.
func OpenAnnouncement(b []byte) (*Announcement, error) {
	fields, err := openObject("session", b, 3)
	if err != nil {
		return nil, err
	}
	key, err := ParseKey(fields[0])
	if err != nil {
		return nil, err
	}
	session, err := fixed(fields[1])
	if err != nil {
		return nil, err
	}
	counter, err := number(fields[2])
	if err != nil {
		return nil, err
	}
	return &Announcement{Key: key, Session: session, Counter: counter, Bytes: b}, nil
}

// openObject reads a signed object whose first field is the key of its author.
func openObject(name string, b []byte, n int) ([][]byte, error) {
	object, err := split(b, 2)
	if err != nil {
		return nil, err
	}
	fields, err := decode(name, object[0], n)
	if err != nil {
		return nil, err
	}
	key, err := ParseKey(fields[0])
	if err != nil {
		return nil, err
	}
	return fields, key.verify(object[0], object[1])
}
