package server

import (
	"regexp"
	"strconv"

	eiotypes "github.com/zishang520/engine.io/v2/types"
)

var (
	privateIPv4PortPattern = regexp.MustCompile(`^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3}):(\d{1,5})$`)
	transferTokenPattern   = regexp.MustCompile(`^[A-Za-z0-9_-]{40,64}$`)
	sha256HexPattern       = regexp.MustCompile(`^[a-fA-F0-9]{64}$`)
)

func isValidPrivateIPv4Port(value string) bool {
	match := privateIPv4PortPattern.FindStringSubmatch(value)
	if match == nil {
		return false
	}
	var octets [4]int
	for i := 0; i < 4; i++ {
		n, err := strconv.Atoi(match[i+1])
		if err != nil || n < 0 || n > 255 {
			return false
		}
		octets[i] = n
	}
	port, err := strconv.Atoi(match[5])
	if err != nil || port < 1 || port > 65535 {
		return false
	}
	a, b := octets[0], octets[1]
	return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168)
}

func isValidTransferToken(value string) bool {
	return transferTokenPattern.MatchString(value)
}

func isValidSha256Hex(value string) bool {
	return sha256HexPattern.MatchString(value)
}

func extractChunkBytes(v any) ([]byte, bool) {
	switch t := v.(type) {
	case []byte:
		return t, true
	case eiotypes.BufferInterface:
		return t.Bytes(), true
	default:
		return nil, false
	}
}
