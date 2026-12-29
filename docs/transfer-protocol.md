# SendCopy V2 file transfer protocol

V2 is the only file protocol. Authentication, groups, text clipboard, known devices, one-time codes and MCP are separate control APIs, described in the [backend README](../backend/README.md). If the authentication challenge push is lost, `get-auth-challenge` returns the existing unexpired challenge without resetting it.

The Rust core implements the client side completely. Native clients use its commands (see [native apps](native-apps.md)) and never speak this protocol themselves.

## Transfer state

Clients connect with a direct WebSocket Socket.IO connection and authenticate with their stable Ed25519 device identity. The sender chooses a UUID as transfer ID and saves it before the first offer, because the ID is what lets both devices continue after an interruption.

Phases: `offered`, `accepted`, `completed`, `cancelled`, `rejected`, `expired`. The receiver accepts explicitly.

Every state reply contains: `transferId, phase, senderDeviceId, senderDeviceName, receiverDeviceId, fileName, fileSize, sha256, route, transport, nextChunk, window, expiresAt, lanActive, epoch, version`. While the relay does not carry the file, the reply also has `blocked` (the reason, see [Quota](#quota)) and `blockedText` (a sentence for people). The receiver also gets `lan {transferId, addresses, token, sha256, lease}` while a LAN attempt is open.

- `nextChunk` is the number of chunks the receiver has synced to disk, no matter whether they came over the relay or directly. So each way continues where the other one stopped. Chunks are 256 KiB; only the last one is shorter.
- `version` changes with every state change. `status` uses it to wait for the next change.
- `epoch` changes when the relay no longer has all buffered chunks, for example after a restart. The sender then sends again from `nextChunk`.

The relay stores metadata and `nextChunk`, never file contents. Chunks in flight are only in memory.

### Expiry

| Phase | Ends after |
|---|---|
| offered | 2 minutes without an answer |
| accepted | 10 minutes without progress, at most 12 hours. After the last chunk there is extra time to verify a large file |
| accepted, but the relay does not carry the file | 24 hours without progress, at most 7 days |
| completed, cancelled, rejected, expired | the receipt is kept for 1 hour |

### Routes

The offer names its route; there is no default.

- `paired`: both devices are in the same group. The receiver accepts without asking its user. Leaving or removal ends the transfer.
- `known`: the receiver's known-device entry for the sender allows files. Deleting the entry or a stricter policy ends the transfer, independent of the group. With the action `ask` the user of the receiver decides, and with `allow` the receiver accepts by itself.
- `one-time`: a claimed file code with the same sender, receiver, name and size. One transfer ID reserves the code. Completion consumes it.

Each offer that the receiver lists has `needsApproval`. It is false for `paired`, and for `known` with the action `allow`. The receiver still sends its accept, but without asking its user. A client asks when the field is missing.

## Commands

All commands have the prefix `transfer-v2-` and are answered by an ACK.

| Command | Data | Rule |
|---|---|---|
| offer | transferId, targetDeviceId, fileName, fileSize, sha256, route, oneTimeCode? | Sender. Repeating the same offer is safe |
| list | none | Returns `{offers}`: everything that waits for this receiver |
| status | transferId, version?, waitMs? | Either participant. With `version` it waits up to 25 s for a change |
| accept, reject | transferId | Receiver |
| cancel | transferId | Either participant |
| put | transferId, chunkIndex, binary chunk | Sender. Up to 16 chunks from `nextChunk` on, in parallel |
| pull | transferId, chunkIndex, waitMs? | Receiver. Binary ACK; waits for a chunk that has not arrived |
| ack | transferId, nextChunk | Receiver, after syncing everything before `nextChunk` |
| finish | transferId, sha256 | Receiver, after publishing the verified file |
| reattach | pairingCode | Joins this connection to an existing membership; never creates one |
| relay-start | transferId | Sender, before it uses the relay. Refused with the reason if the relay does not carry the file |
| lan-start | transferId, lease, addresses, token, sha256 | Sender, at any point before the last chunk. Replaces an earlier attempt |
| lan-fallback | transferId, lease | Either participant. Ends this LAN attempt; a newer one stays |
| lan-ack | transferId, nextChunk | Receiver, about once a second during a direct download, after syncing everything before `nextChunk` |
| usage | none | Any device. Returns `{groupBytes, groupLimit?, resetsAt}` |

The event `transfer-v2-offers` (empty object) tells a receiver that its offer list changed. It is only a hint: `list` is the truth, and an offer that is missing there is over. The event `relay-usage-warning` has the reply of `usage` and goes to all devices of a group once a month, when the group has used 80 % of its quota.

### Refusals

A refused command returns `{success: false, code, error, retryAfterMs?}`. `error` is a sentence for people; clients decide by `code`:

`rejected`, `rate_limited`, `capacity`, `unauthenticated`, `invalid`, `state`, `conflict`, `storage`, `unavailable`, `not_authorized`, `membership_unavailable`, `sender_busy`, `receiver_busy`, `claim_unavailable`, `sender_offline`, `too_large`, `quota_exceeded`, `relay_full`.

`retryAfterMs` means that the same command works later. The Rust core waits and repeats on its own.

### Limits

16 open transfers per sender, 16 waiting offers per receiver, 64 open transfers per IP address and 4096 in total. The relay carries files up to 50 GiB. Larger files only go directly, and there the free space of the receiver is the limit. A receiver can pull each chunk about twice, so that repeated pulls do not cost without end. All buffered chunks share 64 MiB; under pressure the relay drops chunks, and their sender sends them again. It also drops the chunks of a transfer that made no progress for 1 minute.

### Quota

A relay can limit the file traffic of a month. `backend/README.md` has the settings; without them there is no limit.

- Each chunk that goes out to a receiver counts for the device that sent it. The usage of a group is the sum of its present devices, so a new group does not start from zero. A device without a group has its own quota. The sender pays on every route.
- Text and direct transfers do not count.
- Before the first chunk the relay checks that the whole rest of the file fits, and reserves it. So the quota never stops a file halfway.
- `blocked` is `too_large` for files over 50 GiB, `quota_exceeded` when the group has used its quota, and `relay_full` when all devices together have used the quota of the relay. Such a transfer stays open and waits for a direct connection.

## LAN

The sender may offer a direct connection for files of 5 MiB or more, and for every file that the relay does not carry. It listens on its private IPv4 addresses (at most 8), and the receiver tries all of them at the same time. LAN uses a nonce-authenticated GET, XChaCha20 encryption and authenticated SHA-256 metadata. Address and token exist only in the relay's memory and are only given to the receiver. This is not end-to-end encryption against the relay.

The receiver names the offset at which it continues, and the offset is part of the authentication. A nonce is valid once. A direct connection has no time limit, but it ends after 20 seconds without data.

If no address answers, or the attempt fails or is lost in a restart, the same transfer continues over the relay with the next missing chunk. If the relay does not carry the file, the sender offers a new direct connection every few seconds. After 10 minutes without a connection both cores stop with the reason, and the same command continues later. Both sides watch the transfer state and stop on revocation or cancellation. Bytes that were already delivered cannot be recalled.

## Publishing the file

The receiver writes to a hidden `.partial` file next to the destination, syncs it, and compares the SHA-256 of the whole file. It then reserves the final name with an exclusive create and renames the partial file over its own reservation. This never overwrites an existing file and needs no hard links, so it works on exFAT and network volumes. If the name is taken, the transfer stops with `destination_exists` and can continue with another destination.

If the final ACK is lost, the file is saved but the sender does not know it yet. Keep the ID and destination and repeat the command; it only confirms. The partial file is deleted when the transfer is over for good, and kept while it can continue.

## Deployment

Backend and native builds change together. The relay keeps no data for older protocol versions: an old transfer table is replaced at startup. The hosted relay of SendCopy changes only when someone runs `backend/deploy/deploy.sh`, so run it together with a release of the apps.

## Rich clipboard bundle (SCCLIP01)

Clipboard content with formats is sent as an ordinary V2 file named `sendcopy-clipboard.scclip` and follows the same rules as a file. The file starts with ASCII `SCCLIP01` and one count byte (1–4), then repeated records: one format ID (1 UTF-8 text, 2 RTF, 3 UTF-8 HTML, 4 PNG), a four-byte unsigned big-endian length, and the bytes. Unknown or duplicate types, trailing bytes, malformed lengths, invalid UTF-8 and a wrong PNG signature are refused. Maximum 16 MiB per format, 32 MiB in total. No path is encoded; the Rust core creates its output files in a private directory of the host and never overwrites.

`pack_clipboard_bundle` and `unpack_clipboard_bundle` are local core commands. Received content is copied to the OS clipboard only when the user asks for it. Short text can also use the `sync-clipboard` control message.
