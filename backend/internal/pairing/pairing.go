// Package pairing generates and validates EFF Diceware pairing codes.
package pairing

import (
	"crypto/rand"
	_ "embed"
	"fmt"
	"math/big"
	"regexp"
	"strings"

	"sendcopy-backend/internal/config"
)

//go:embed wordlist.txt
var wordlistRaw string

var (
	wordlist    []string
	wordPattern = regexp.MustCompile(`^[a-z]{3,20}$`)
)

func init() {
	for _, line := range strings.Split(strings.TrimSpace(wordlistRaw), "\n") {
		word := strings.TrimSpace(line)
		if wordPattern.MatchString(word) {
			wordlist = append(wordlist, word)
		}
	}
}

// GeneratePairingCode returns a random 4-word pairing code such as
// "apple-river-cloud-music".
func GeneratePairingCode() (string, error) {
	count := config.PairingCodeWordCount
	if count <= 0 || count >= len(wordlist) {
		return "", fmt.Errorf("invalid word count")
	}

	// Sample without replacement, mirroring secure-sample.
	pool := make([]int, len(wordlist))
	for i := range pool {
		pool[i] = i
	}
	chosen := make([]string, 0, count)
	max := big.NewInt(int64(len(pool)))
	for i := 0; i < count; i++ {
		n, err := rand.Int(rand.Reader, max)
		if err != nil {
			return "", err
		}
		idx := int(n.Int64())
		chosen = append(chosen, wordlist[pool[idx]])
		// Remove the chosen index from the pool.
		pool[idx] = pool[len(pool)-1]
		pool = pool[:len(pool)-1]
		max = big.NewInt(int64(len(pool)))
	}

	// Shuffle chosen words with crypto/rand.
	for i := len(chosen) - 1; i > 0; i-- {
		n, err := rand.Int(rand.Reader, big.NewInt(int64(i+1)))
		if err != nil {
			return "", err
		}
		j := int(n.Int64())
		chosen[i], chosen[j] = chosen[j], chosen[i]
	}
	return strings.Join(chosen, "-"), nil
}

// ValidatePairingCode checks that code is four lowercase words separated by
// hyphens, each 3 to 20 lowercase letters long.
func ValidatePairingCode(code string) bool {
	if code == "" {
		return false
	}
	words := strings.Split(strings.ToLower(code), "-")
	if len(words) != config.PairingCodeWordCount {
		return false
	}
	for _, word := range words {
		if !wordPattern.MatchString(word) {
			return false
		}
	}
	return true
}
