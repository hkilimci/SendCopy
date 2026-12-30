# SendCopy end-to-end encryption

Status: the Rust core and the relay implement all of it. The apps do not use it yet. They will show codes and numbers and ask the user; keys never leave the core. The plan with the steps is in [auto-send-plani.md](auto-send-plani.md).

## Goals

- Only the sender and the receiver can read texts, images, files and file names.
- The relay cannot change content, replay it, add a device to a group, or act as another device.
- Every value from the relay is a hint. The core of the receiver decides who the sender is, whether it may send, and whether the user is asked.

Not protected: who sends to whom, when, how much and on which way; the exact size of a file; device names and platforms; IP addresses; who is in a group and who added whom; which devices met and which may send to each other; which messages are only receipts; when an app starts. The relay can always delay or drop something. A stolen and unlocked device is a member until another member removes it.

## Notation

- `LP(x)` is the length of `x` as a 4-byte big-endian number, then `x`.
- `T(name, a, b, …)` is `LP("sendcopy/e2e/1/" + name) ‖ LP(a) ‖ LP(b) ‖ …`. Each name has a fixed number of fields. Numbers are 8-byte big-endian. Texts are UTF-8. Words such as actions, routes and results are ASCII.
- `H` is SHA-256. `HKDF(k, info)` is HKDF-SHA256 with 32 bytes of output and no salt.
- `Sign(d, m)` is Ed25519 with the identity key of device `d`. Everybody who verifies a signature, also the relay, refuses keys and `R` values of small order.
- A **signed object** is `LP(T(…)) ‖ LP(signature)`, where the signature covers `T(…)`. Cards, session announcements and records are signed objects. Other messages contain, hash and commit to the whole signed object.
- A parser refuses a wrong name, a wrong number of fields, a wrong length of a fixed field, an unknown word, and bytes that are left over. It works on the exact bytes that arrived and never builds them again from JSON.
- `random(n)` comes from the random generator of the operating system.

## Keys and names

| Key | Made from | Lifetime | Use |
|---|---|---|---|
| Seed | `random(32)` | device | Source of the identity key |
| Identity key (Ed25519) | HMAC-SHA256(seed, `T("identity")`) | device | Signs everything in this document |
| Session key (X25519) | `random(32)` | one start of the app, at most 24 hours | Content is sealed to it |
| File key | `random(32)` | one transfer | Chunks and direct connection |

**Device ID.** The first 16 bytes of `H(T("device-id", identity public key))`, written as a UUID. It is only for routing. Trust always refers to the full public key.

**Login.** The device answers the challenge of the relay with its identity public key and `Sign(self, T("relay-login", relay origin, challenge))`. The relay knows its own origins from its settings (`RELAY_ORIGINS`) and refuses others, so no relay can forward the challenge of another one. The device ID follows from the key. Card and session announcement come with the login.

**Card.** The signed object `T("card", identity public key, name, platform, version)`. A higher version replaces the name. An app shows the name from the verified card and never a name from the relay.

**Session announcement.** The signed object `T("session", identity public key, session public key, counter)`. A device sends it after each login and after a new session key. `counter` is the larger one of the current time in milliseconds and the last counter plus 1. The device stores the counter before it uses it. A sender keeps the announcement with the highest counter. The relay gives an announcement only to members of the same group, to devices that may send to this one, and with each message to its receiver, which needs it for the receipt.

A session key lives only in memory. After 24 hours or 100,000 messages the device makes a new one and keeps the old private key for 10 more minutes.

## Sealed message

Everything between two devices after their meeting is a sealed message for exactly one receiver.

```
header = T("message", message ID (16 random bytes), sender public key, receiver public key,
           receiver session public key, route, group ID, log head)
enc, ct = HPKE base mode, DHKEM(X25519, HKDF-SHA256), HKDF-SHA256, ChaCha20Poly1305
          Seal(receiver session public key, info = T("hpke"), aad = header, pad(body))
sig     = Sign(sender, T("message-signature", header, enc, ct))
message = LP(header) ‖ LP(enc) ‖ LP(ct) ‖ LP(sig)
```

`route` is `group`, `known` or `one-time`. The log head is the hash of the last record that the sender knows. Only `group` has a group ID and a log head, the other routes carry 32 zero bytes in both. `pad` adds the byte `0x80` and zeros up to the next Padmé size, at least 256 bytes.

The receiver checks in this order and drops the message at the first failure:

1. The receiver public key is its own, and it still has the private key of the named session.
2. The signature is valid.
3. `group` only: the group ID is that of its own group. A late message of an earlier group ends here. If it does not know the log head, it reads the log from the relay, once for each message.
4. The sender may use the route: a member of its own log (`group`), a saved device (`known`), or the host of its open one-time meeting (`one-time`). A receipt needs no permission: it is accepted if it answers a message that this device sent to that key.
5. `group` only: the log head is now in its own log. If not, see [Conflicts](#conflicts).
6. It has not seen the message ID under this session key. It remembers the ID now, before it does anything else. For an ID that it has seen, it only sends the last receipt again.
7. HPKE opens the content, and the padding and the body are well-formed.

A sender seals a message for a group once for each other member of its log that is connected. A group has at most 5 devices. It names the session key to the relay, which refuses a message for an old one. So the sender can seal again without the danger that a text shows twice.

| Body | Allowed on |
|---|---|
| `T("text", text)`, at most 400,000 bytes | `group`, `known` |
| `T("code", code, sender of the code, app)` | `group` |
| `T("offer", …)`, see [Files](#files) | `group`, `known`, `one-time` for one transfer ID from the host |
| `T("receipt", message ID, result)` | all |

The result of a receipt is `received`, `waiting`, `accepted` or `declined`. A receipt is never answered. Without a receipt after 15 seconds the sender tells its user that the message may not have arrived.

## Meeting

Two devices meet once and then know each other's identity key. The *host* is a member of a group or the sender of a one-time file. The *guest* enters or scans the code. `purpose` is `join` or `transfer`. The guest makes a random 16-byte meeting ID. The relay only forwards the messages.

- A device takes part in one meeting at a time, and never in one with its own identity key.
- A device leaves its group before it joins another one.
- With the purpose `transfer`, group ID and log head are 32 zero bytes.
- The code is in its normal form: the four words in lower case with `-` between them, or the six digits.
- A meeting ends without a result 2 minutes after M2 or Q1, at the first failed check, when a user cancels, or when the connection is lost. After M5 or Q3 it is too late to cancel, because the guest may be a member already.
- For a host that sent M2 and a guest that sent M3, every end without a result is a failure. After three failures within 10 minutes the device waits until the 10 minutes are over. A new try always needs an action of the user.
- A one-time code allows one meeting.
- After the meeting both sides use the newest session announcement that the relay has, because the one from the meeting can be old.
- The one-time relationship ends with its transfer, or when the guest starts again before it said yes. Then the users need a new code. "Yes" is the moment when the transfer is stored, not the press of the button.

### With a typed code

The relay knows the code, so the code proves nothing.

| | From | Content |
|---|---|---|
| M1 | guest | `T("meet-commit", purpose, meeting ID, H(T("commit", purpose, meeting ID, code, card, session announcement, nonce G)))` |
| M2 | host | `T("meet-host", purpose, meeting ID, code, card, session announcement, nonce H, group ID, log head)` |
| M3 | guest | `T("meet-guest", meeting ID, card, session announcement, nonce G)` |
| M4 | host | `Sign(host, T("meet-confirm-host", TH))` |
| M5 | guest | `Sign(guest, T("meet-confirm-guest", TH))` |

Nonces are `random(32)`. `TH = H(T("transcript", M1, M2, nonce G))`; M1 already commits to the rest of M3. The security number is the first 8 bytes of `H(T("number", TH))` modulo 1,000,000, always shown with six digits.

1. M1 for a group reaches every member that is online and waits there for up to an hour. A member sends M2 only after its user opened the request. For a one-time code the host sends M2 when the code is claimed, because its user has just created it.
2. The guest takes the first M2 of its meeting and ignores all others. The relay tells the other members that the request was answered; for them this is not a failure. The guest sends M3 and shows the number.
3. The host compares M3 with the commitment. Its user types the number that the guest shows. The host shows nothing that helps. If the typed number is its own, it shows "accepted" and sends M4.
4. The guest checks M4 and asks its user whether the other device accepted the number. Only after the yes it trusts the key of the host and sends M5.
5. The host checks M5. Only now it trusts the key of the guest.

A relay in the middle has to commit to its own values towards the host before it sees nonce H, and has to answer the guest before it sees nonce G. So the two numbers are equal with a probability of 1 in 1,000,000 for each meeting that a user opens.

### With a QR code

The host makes a new `secret = random(32)` each time it shows the QR code. The secret works for one meeting and at most 2 minutes, and it is deleted when the window closes. The QR code holds `purpose`, the code, the secret and the identity public key of the host.

`K(role) = HKDF(secret, T("meet-key", role, purpose, code, host public key))`, where `role` is `guest` or `host`.

| | From | Content |
|---|---|---|
| Q1 | guest | `Q1 = T("qr-guest", purpose, meeting ID, card, session announcement, nonce G)` with HMAC-SHA256(`K("guest")`, Q1) |
| Q2 | host | `Q2 = T("qr-host", purpose, meeting ID, H(Q1), card, session announcement, nonce H, group ID, log head)` with HMAC-SHA256(`K("host")`, Q2) and `Sign(host, T("meet-confirm-host", TH))` |
| Q3 | guest | `Sign(guest, T("meet-confirm-guest", TH))` |

`TH = H(T("transcript-qr", Q1, Q2))`. Here Q1 and Q2 are only the `T(…)` bytes, without HMAC and signature. The first Q1 with a valid HMAC uses up the secret. Nobody types or confirms a number.

The guest trusts the host after it checked Q2: the HMAC, the signature, and that the card has the key from the QR code. The host trusts the guest only after it checked Q3. With the purpose `join` it shows "X joined" with a button to undo, but only after the relay has stored the `add` record. The button writes an `undo` record. Every member shows each new device with the name of the member that added it.

## Member log

The log says who is in a group. The relay stores it and hands it out.

```
record = signed object of the actor:
         T("record", group ID, index, hash of the previous record, action,
           subject public key, actor public key, TH, random(32))
hash   = H(T("record-hash", record))
```

| Action | Rule |
|---|---|
| `create` | Index 0, group ID and previous hash are 32 zero bytes, subject is actor. The group ID is the hash of this record |
| `add` | The actor is a member. `TH` is the one of the meeting and is in no `add` before. At most 5 members afterwards, and the index is below 5,000. If the subject is a member already, the members stay the same |
| `remove` | Actor and subject are different members |
| `leave` | The subject is the actor and a member |
| `undo` | `TH` is the one of an earlier `add` of the subject. It removes every member that has this `TH` in its lineage, at least one. The actor is a member and stays one |

"Member" means: after all records before this one. In all other actions than `add` and `undo`, `TH` is 32 zero bytes. The *lineage* of a member is the lineage of the actor that added it, followed by the `TH` of this `add`. The device that created the group has an empty lineage. An `add` without effect changes no lineage. So `undo` also finds devices whose way into the group leads through a device that has left.

- A device stores the whole log. It accepts new records only if they follow all rules and continue its own last record. It never compares lengths and never replaces records.
- The relay checks every rule and every signature in the same way as a device and appends a record only if it continues the last one. Otherwise it answers `conflict`. Relay and core share test vectors for this.
- Everything that the relay sends by itself is only a hint to read something. The core passes none of it on to the app.
- After a lost answer or a `conflict` the device reads the log and first looks for its own record. If it is there, the action has succeeded. If not, the device signs an `add` again on the new head. It does not repeat `remove` or `undo` by itself, because the device may have joined again in the meantime. It tells its user that the device was not removed.
- Any member may upload records that the relay lacks. After the relay lost some, for example with a restored database, the members bring them back.
- The relay limits `add` to 20 an hour for each group. It never limits the other actions.
- Anybody can make a group and add the key of a stranger. That has no effect: a device follows only the group that it entered in a meeting, and the relay connects a device only with the group that the device itself reads.
- After each removal the relay gives the group new words, so a former member does not find it any more.
- After a `join` meeting the host appends the `add` record, but only within the 2 minutes of the meeting and never after a restart. A guest that loses its state before it has the log starts a new meeting; a second `add` changes nothing. The guest reads the whole log and accepts it only if the group ID is the one from M2 or Q2, the log contains the log head from M2 or Q2, and a later record adds the guest, signed by the host, with the `TH` of the meeting.
- A device that is not a member after the last record forgets the group. An old `remove` record before a later `add` has no effect.
- A device uses the last record at once for a removal. For an addition it first stores the log.
- When a device is no longer a member, all open transfers of the route `group` with it end, over the relay and over the direct connection. A later `add` does not bring them back.
- The relay takes its list for routing from the same log.

### Conflicts

A device can be behind, or two versions of the group can exist. At first both look the same: the relay hands out a log that neither contains the last record of the device nor ends inside its own log, or a member signed a log head that is still unknown after reading the log.

- The device then stops sending content to the group and accepting content from it. A file that is on its way in the group stops after five seconds of this, and the user can go on with it later. It goes on reading the log after each new connection and each change, and it goes on accepting valid records.
- It goes on as usual when its log contains every log head that it waited for, or when the members that signed the missing ones are removed.
- After 30 seconds it tells its user. It names the member that signed the unknown head. If the reason is not clear, it says so and blames nobody.
- It never chooses a version by itself. If the versions stay apart, the user leaves the group on this device and meets a member of the version that the user wants. If no version can go on, the users make a new group. Leaving after a conflict happens only on this device, because its log cannot be continued. The user can always do that, also without the relay.

Known limits:

- The relay together with a removed member can continue the log from before the removal, for a device that has not seen the removal. That device sends to the wrong members until it gets a message from one of the others.
- A malicious member can stop the group with an invented log head until somebody removes it. The message names it.
- An honest relay that lost records, for example with a restored database, can get a new record before a member brings back the old ones. Then two versions exist without any attacker.

## Files

The sender makes the file key and saves it with the offer body, the route, the membership of both devices and the public key of the receiver in its encrypted list of transfers, before it offers the file. An empty file cannot be sent.

```
offer body = T("offer", transfer ID, name, media type, content, size, SHA-256 of the file, file key)
chunk key  = HKDF(file key, T("chunk-key"))
LAN key    = HKDF(file key, T("lan-key"))
chunk i    = nonce ‖ XChaCha20Poly1305(chunk key, nonce = random(24), aad = T("chunk", transfer ID, i, chunk count), bytes)
```

`content` is `file` or `clipboard`. The transfer ID is a random UUID as text in lower case. A chunk holds 256 KiB of the file, the last one the rest. The chunk count follows from the size, and the first chunk has the index 0. The receiver reports the number of chunks from the start of the file that it has opened and written to the disk.

- The relay gets the transfer ID, the receiver, the route, the size and the sealed offer. It checks sizes and quotas with the size and 40 more bytes for each chunk. The receiver checks that transfer ID and size of the relay are those in the offer body.
- The receiver decides with its own rules whether it asks its user. The relay does not say it, and the way of an offer is the one in its sealed message, never the one that the relay names.
- While an offer is open, the receiver can start again and get a new session key. The relay then tells the sender, which seals the same offer body again. The relay replaces the sealed offer only in this phase and only if receiver, route and size are the same.
- The receiver keeps the first body that it opened for a transfer ID and never opens another one for this ID.
- After the yes the receiver first saves the same things in its encrypted list of transfers, and only then accepts. From then on neither side needs a session key for this transfer.
- The relay keeps the first bytes that it got for a chunk and answers a repetition with success.
- The receiver writes a chunk only after it was opened, and publishes the file only if size and SHA-256 are right.
- At the end the receiver sends the signed object `T("file-receipt", transfer ID, H(offer body), result)`, with the result `received` or `failed`. The receiver stores that it has published the file before it sends the receipt, so it can send it again. The relay keeps the receipt until the sender confirms that it has checked and stored it, at most 7 days. The sender shows "received" only with this signature.
- Both sides keep the IDs of the last 200 finished transfers in their state. The receiver ignores another offer with such an ID.
- The receiver deletes the file key after the relay has the receipt, the sender after it checked the receipt or the transfer ended without one.

**Direct connection.** The sender makes `T("lan-offer", lease, LP(address 1) ‖ LP(address 2) ‖ …)`, with a lease of 16 random bytes and up to 8 addresses such as `192.168.1.5:50123`. It encrypts this with XChaCha20-Poly1305, `HKDF(file key, T("lan-offer-key"))`, a random nonce and the transfer ID as aad, and gives it to the relay. The receiver can read it as often as it needs. It requests chunks from an index on, with a random nonce and `HMAC-SHA256(LAN key, T("lan-request", transfer ID, lease, index, nonce))`. A nonce works once. The answer holds the same encrypted chunks as over the relay.

## Saved devices

After a one-time transfer each side can save the other. It stores the public key, the card and the rule locally: `allow`, `ask` or `deny`. The rule is about what the other device sends here. Until the user saves a device, the core keeps its card for the last 20 one-time codes. That gives the device no rights. With `ask` the core keeps an opened text or offer until the user answers. The relay only learns which devices may send to this one, to stop strangers early.

If a device comes back with another key, it is another device. The devices meet again.

## Verification codes (Auto Send)

A receiver accepts the kind `code` only from phones that its user enabled, and only if the code has 4 to 8 letters or digits with at least one digit. It shows the code with its sender and app, puts it on the clipboard as private and only for this computer, keeps it out of the history, and clears the clipboard after 60 seconds if nothing was copied since then, not even the same text.

## Stored state

The app gives the core a folder and 32 random bytes from the secure storage of the system. The core writes there by itself, and one program at a time can use the folder. Each file is encrypted with XChaCha20-Poly1305, `HKDF(the 32 bytes, T("state-key"))`, a random nonce and its name as aad, and is replaced in one step. The app leaves the folder out of backups.

One file, the state, holds the seed, the card, the last session counter, the log, the cards of the devices that it knows, the saved devices with their rules and names, the devices of the last one-time codes, the phones that may send codes and the IDs of finished transfers. The core uses an addition to the group or a new saved device only after it is on the disk, and a removal at once. Each open transfer has a file of its own with its file key, which is deleted with the transfer.

If a write fails, the core does not report success, stops what depends on it, and tries again. After a start it reads the log before it sends or accepts anything of the group.

If the state is missing, the device starts with a new seed and joins again. If it is damaged or the 32 bytes do not fit, the core says so and begins again only after the user agreed.

## Implementation

Crates: `hpke` without its default features, `chacha20poly1305`, `ed25519-dalek`, `hkdf`, `hmac`, `sha2`, `zeroize`. No own cryptography. The core has a file with test vectors for each `T(…)`, each signature, the security number and the member log. They are in `rust-core/testdata/e2e-vectors.json`. The relay runs the ones for keys, signatures and the log. The core also runs the official vectors of RFC 9180.
