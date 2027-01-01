# Threat model: SendCopy
<!-- threat-model-format: 1 -->

Draft. It describes the code of December 2026: the Go relay, the Rust core and the native apps. The owner has not reviewed this file. Entries marked `(assumed)` come from the code and the documentation, not from a statement of the owner.

## System
SendCopy shares clipboard content and files between devices. It has a Go relay (`backend/`) with Socket.IO v4, HTTP routes and SQLite, one Rust core (`rust-core/`) that speaks the whole protocol, and native apps for macOS, Windows, Android and iOS (`native/`) that use the core through a C ABI. Everything that devices send each other is encrypted end to end, as `docs/encryption-protocol.md` describes. A device is its Ed25519 key. Two devices get to know each other's key in a meeting, with a QR code or with a number that a user types. Devices send to each other inside a group, as saved devices, or with a one-time code. Files go directly over the local network when both devices reach each other, and otherwise through the relay. Android can send verification codes from message notifications. On iOS the user can pass messages to SendCopy through Shortcuts. Both send codes to selected computers in the group. The local MCP server (`native/mcp/`) lets AI agents send through the Windows and Mac apps, while the user allows it.

## Deployment facts
- The relay is reachable for untrusted clients over the network. `HOST` defaults to `0.0.0.0`.
- Everybody can create a device identity, so authentication alone gives no trust. Independent groups share one relay and one SQLite database.
- The relay speaks plain HTTP. A reverse proxy or the host has to add TLS. The core refuses a relay without TLS, except on the same device.
- `CORS` is `*` for HTTP and Socket.IO. No route uses cookies, so a web page has no more rights than any other client.
- Limits per IP address use the rightmost `X-Forwarded-For` value, but only when the direct peer is in `TRUSTED_PROXY_CIDRS` (default: loopback). Behind another proxy without this setting, all clients share the limits of one address.
- The relay is not trusted with content or with the members of a group. It sees who sends to whom, when, how and how much, the names and platforms of the devices, their addresses, and who added whom to a group. It can delay, drop and refuse everything.
- The apps start with the relay of SendCopy, and the user can choose another one.

## Principals
- P1 Anonymous network client: reaches `/health`, `/group/{code}`, `/api/admin/*`, and the Socket.IO handshake up to `auth-response`. Controls: path, headers, query, body, event payloads. Trusted for: nothing.
- P2 Authenticated device without a group: has proved that it owns an Ed25519 key. Controls: its card (name, platform), session keys, codes that it enters, messages of a meeting, the list of its allowed senders, groups that it makes. Trusted for: its own identity only.
- P3 Group member: a device that a member added after a meeting. Controls: texts, files and verification codes to its group, new members, removal of members. Trusted for: sending to its group without a question, except verification codes.
- P4 Device outside the group that a user knows: a saved device, or the other side of a one-time code. Controls: texts and files as a saved device, one file with a code. Trusted for: what the receiver allows in its own list, or the one transfer of the code.
- P6 Host in the same local network: reaches the port that a sender opens for a direct transfer, and can answer on an address that a receiver tries. Trusted for: nothing.
- P7 Local MCP client: an AI agent that runs `sendcopy-mcp` and controls its JSON-RPC input. Text that the agent reads elsewhere can steer it. Trusted for: text to the devices of the user's group, and files from the folders that the user named, while the user allows agents in the desktop app. Not trusted for: other files, the words of the group, the clipboard and its history.
- P8 Operator, or somebody who controls the relay: its environment, disk and every message that passes. Holds the admin token. Trusted for: availability and the metadata, not for content, identities or the members of a group.
- P9 Other app on the user's device: puts content on the clipboard, shares files to SendCopy, or starts it with a file. Trusted for: nothing, but an app with the full rights of the user is out of scope.

## Assets
- A1 The seed of each device and what the core derives from it: identity, session keys, the encrypted state with the member log, the saved devices and the keys of open transfers.
- A2 Clipboard content and files on their way, and the saved history on each device.
- A4 One-time codes and the content behind them, and verification codes on their way to a computer.
- A5 The words of a group. They only find the group. The secret in a QR code lets one device join for two minutes.
- A6 Availability of the relay, its disk and its paid traffic.
- A7 Metadata of the relay: devices, groups, open transfers with their size, and, with an admin token, who sends to whom, when and how much.
- A8 Admin token: read access to A7 for all groups.
- A9 Files and settings of the device that receives.

## Wanted
- W1 Access to clipboard content, files, saved devices or codes of another group or device. Where: S1, S2, S3. Why: the isolation of groups is the core boundary. (assumed)
- W2 Use of a foreign identity, a skipped or replayed challenge, a sign-in that another relay forwards, or rights that remain after a device was removed. Where: S1, S3, S4. Why: all authorization depends on the identity. (assumed)
- W3 Joining a group without a meeting that a member has confirmed, or bringing a device into a group that its user did not mean. Where: S1, S3, S4. (assumed)
- W4 Guessing or taking over a one-time code beyond its limits. Where: S1, S3. (assumed)
- W5 A file or text that a device accepts although its user had to be asked. Where: S1, S4, S6. (assumed)
- W6 A received file that leaves its folder, replaces another file, hides its real type, or runs code. Where: S4, S6. (assumed)
- W7 Reading or changing a direct transfer, or reaching other files of the sender, from the local network. Where: S5. (assumed)
- W8 Use of a shared relay that costs others: memory, disk, traffic, locks, or pushing out their data. Where: S1, S2, S3. (assumed)
- W9 An admin token that works after its end, reaches more than it should, or goes to another server. Where: S2, S7, S8. (assumed)
- W10 Another app that makes SendCopy send its own secrets or private files. Where: S6. (assumed)
- W11 A relay that reads or changes content, speaks for a device, repeats a message, adds or hides a member, decides whether a user is asked, or claims that something has arrived. Where: S4. Why: this is what the end-to-end encryption is for.
- W12 Text on the clipboard of a computer that is no verification code but came as one, or more of a message on the way than its code. Where: S4, S6.

## Not wanted
- N1 What the relay must see to work: A7, and the possibility to delay, drop or refuse. A removed member together with the relay can keep a device that has not heard of the removal on an old version of the group until it hears from another member.
- N2 Attacks by a program that already has the full rights of the user or of the system. (assumed)
- N3 A group member that sends unwanted content to its own group. Members can remove it. (assumed)
- N4 Missing headers or a missing content policy on the static page without a concrete effect. (assumed)

## Validation
- V1 A finding names the untrusted principal, the exact request, event or file, the function that handles it, the control that should stop it, and the result for the affected principal.
- V2 A finding from the source alone cites file and symbol for each step. A fact outside the repository, such as the deployment or an operating system permission, is stated as `holds_if` and not guessed.
- V3 Do not probe the hosted relay, other live infrastructure or real accounts. Reproduce in a local fixture: the Go tests start a relay, `SENDCOPY_TEST_BACKEND` gives one to the live tests of the core and the apps, and `Spy` in `rust-core/tests/go_backend.rs` is a relay that lies.

## Surfaces
### S1 Socket.IO API of the relay
- paths: `backend/internal/server/**`, `backend/internal/e2e/**`, `backend/internal/pairing/**`, `backend/internal/ratelimit/**`
- reached by: P1, P2, P3, P4
- input: event payloads, sealed messages up to 512 KiB, sealed chunks up to 256 KiB and 40 bytes, cards, session keys, member records, words and one-time codes, transfer IDs.
- invariants:
  - I1 Only the sign-in works without authentication. Every other event acts for the device of its socket. Enforced: `handle`, `registerAuthHandlers`.
  - I2 A sign-in needs a signature of a fresh challenge that ends after 30 seconds and names the address of the relay, so a signature for another relay does not work. A device is its key: the ID comes from it. A new sign-in ends the other connections of the device. Enforced: `Key.VerifyLogin`, `originsFromEnv`, `registerAuthHandlers`.
  - I3 The members of a group come only from the signed records, checked by the same rules as in the core. A membership counts only after the device itself has asked for this group. Enforced: `e2e.Log.Append`, `store.AppendRecords`, `activate`.
  - I4 Typed words only bring a request to the members, for an hour and at most 10 for each group. The relay forwards the messages of a meeting for two minutes and only between its two devices. Enforced: `registerMeetingHandlers`, `meetingMessage`, `config.MaxJoinRequestsPerGroup`.
  - I5 Each file command checks the way again: membership, the list of the receiver, or the claimed code. A stranger gets the same answer as for an unknown ID. Losing the way ends open transfers. Enforced: `v2Role`, `store.Route`, `store.SweepResumableTransfers`.
  - I6 Only the sender stages chunks and only the receiver pulls and confirms them, at most 16 chunks ahead. Enforced: `v2Put`, `v2Ack`, `v2LANAck`, `registerTransferV2`.
  - I7 A message goes only to a device that shares a group with the sender or has it in its list, or as an answer to one within a day. Enforced: `registerMessageHandlers`, `store.Route`.
  - I8 One-time codes have 6 digits and are valid for 60 seconds. One device can enter 3 a minute, and all failed attempts together are limited to 100 a minute. Enforced: `claimCode`, `store.ClaimOneTimeCode`.
  - I9 Events are limited per socket, and sensitive ones also per IP address. Open transfers, buffered chunks, repeated pulls, unread answers and unauthenticated connections have limits of their own. A group takes at most 20 new devices an hour. Enforced: `config.SocketLimits`, `config.SocketIPLimits`, `config.AddLimit`, `config.MostUnsent`, `v2MakeRoom`, `v2Answer`, `onConnection`.
  - I10 Cards and sealed offers that the relay stores have a limit. Enforced: `config.MaxCardLength`, `config.MaxSealedOffer`, `e2e.OpenCard`.
- sinks: SQLite writes, events to other devices, chunks in memory, log lines with device names and device IDs.

### S2 HTTP and admin API of the relay
- paths: `backend/internal/server/routes.go`, `backend/internal/server/admin.go`, `backend/internal/server/quota.go`
- reached by: P1, P8
- input: method, path, query, `Authorization` header, forwarding headers.
- invariants:
  - I1 `/api/admin/*` needs `ADMIN_TOKEN` with at least 32 characters, compared in constant time, and only reads. It never returns the words of a group, one-time codes or transfer IDs. Without the token it does not exist and the relay logs no transfers. Enforced: `requireAdmin`, `adminTokenFromEnv`, `store.EnableTransferLog`.
  - I2 Routes are limited per IP address. For the admin API only wrong tokens count, so nobody can lock out the operator. Enforced: `withHTTPRateLimit`, `config.HTTPLimits`.
  - I3 A file uses the relay only if its whole rest fits the monthly quota, when the operator sets one. Enforced: `v2Admit`, `quotaFromEnv`.
- sinks: SQLite reads and writes, events to devices of the group, log lines.

### S3 Storage of the relay
- paths: `backend/internal/store/**`, `backend/main.go`
- reached by: P1, P2, P3, P4, P8
- input: records from the handlers, environment, `.env`, the SQLite file.
- invariants:
  - I1 Values are always bound parameters. Only fixed names of tables and columns are put into statements. Enforced: `backend/internal/store/**`.
  - I2 The relay has no key for content. It stores no texts and no parts of files, also not in their encrypted form. Enforced: `message.go`, `transfer_v2.go` in `backend/internal/server`.
  - I3 Records of file transfers are deleted one hour after the end, and one with a receipt for a sender that is offline after 7 days at the latest. The name of the file is only in the sealed offer. Enforced: `config.TransferReceiptRetention`, `config.SignedReceiptRetention`, `store.SweepResumableTransfers`.
  - I4 The transfer log exists only with an admin token, keeps rows for at most 365 days and at most 200,000 rows, and a flood of one sender does not push out the rows of others. Enforced: `logTransferLocked`, `store.CleanupTransferLog`.
  - I5 The process log has no one-time codes, and the words of a group only as a tag that is different after each start. Each entry is one line, so a name cannot look like another entry. Enforced: `redact.Code`, `redact.OneLine`.
- sinks: SQLite file, log output.

### S4 Rust core
- paths: `rust-core/src/**`, `rust-core/native/**`
- reached by: P2, P3, P4, P8
- input: all replies and events of the relay, sealed messages and records of other devices, requests of the app over the C ABI, received files and clipboard bundles.
- invariants:
  - I1 The core connects only with TLS, except to the same device, and refuses addresses with credentials. Enforced: `endpoint` and `connect` in `rust-core/src/transport.rs`.
  - I2 The seed comes from the app, is never logged and never sent. All keys come from it or are random. The sign-in has a key of its own and names the relay. Enforced: `rust-core/src/e2e/keys.rs`, `origin` in `rust-core/src/transport.rs`.
  - I3 The relay decides nothing: who is a member, whose content is accepted, whether the user is asked, the way of a transfer and the name of a sender all come from signed data. No event of the relay reaches the app as it is. Enforced: `rust-core/src/e2e/trust.rs`, `handle` in `rust-core/src/lib.rs`.
  - I4 A device enters a group, or adds one, only after a meeting in which both sides have shown the same secret of a QR code or the user has typed the number and confirmed it on the other side. A wrong number ends the meeting, and after three failures within ten minutes the core refuses new ones. Enforced: `rust-core/src/e2e/meeting.rs`, `rust-core/src/meet.rs`.
  - I5 A device follows only a member log that continues its own last record. With two versions of a group it sends nothing and says so. Enforced: `rust-core/src/e2e/log.rs`, `Trust::follow`, `Trust::warning`.
  - I6 Each message is sealed for one session key of one receiver, signed by the sender, padded, and accepted once. Enforced: `rust-core/src/e2e/seal.rs`.
  - I7 A file is published only after every chunk, its size and its SHA-256 are correct. It never replaces an existing file, and a partial file that is no regular file is refused. "Arrived" needs the signature of the receiver. Enforced: `rust-core/src/e2e/files.rs`, `fetch`, `publish` and `partial_path` in `rust-core/src/transfer_v2.rs`.
  - I8 A verification code comes only from a member that the user has chosen, and has 4 to 8 letters and digits. Enforced: `Trust::allow_codes`, `is_code` in `rust-core/src/e2e/seal.rs`.
  - I9 The state on the disk is encrypted with a key from the seed, and only one program uses it at a time. Enforced: `rust-core/src/store.rs`.
  - I10 Clipboard bundles have at most 4 parts of 16 MiB and 32 MiB in total. Unknown formats, wrong lengths and trailing data are refused, and the names of the output files are fixed. Enforced: `rust-core/src/clipboard_bundle.rs`.
- sinks: files at the path that the app chooses, the state folder, WebSocket, LAN sockets.
- accepted: nobody outside the project has reviewed the protocol. A stolen and unlocked device is a member until somebody removes it.

### S5 Direct transfer in the local network
- paths: `rust-core/src/lan.rs`, `rust-core/src/transfer_v2.rs`
- reached by: P3, P4, P6
- input: HTTP requests to the port of the sender, answers of the addresses that a receiver tries, addresses from the sealed message of the sender.
- invariants:
  - I1 The sender listens only on its own private IPv4 addresses, only during the transfer, and serves only the file of this transfer. Enforced: `LanServer::start`, `serve`, `serve_request`.
  - I2 A request needs a proof with the key of the transfer over its nonce and position. A nonce works once, so a repeated request gets nothing. Enforced: `serve_request`, `Offer::check_lan_request`.
  - I3 The answer has the same encrypted and authenticated chunks as over the relay. Enforced: `Offer::chunks`.
  - I4 The receiver connects only to numeric private IPv4 addresses, without DNS, proxy or redirects. Enforced: `private_address`.
  - I5 At most 4 connections per address and 20 seconds without data. Enforced: `MAX_CONNECTIONS`, `STALL_TIMEOUT`.
- sinks: file read of the sender, partial file of the receiver, outgoing TCP connections to addresses that the sender names.

### S6 Native apps
- paths: `native/macos/**`, `native/windows/**`, `native/android/**`, `native/ios/**`, `native/apple/**`
- reached by: P2, P3, P4, P9
- input: names, texts, images, files and verification codes of other devices, the system clipboard, content from share menus, the file manager and the camera, the notifications of the messages app on Android, message text passed by Shortcuts on iOS, the newest release on GitHub.
- invariants:
  - I1 Seeds and vault keys are in the Keychain (macOS, iOS), in files under a key of the Android Keystore, or under DPAPI. The state folder of the core is not in backups. Enforced: `native/macos/Sources/Clipboard.swift`, `native/ios/Sources/Platform/KeychainSecrets.swift`, `KeystoreSecrets`, `DpapiSecrets`.
  - I2 History and transfers are saved with AES-GCM under the vault key. Enforced: `Vault` of each app.
  - I3 An app asks its user before it receives whenever the core says so, except during "Receive all" of one sender. Clipboard content is never part of "Receive all". Enforced: `ReceiveConsent` of each app.
  - I4 The name of a received file has no folders, no control characters, no direction marks that hide the real type, and no leading dot, except on Windows, where a dot does not hide a file. Windows refuses device names and alternate data streams. Enforced: `FileRules.destination` (macOS), `ReceivedFile` (Windows, Android, iOS).
  - I5 Received files are marked for the check of the system: quarantine on macOS, Mark of the Web on Windows. SendCopy opens nothing by itself. Enforced: `LSFileQuarantineEnabled` in `native/macos/Info.plist`, `LocalFiles` in `native/windows/Session/LocalFiles.cs`.
  - I6 Content that another app marks as private stays out of the history and out of the group. Copied text goes to the group by itself only when the user turned that on. Enforced: `ClipboardAccess.privateTypes`, `Intake.privateTypes`, `SystemClipboard`.
  - I7 Another app cannot make SendCopy send its own files, and nothing is sent before the user chooses a device. Enforced: `SharedStorage.isForeign` (Android), `Inbox` and `Vault.holds` (iOS), `MessageWindow` (Windows, accepts only one full path).
  - I8 Large images are refused before they are decoded on Android and iOS, and before text is read from them on Apple systems. Enforced: `PngImage`, `PictureText`.
  - I9 The data of the Android app and the iOS app is not in backups. Enforced: `native/android/app/src/main/AndroidManifest.xml`, `native/ios/Sources/Platform/Host.swift`.
  - I10 Only copies from GitHub on macOS and Android update themselves, and only when the user agrees. The file must have the SHA-256 that GitHub publishes. On macOS the disk image and the app must have the Developer ID signature of the installed copy, and the app must have the version of the release. The quarantine mark is removed only after these checks. Android checks the key and refuses an older version. Enforced: `native/macos/Sources/Update.swift`, `GitHubUpdater`, `native/android/app/build.gradle.kts`.
  - I11 The Android app reads notifications only after an explanation and a yes, only from the messages app, and only the code leaves the phone, to the computers that the user has chosen. Neither the text nor the code is stored or logged. Enforced: `rust-core/src/codes.rs` and the Auto Send parts of `native/android/**`.
  - I12 A verification code on a computer is marked as private, stays out of the history and of the clipboards of other devices, is shown with its sender, and leaves the clipboard after 60 seconds if nothing else was copied. Enforced: `AppModel.received` and `ClipboardAccess.writePrivate` (macOS), the same rules in `native/windows/Session`.
  - I13 Shortcuts provides text, never a destination. SendCopy extracts a code locally and sends it only to selected online computers in the same group. The action returns no content and keeps no message or code in SendCopy history. Enforced by `SendVerificationCode`, `RelaySession.sendVerificationCode(in:)` and `send_code`.
- sinks: system clipboard, chosen receive folder, notifications, simulated paste on macOS and Windows, the installed app (I10).

### S7 Local MCP server
- paths: `native/mcp/**`, `native/macos/Sources/Agents*.swift`, `native/windows/Platform/Agent*.cs`, `native/windows/Platform/ClaudeDesktop.cs`
- reached by: P7
- input: JSON-RPC on stdin; lines of JSON on the Mac socket or Windows named pipe.
- invariants:
  - I1 The app answers agents only while the user allows it; it is off at first. Enforced: `AppModel.serveAgents`, `AppModel.answer(agent:)`, `AgentServer.SetEnabled` and `AgentServer.AnswerAsync`.
  - I2 Only local processes of the same user can ask. Enforced: `AgentServer.start` (rights of the socket), `AgentServer.serve` (`getpeereid`) and the pipe access rules in `AgentServer.Listen` on Windows.
  - I3 The app checks the opened file against the allowed folders and queues a private copy. Enforced by `AgentFiles.stage` on macOS and `AgentFiles.CheckHandle` with `TransferManager.SendAgentFileAsync` on Windows. Both apps require group membership for agent file transfers, including retries.
  - I4 No question returns clipboard content, history or the words of the group. Enforced: `AppModel.answer(agent:)` and `AgentServer.AnswerAsync`.
  - I5 A device name that fits several devices or none is refused, never guessed. Enforced: `tools::online`.
  - I6 The settings of Claude keep everything else in them, and stay as they are when they cannot be read. Enforced: `ClaudeDesktop.change` and `ClaudeDesktop.SetConnected`.
- sinks: transfers and texts of the desktop apps, the settings file of Claude Desktop, replies on stdout.
- accepted: another program of the same user can also ask the app. It could read the user's files itself, but this way it can also reach the devices of the group.

### S8 Monitor
- paths: `native/monitor/**`
- reached by: P2, P3, P4, P8
- input: answers of the admin API, with device names and IDs that the devices chose themselves.
- invariants:
  - I1 The admin token is in the Keychain. It goes only to the address that the user saved with it, over HTTPS or to the same Mac, and never to the target of a redirect. Enforced: `MacConnectionStore`, `RelayAddress.url`, `RelaySource`, `MonitorModel`.
  - I2 Names are shown without control characters and direction marks, and IDs are encoded before they become a part of a request. Enforced: `Party`, `RelaySource`.
- sinks: HTTP requests to the relay, the window.

## Global invariants
- G1 No handler of the relay trusts a group, sender or role that a client names. They come from the authenticated socket, the signed records and the database. No device trusts them from the relay either. Enforced: `backend/internal/server/**`, `rust-core/src/e2e/trust.rs`.
- G3 Removing a device, deleting a saved device or a stricter rule ends the open transfers that depended on it. Enforced: `store.SweepResumableTransfers`, `sweepV2`, `Trust::standing`.
- G4 Secrets are never in the repository. Git ignores `.env` and databases, and signing keys come from the environment. Enforced: `.gitignore`, `native/android/app/build.gradle.kts`.
