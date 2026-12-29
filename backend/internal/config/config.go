// Package config holds the global constants and configuration settings for
// the SendCopy backend.
package config

import "time"

// Transfer settings.
const (
	// TransferOfferTimeout bounds how long an unanswered offer of a file or a
	// text stays valid.
	TransferOfferTimeout = 2 * time.Minute
	// TransferTimeout is the idle deadline of an accepted transfer. Receiver
	// progress renews it, up to TransferMaxLifetime after the offer.
	TransferTimeout     = 10 * time.Minute
	TransferMaxLifetime = 12 * time.Hour
	// DirectTransferTimeout and DirectMaxLifetime replace them while the relay
	// may not carry the file, so that both devices have time to come back to
	// the same network.
	DirectTransferTimeout = 24 * time.Hour
	DirectMaxLifetime     = 7 * 24 * time.Hour
	// VerifyRate is the slowest expected speed in bytes per second at which a
	// receiver checks a complete file. It makes no progress meanwhile.
	VerifyRate = 20 * 1024 * 1024
	// TransferReceiptRetention keeps terminal states readable, so a peer that
	// lost the last reply can still learn the outcome.
	TransferReceiptRetention = time.Hour

	// MaxFileSize only rejects nonsense. The real limit of a direct transfer is
	// the free space of the receiver.
	MaxFileSize = int64(1) << 40 // 1 TB
	// MaxRelayFileSize is the largest file that may use the relay.
	MaxRelayFileSize = int64(50) << 30 // 50 GB
	ChunkSize        = 256 * 1024      // 256KB
	// TransferWindow is how many chunks past the receiver's durable cursor may
	// be in flight. It decouples throughput from the round-trip time.
	TransferWindow = 16
	// TransferBufferBudget caps chunk bytes held in memory for all transfers.
	TransferBufferBudget = int64(64 * 1024 * 1024)
	// TransferIdleBuffer is how long the chunks of a transfer without any
	// progress stay in memory. The sender stages them again later.
	TransferIdleBuffer = time.Minute
	// TransferMaxWait bounds how long a status or pull request is parked.
	TransferMaxWait = 25 * time.Second

	TransferMaxRows              = 100000
	TransferMaxOpen              = 4096
	TransferMaxOpenPerIP         = 64
	TransferMaxOpenPerSender     = 16
	TransferMaxOffersPerReceiver = 16
)

// One-time transfer settings.
const (
	OneTimeTransferValidity = 60 * time.Second
	// OneTimeClaimValidity is how long a claimed code waits for the creator to
	// prepare the file and offer it.
	OneTimeClaimValidity           = 10 * time.Minute
	OneTimeTransferCodeLength      = 6
	OneTimeTransferMaxFailedClaims = 5
	OneTimeTransferLockDuration    = 5 * time.Minute
)

// Authentication settings.
const (
	AuthChallengeTimeout = 30 * time.Second
	// MaxPendingConnections caps unauthenticated Socket.IO connections.
	MaxPendingConnections = 1000
	// MaxPendingConnectionsPerIP caps unauthenticated connections per IP.
	MaxPendingConnectionsPerIP = 32
	// MaxClaimFailuresGlobal bounds one-time code claim failures globally
	// per window to slow distributed guessing.
	MaxClaimFailuresGlobal = 100
)

// Device limits.
type DeviceLimits struct {
	GroupDevices int
	KnownDevices int
}

const DefaultSubscriptionType = "free"

var DeviceLimitsByType = map[string]DeviceLimits{
	"free": {GroupDevices: 5, KnownDevices: 50},
}

// WebSocket settings.
const MaxHTTPBufferSize = 512 * 1024 // 512KB - Safe for 256KB chunks + overhead

// Pairing settings.
const (
	PairingCodeWordCount = 4
	// PairingJoinWindow is how long new devices can join with a pairing code.
	// Members stay paired; any of them can open the window again.
	PairingJoinWindow         = 10 * time.Minute
	MaxCodeGenerationAttempts = 10
	// JoinRequestValidity is how long a device waits for the approval of a
	// member, and how long an approval waits for the device.
	JoinRequestValidity     = time.Hour
	MaxJoinRequestsPerGroup = 10
)

// ContactRetention is how long two devices that exchanged a one-time code can
// save each other as known devices.
const ContactRetention = 30 * 24 * time.Hour

// Settings of the log of finished transfers, which exists only on a relay with
// an admin token.
const (
	TransferLogRetention = 365 * 24 * time.Hour
	TransferLogMaxRows   = 200000
	// AdminTokenMinLength is the shortest token that nobody can guess.
	AdminTokenMinLength = 32
)

// Cryptography settings.
const (
	PublicKeyLength         = 32
	FingerprintSuffixLength = 8
)

// Limit describes a fixed-window rate limit.
type Limit struct {
	Window time.Duration
	Max    int
}

// HTTPLimits are per-IP HTTP endpoint limits.
var HTTPLimits = map[string]Limit{
	"groupInfo": {Window: 60 * time.Second, Max: 30},
	"health":    {Window: 60 * time.Second, Max: 120},
	"mcpApi":    {Window: 60 * time.Second, Max: 60},
	// Only requests without the right token count.
	"adminApi": {Window: 60 * time.Second, Max: 30},
}

// OneTimeTransferClaimIdentityLimit limits claim attempts per IP + device identity.
var OneTimeTransferClaimIdentityLimit = Limit{Window: 60 * time.Second, Max: 3}

// OneTimeTransferGlobalClaimLimit bounds claim failures across all clients.
var OneTimeTransferGlobalClaimLimit = Limit{Window: 60 * time.Second, Max: MaxClaimFailuresGlobal}

// OneTimeTransferRetentionGrace is how long expired or completed one-time
// transfers remain after expiry before cleanup purges them. Prompt purging
// keeps the retained-row count bounded.
const OneTimeTransferRetentionGrace = 5 * time.Minute

// SocketLimits are per-socket WebSocket event limits.
var SocketLimits = map[string]Limit{
	"v2Offer":   {Window: 60 * time.Second, Max: 120},
	"v2List":    {Window: 60 * time.Second, Max: 600},
	"v2Control": {Window: 60 * time.Second, Max: 600},
	"v2put":     {Window: 60 * time.Second, Max: 60000},
	"v2pull":    {Window: 60 * time.Second, Max: 60000},
	"v2usage":   {Window: 60 * time.Second, Max: 60},
	"v2ack":     {Window: 60 * time.Second, Max: 60000},
	"v2status":  {Window: 60 * time.Second, Max: 10000},
	// CRITICAL: Authentication & Security-Sensitive Events
	"authChallenge":             {Window: 60 * time.Second, Max: 5},
	"authResponse":              {Window: 60 * time.Second, Max: 5},
	"claimOneTimeTransfer":      {Window: 60 * time.Second, Max: 3},
	"generatePairingCode":       {Window: 60 * time.Second, Max: 3},
	"openPairing":               {Window: 60 * time.Second, Max: 10},
	"getJoinRequests":           {Window: 60 * time.Second, Max: 120},
	"answerJoinRequest":         {Window: 60 * time.Second, Max: 20},
	"getJoinState":              {Window: 60 * time.Second, Max: 30},
	"cancelJoinRequest":         {Window: 60 * time.Second, Max: 10},
	"getContacts":               {Window: 60 * time.Second, Max: 120},
	"pairDevice":                {Window: 60 * time.Second, Max: 5},
	"leaveGroup":                {Window: 60 * time.Second, Max: 3},
	"removeDevice":              {Window: 60 * time.Second, Max: 3},
	"removeDeviceStatus":        {Window: 60 * time.Second, Max: 20},
	"generateApiKey":            {Window: 60 * time.Second, Max: 5},
	"listApiKeys":               {Window: 60 * time.Second, Max: 30},
	"deleteApiKey":              {Window: 60 * time.Second, Max: 10},
	"createOneTimeFile":         {Window: 60 * time.Second, Max: 10},
	"oneTimeStatus":             {Window: 60 * time.Second, Max: 60},
	"addKnownDevice":            {Window: 60 * time.Second, Max: 10},
	"syncClipboard":             {Window: 60 * time.Second, Max: 30},
	"deleteClipboardItem":       {Window: 60 * time.Second, Max: 30},
	"updateDeviceInfo":          {Window: 60 * time.Second, Max: 10},
	"getKnownDevices":           {Window: 60 * time.Second, Max: 120},
	"checkKnownDevice":          {Window: 60 * time.Second, Max: 60},
	"updateKnownDeviceSettings": {Window: 60 * time.Second, Max: 20},
	"deleteKnownDevice":         {Window: 60 * time.Second, Max: 20},
	"clipboardAccept":           {Window: 60 * time.Second, Max: 20},
	"clipboardReject":           {Window: 60 * time.Second, Max: 20},
	"ping":                      {Window: 60 * time.Second, Max: 60},
}

// SocketIPLimits are IP-based limits for security-sensitive socket events.
var SocketIPLimits = map[string]Limit{
	"authChallenge":             {Window: 60 * time.Second, Max: 30},
	"authResponse":              {Window: 60 * time.Second, Max: 30},
	"claimOneTimeTransfer":      {Window: 60 * time.Second, Max: 20},
	"generatePairingCode":       {Window: 60 * time.Second, Max: 10},
	"openPairing":               {Window: 60 * time.Second, Max: 30},
	"pairDevice":                {Window: 60 * time.Second, Max: 20},
	"leaveGroup":                {Window: 60 * time.Second, Max: 20},
	"removeDevice":              {Window: 60 * time.Second, Max: 20},
	"generateApiKey":            {Window: 60 * time.Second, Max: 30},
	"createOneTimeFile":         {Window: 60 * time.Second, Max: 60},
	"v2Offer":                   {Window: 60 * time.Second, Max: 600},
	"updateKnownDeviceSettings": {Window: 60 * time.Second, Max: 120},
	"deleteKnownDevice":         {Window: 60 * time.Second, Max: 120},
	"syncClipboard":             {Window: 60 * time.Second, Max: 180},
	"deleteClipboardItem":       {Window: 60 * time.Second, Max: 180},
	"clipboardAccept":           {Window: 60 * time.Second, Max: 120},
	"clipboardReject":           {Window: 60 * time.Second, Max: 120},
}
