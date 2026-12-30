# SendCopy file transfer protocol

Files are encrypted on the sending device, as [end-to-end encryption](encryption-protocol.md) describes. This document is about how the relay carries them. The other commands of the relay are in the [backend README](../backend/README.md).

The Rust core implements the client side completely. Native clients use its commands (see [native apps](native-apps.md)) and never speak this protocol themselves.

## Transfer state

Clients connect with a direct WebSocket Socket.IO connection and sign in with their Ed25519 device identity. The sender chooses a UUID as transfer ID and saves it before the first offer, because the ID is what lets both devices continue after an interruption.

Phases: `offered`, `accepted`, `completed`, `cancelled`, `rejected`, `expired`. The receiver accepts explicitly.

Every state reply contains: `transferId, phase, senderDeviceId, receiverDeviceId, fileSize, route, transport, nextChunk, window, expiresAt, lanActive, epoch, stale, version`. The relay knows neither the name nor the hash of the file. While the relay does not carry the file, the reply also has `blocked` (the reason, see [Quota](#quota)) and `blockedText` (a sentence for people). The receiver also gets `lan {lease, sealed}` while a LAN attempt is open, and the sender gets `receipt` when the receiver has finished.

- `nextChunk` is the number of chunks the receiver has synced to disk, no matter whether they came over the relay or directly. So each way continues where the other one stopped. Chunks hold 256 KiB of the file, only the last one less. On the way each of them has 40 more bytes.
- `version` changes with every state change. `status` uses it to wait for the next change.
- `stale` tells the sender that the receiver has started again and cannot open the offer any more. The sender repeats `offer` with the same ID, sealed for the new key.
- `epoch` changes when the relay no longer has all buffered chunks, for example after a restart. The sender then sends again from `nextChunk`.

The relay stores metadata, the sealed offer, the receipt and `nextChunk`, never file contents. Chunks in flight are only in memory.

### Expiry

| Phase                                           | Ends after                                                                                                     |
| ----------------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| offered                                         | 2 minutes without an answer                                                                                    |
| accepted                                        | 10 minutes without progress, at most 12 hours. After the last chunk there is extra time to verify a large file |
| accepted, but the relay does not carry the file | 24 hours without progress, at most 7 days                                                                      |
| completed, cancelled, rejected, expired         | the state is kept for 1 hour, and with a receipt until the sender has it, at most 7 days |

### Routes

The offer names its route; there is no default.

- `paired`: both devices are in the same group. Leaving or removal ends the transfer, also if the device joins again.
- `known`: the receiver allows the sender (`allow-senders`). Deleting the entry ends the transfer.
- `one-time`: a claimed code with the same sender and receiver. One transfer ID uses it up.

The receiver decides by itself whether it asks its user. The relay does not know it.

## Commands

All commands have the prefix `transfer-v2-` and are answered by an ACK.

| Command        | Data                                                                        | Rule                                                                                                |
| -------------- | --------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------- |
| offer | transferId, targetDeviceId, fileSize, route, session, sealed, oneTimeCode? | Sender. Repeating the same offer is safe. `session` names the key of the receiver that opens it; an old one is refused with `stale_session` |
| list | none | Returns `{offers}`: everything that waits for this receiver, each with `sealed` and the card of its sender |
| status         | transferId, version?, waitMs?                                               | Either participant. With `version` it waits up to 25 s for a change                                 |
| accept, reject | transferId                                                                  | Receiver                                                                                            |
| cancel         | transferId                                                                  | Either participant                                                                                  |
| put            | transferId, chunkIndex, binary chunk                                        | Sender. Up to 16 chunks from `nextChunk` on, in parallel                                            |
| pull           | transferId, chunkIndex, waitMs?                                             | Receiver. Binary ACK; waits for a chunk that has not arrived                                        |
| ack            | transferId, nextChunk                                                       | Receiver, after syncing everything before `nextChunk`                                               |
| finish | transferId, receipt, failed? | Receiver, after publishing the verified file, or after it found out that the file is damaged |
| receipt-ack | transferId | Sender, after it has checked the receipt. The relay deletes it |
| relay-start    | transferId                                                                  | Sender, before it uses the relay. Refused with the reason if the relay does not carry the file      |
| lan-start | transferId, lease, sealed | Sender, at any point before the last chunk. Replaces an earlier attempt                             |
| lan-fallback   | transferId, lease                                                           | Either participant. Ends this LAN attempt; a newer one stays                                        |
| lan-ack        | transferId, nextChunk                                                       | Receiver, about once a second during a direct download, after syncing everything before `nextChunk` |
| usage          | none                                                                        | Any device. Returns `{groupBytes, groupLimit?, resetsAt}`                                           |

The event `transfer-v2-offers` (empty object) tells a receiver that its offer list changed. It is only a hint: `list` is the truth, and an offer that is missing there is over. The event `relay-usage-warning` has the reply of `usage` and goes to all devices of a group once a month, when the group has used 80 % of its quota.

### Refusals

A refused command returns `{success: false, code, error, retryAfterMs?}`. `error` is a sentence for people; clients decide by `code`:

`rejected`, `rate_limited`, `capacity`, `unauthenticated`, `invalid`, `state`, `conflict`, `storage`, `unavailable`, `not_authorized`, `stale_session`, `sender_busy`, `receiver_busy`, `claim_unavailable`, `too_large`, `quota_exceeded`, `relay_full`.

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

The sender may offer a direct connection for files of 5 MiB or more, and for every file that the relay does not carry. It listens on its private IPv4 addresses (at most 8), and the receiver tries all of them at the same time. LAN uses an authenticated GET, and the answer has the same encrypted chunks as over the relay. The relay passes the addresses on encrypted and only in its memory, so it does not learn them.

The receiver names the chunk at which it continues, and its index is part of the authentication. A nonce is valid once. A direct connection has no time limit, but it ends after 20 seconds without data.

If no address answers, or the attempt fails or is lost in a restart, the same transfer continues over the relay with the next missing chunk. If the relay does not carry the file, the sender offers a new direct connection every few seconds. After 10 minutes without a connection both cores stop with the reason, and the same command continues later. Both sides watch the transfer state and stop on revocation or cancellation. Bytes that were already delivered cannot be recalled.

## Publishing the file

The receiver writes each chunk to a hidden `.partial` file next to the destination after it has opened it, syncs the file, and compares the SHA-256 of the whole file. It then reserves the final name with an exclusive create and renames the partial file over its own reservation. This never overwrites an existing file and needs no hard links, so it works on exFAT and network volumes. If the name is taken, the transfer stops with `destination_exists` and can continue with another destination.

Then it signs a receipt, and only with this signature the sender shows the file as received. If the last answer is lost, the file is saved but the sender does not know it yet. Keep the ID and destination and repeat the command; it only confirms. The partial file is deleted when the transfer is over for good, and kept while it can continue.

## Deployment

Backend and native builds change together. The relay keeps no data for older protocol versions: it replaces an old database at startup and keeps only its traffic and its statistics. The hosted relay of SendCopy changes only when someone runs `backend/deploy/deploy.sh`, so run it together with a release of the apps.

## Rich clipboard bundle (SCCLIP01)

Clipboard content with formats is sent as a file whose offer says `clipboard`, and follows the same rules as a file. The relay cannot tell the two apart. The file starts with ASCII `SCCLIP01` and one count byte (1–4), then repeated records: one format ID (1 UTF-8 text, 2 RTF, 3 UTF-8 HTML, 4 PNG), a four-byte unsigned big-endian length, and the bytes. Unknown or duplicate types, trailing bytes, malformed lengths, invalid UTF-8 and a wrong PNG signature are refused. Maximum 16 MiB per format, 32 MiB in total. No path is encoded; the Rust core creates its output files in a private directory of the host and never overwrites.

`pack_clipboard_bundle` and `unpack_clipboard_bundle` are local core commands. Received content is copied to the OS clipboard only when the user asks for it. Plain text goes as a sealed message instead.
