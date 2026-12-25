package pairing

import (
	"strings"
	"testing"
)

func TestWordlistMatchesPattern(t *testing.T) {
	if len(wordlist) == 0 {
		t.Fatal("embedded wordlist is empty")
	}
	for _, word := range wordlist {
		if !wordPattern.MatchString(word) {
			t.Fatalf("wordlist contains invalid word %q", word)
		}
		if strings.Contains(word, "-") {
			t.Fatalf("wordlist contains hyphenated word %q", word)
		}
	}
}

func TestGeneratePairingCodeAlwaysValid(t *testing.T) {
	for i := 0; i < 500; i++ {
		code, err := GeneratePairingCode()
		if err != nil {
			t.Fatalf("generate: %v", err)
		}
		if !ValidatePairingCode(code) {
			t.Fatalf("generated code failed validation: %q", code)
		}
		words := strings.Split(code, "-")
		if len(words) != 4 {
			t.Fatalf("expected 4 words, got %q", code)
		}
		seen := map[string]bool{}
		for _, word := range words {
			if seen[word] {
				t.Fatalf("duplicate word in %q", code)
			}
			seen[word] = true
		}
	}
}

func TestValidatePairingCode(t *testing.T) {
	valid := []string{"apple-river-cloud-music", "ABCD-RIVER-CLOUD-MUSIC"}
	for _, code := range valid {
		if !ValidatePairingCode(code) {
			t.Fatalf("expected valid: %q", code)
		}
	}
	invalid := []string{"", "apple-river-cloud", "apple-river-cloud-music-extra", "drop-down-river-cloud-music", "ab-river-cloud-music", "apple_river_cloud_music"}
	for _, code := range invalid {
		if ValidatePairingCode(code) {
			t.Fatalf("expected invalid: %q", code)
		}
	}
}
