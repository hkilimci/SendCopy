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
	TransferMaxLifetime = 7 * 24 * time.Hour
	// DirectTransferTimeout replaces it while the relay may not carry the file,
	// so that both devices have time to come back to the same network.
	DirectTransferTimeout = 24 * time.Hour
	// VerifyRate is the slowest expected speed in bytes per second at which a
	// receiver checks a complete file. It makes no progress meanwhile.
	VerifyRate = 20 * 1024 * 1024
	// TransferReceiptRetention keeps terminal states readable, so a peer that
	// lost the last reply can still learn the outcome.
	TransferReceiptRetention = time.Hour
	// SignedReceiptRetention is how long the receipt of a complete file waits
	// for a sender that is offline.
	SignedReceiptRetention = 7 * 24 * time.Hour

	// MaxFileSize only rejects nonsense. The real limit of a direct transfer is
	// the free space of the receiver.
	MaxFileSize = int64(1) << 40 // 1 TB
	// MaxRelayFileSize is the largest file that may use the relay.
	MaxRelayFileSize = int64(50) << 30 // 50 GB
	ChunkSize        = 256 * 1024      // 256KB
	// ChunkOverhead is what an encrypted chunk is longer than its part of the
	// file: the nonce and the tag.
	ChunkOverhead = 40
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

	// TransferMaxRows limits how many finished transfers the relay remembers.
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
	OneTimeClaimValidity      = 10 * time.Minute
	OneTimeTransferCodeLength = 6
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

// KnownDevices is how many devices one device can save.
const KnownDevices = 50

// WebSocket settings.
const MaxHTTPBufferSize = 512 * 1024 // 512KB - Safe for 256KB chunks + overhead

// Pairing settings.
const (
	PairingCodeWordCount      = 4
	MaxCodeGenerationAttempts = 10
	// JoinRequestValidity is how long a device waits until somebody opens its
	// request to join.
	JoinRequestValidity     = time.Hour
	MaxJoinRequestsPerGroup = 10
	// MaxQRRequestsPerDevice is how many devices may ask the one that shows a QR
	// code at the same time. Only one of them has scanned it.
	MaxQRRequestsPerDevice = 4
	// MaxListedRequests keeps the answer small, whoever asks how often.
	MaxListedRequests = 20
	// MeetingValidity is how long two devices have to finish a meeting.
	MeetingValidity = 2 * time.Minute
	// MaxMeetingMessage limits each message of a meeting.
	MaxMeetingMessage = 2 * 1024
	// AnswerValidity is how long a device may answer a message.
	AnswerValidity = 24 * time.Hour
	// MostUnsent is how many bytes may wait for a slow connection. A device that
	// goes on asking without reading loses its connection.
	MostUnsent = 16 * 1024 * 1024
	// GroupPageRecords is how many records of a member log one answer has, and
	// GroupUploadRecords how many fit into one message of a device.
	GroupPageRecords   = 500
	GroupUploadRecords = 1000
	// MaxCardLength and MaxSealedOffer limit what the relay stores.
	MaxCardLength  = 1024
	MaxSealedOffer = 8 * 1024
)

// IdentityRetention is how long the relay remembers a device that does not come
// back, and a group in which nobody is left.
const IdentityRetention = 365 * 24 * time.Hour

// Settings of the log of finished transfers, which exists only on a relay with
// an admin token.
const (
	TransferLogRetention = 365 * 24 * time.Hour
	TransferLogMaxRows   = 200000
	// AdminTokenMinLength is the shortest token that nobody can guess.
	AdminTokenMinLength = 32
)

// Limit describes a fixed-window rate limit.
type Limit struct {
	Window time.Duration
	Max    int
}

// HTTPLimits are per-IP HTTP endpoint limits.
var HTTPLimits = map[string]Limit{
	"health": {Window: 60 * time.Second, Max: 120},
	// Only requests without the right token count.
	"adminApi": {Window: 60 * time.Second, Max: 30},
}

// AddLimit is how often devices can be added to one group. Without it a member
// could fill the log, and then nobody can join any more. It counts for the
// group, because a member can add as many invented devices as it likes.
var AddLimit = Limit{Window: time.Hour, Max: 20}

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
	"v2Offer":       {Window: 60 * time.Second, Max: 120},
	"v2List":        {Window: 60 * time.Second, Max: 600},
	"v2Control":     {Window: 60 * time.Second, Max: 600},
	"v2put":         {Window: 60 * time.Second, Max: 60000},
	"v2pull":        {Window: 60 * time.Second, Max: 60000},
	"v2usage":       {Window: 60 * time.Second, Max: 60},
	"v2ack":         {Window: 60 * time.Second, Max: 60000},
	"v2status":      {Window: 60 * time.Second, Max: 10000},
	"authChallenge": {Window: 60 * time.Second, Max: 5},
	"authResponse":  {Window: 60 * time.Second, Max: 5},
	"announce":      {Window: 60 * time.Second, Max: 20},
	"allowSenders":  {Window: 60 * time.Second, Max: 60},
	"peers":         {Window: 60 * time.Second, Max: 300},
	"groupRead":     {Window: 60 * time.Second, Max: 300},
	"groupAppend":   {Window: 60 * time.Second, Max: 60},
	"groupCreate":   {Window: time.Hour, Max: 10},
	"createCode":    {Window: 60 * time.Second, Max: 10},
	"claimCode":     {Window: 60 * time.Second, Max: 3},
	"meetAsk":       {Window: 60 * time.Second, Max: 10},
	"meetRequests":  {Window: 60 * time.Second, Max: 300},
	"meetMessage":   {Window: 60 * time.Second, Max: 60},
	// A text for a whole group is one message for each member, and each of them
	// answers.
	"message": {Window: 60 * time.Second, Max: 300},
	"ping":    {Window: 60 * time.Second, Max: 60},
}

// SocketIPLimits are IP-based limits for security-sensitive socket events.
var SocketIPLimits = map[string]Limit{
	"authChallenge": {Window: 60 * time.Second, Max: 30},
	"authResponse":  {Window: 60 * time.Second, Max: 30},
	"allowSenders":  {Window: 60 * time.Second, Max: 300},
	"groupRead":     {Window: 60 * time.Second, Max: 1200},
	"groupAppend":   {Window: 60 * time.Second, Max: 300},
	"groupCreate":   {Window: time.Hour, Max: 60},
	"createCode":    {Window: 60 * time.Second, Max: 60},
	"claimCode":     {Window: 60 * time.Second, Max: 20},
	"meetAsk":       {Window: 60 * time.Second, Max: 30},
	"v2Offer":       {Window: 60 * time.Second, Max: 600},
	"message":       {Window: 60 * time.Second, Max: 1800},
}
