// Package crypto provides cryptography utilities for device authentication.
package crypto

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"strconv"
	"time"

	"sendcopy-backend/internal/config"
)

// GenerateChallenge creates a random base64-encoded challenge.
func GenerateChallenge() (string, error) {
	randomBytes := make([]byte, config.PublicKeyLength)
	if _, err := rand.Read(randomBytes); err != nil {
		return "", err
	}
	timestamp := strconv.FormatInt(time.Now().UnixMilli(), 10)
	combined := append([]byte(timestamp+":"), randomBytes...)
	return base64.StdEncoding.EncodeToString(combined), nil
}

// VerifySignature verifies an Ed25519 signature over challenge.
func VerifySignature(challenge, signatureBase64, publicKeyBase64 string) bool {
	signature, err := base64.StdEncoding.DecodeString(signatureBase64)
	if err != nil {
		return false
	}
	publicKeyBytes, err := base64.StdEncoding.DecodeString(publicKeyBase64)
	if err != nil {
		return false
	}
	if len(publicKeyBytes) != config.PublicKeyLength {
		return false
	}
	if len(signature) != ed25519.SignatureSize {
		return false
	}
	return ed25519.Verify(ed25519.PublicKey(publicKeyBytes), []byte(challenge), signature)
}

// CreateDeviceFingerprint creates a fingerprint in the form "deviceId:hexSuffix".
func CreateDeviceFingerprint(deviceID, publicKeyBase64 string) string {
	publicKeyBytes, err := base64.StdEncoding.DecodeString(publicKeyBase64)
	if err != nil {
		return deviceID
	}
	suffix := publicKeyBytes
	if len(suffix) > config.FingerprintSuffixLength {
		suffix = suffix[:config.FingerprintSuffixLength]
	}
	return deviceID + ":" + hex.EncodeToString(suffix)
}

// IsCorrectPublicKeyLength reports whether the base64 value decodes to a
// valid 32-byte Ed25519 public key.
func IsCorrectPublicKeyLength(publicKeyBase64 string) bool {
	publicKeyBytes, err := base64.StdEncoding.DecodeString(publicKeyBase64)
	if err != nil {
		return false
	}
	return len(publicKeyBytes) == config.PublicKeyLength
}
