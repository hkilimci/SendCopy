# Threat model: SendCopy
<!-- threat-model-format: 1 -->

Draft. It describes the code of December 2026: the Go relay, the Rust core and the native apps. The owner has not reviewed this file. Entries marked `(assumed)` come from the code and the documentation, not from a statement of the owner.

## System
SendCopy shares clipboard content and files between devices. It has a Go relay (`backend/`) with Socket.IO v4, HTTP routes and SQLite, one Rust core (`rust-core/`) that speaks the whole protocol, and native apps for macOS, Windows, Android and iOS (`native/`) that use the core through a C ABI. A device proves its identity with an Ed25519 key. Devices send to each other inside a group, as known devices, or with a one-time code. Files go directly over the local network when both devices reach each other, and otherwise through the relay. The local MCP server (`native/mcp/`) lets AI agents send through the Mac app. One more program uses HTTP: the Monitor (`native/monitor/`) with the admin token of the operator. `landing/` is a static page. Tests, generated files and build outputs do not ship.

## Deployment facts
- The relay is reachable for untrusted clients over the network. `HOST` defaults to `0.0.0.0`.
- Everybody can create a device identity, so authentication alone gives no trust. Independent groups share one relay and one SQLite database.
- The relay speaks plain HTTP. A reverse proxy or the host has to add TLS. The core refuses a relay without TLS, except on the same device.
- `CORS` is `*` for HTTP and Socket.IO. No route uses cookies, so a web page has no more rights than any other client.
- Limits per IP address use the rightmost `X-Forwarded-For` value, but only when the direct peer is in `TRUSTED_PROXY_CIDRS` (default: loopback). Behind another proxy without this setting, all clients share the limits of one address.
- The relay is trusted with content. TLS ends there, so it can read texts and relayed files, and it decides who is in a group. SendCopy has no end-to-end encryption.
- The apps start with the relay of SendCopy, and the user can choose another one.

## Principals
- P1 Anonymous network client: reaches `/health`, `/group/{code}`, `/api/admin/*`, and the Socket.IO handshake up to `auth-response`. Controls: path, headers, query, body, event payloads. Trusted for: nothing.
- P2 Authenticated device without a group: has proved that it owns an Ed25519 key. Controls: `deviceId`, public key, name, platform, pairing codes, one-time codes, known-device entries of its own. Trusted for: its own identity only.
- P3 Group member: a device that a member accepted, or that joined while the group was open. Controls: clipboard and file offers to its group, answers to join requests, removal of members. Trusted for: sending to its group without a question.
- P4 Device outside the group that a user knows: a known device, or a device that entered or created a one-time code. Controls: offers on the routes `known` and `one-time`. Trusted for: what the receiver allows in its own entry, or the one transfer of the code.
- P6 Host in the same local network: reaches the port that a sender opens for a direct transfer, and can answer on an address that a receiver tries. Trusted for: nothing.
- P7 Local MCP client: an AI agent that runs `sendcopy-mcp` and controls its JSON-RPC input. Text that the agent reads elsewhere can steer it. Trusted for: text to the devices of the user's group, and files from the folders that the user named, while the user allows agents in the Mac app. Not trusted for: other files, the words of the group, the clipboard and its history.
- P8 Operator: deploys the relay, controls its environment and disk, and holds the admin token. Trusted for: the relay and what passes through it.
- P9 Other app on the user's device: puts content on the clipboard, shares files to SendCopy, or starts it with a file. Trusted for: nothing, but an app with the full rights of the user is out of scope.

## Assets
- A1 Private seeds and device identities.
- A2 Clipboard content and files on their way, and the saved history on each device.
- A4 One-time codes and the content behind them.
- A5 Pairing codes: they let a device ask to join, and join while a group is open.
- A6 Availability of the relay, its disk and its paid traffic.
- A7 Metadata of the relay: devices, groups, open transfers with their file names, and, with an admin token, who sends to whom, when and how much.
- A8 Admin token: read access to A7 for all groups.
- A9 Files and settings of the device that receives.

## Wanted
- W1 Access to clipboard content, files, known-device entries or codes of another group or device. Where: S1, S2, S3. Why: the isolation of groups is the core boundary. (assumed)
- W2 Use of a foreign `deviceId`, a skipped or replayed challenge, or rights that remain after a device was removed. Where: S1, S3. Why: all authorization depends on the identity. (assumed)
- W3 Joining a group without the code, or without the approval that the group requires. Where: S1, S3. (assumed)
- W4 Guessing or taking over a one-time code beyond its limits. Where: S1, S3. Why: the code is the only secret between two strangers. (assumed)
- W5 A file or text that a device accepts although its user had to be asked. Where: S1, S4, S6. (assumed)
- W6 A received file that leaves its folder, replaces another file, hides its real type, or runs code. Where: S4, S6. (assumed)
- W7 Reading or changing a direct transfer, or reaching other files of the sender, from the local network. Where: S5. (assumed)
- W8 Use of a shared relay that costs others: memory, disk, traffic, locks, or pushing out their data. Where: S1, S2, S3. (assumed)
- W9 An admin token that works after its end, reaches more than it should, or goes to another server. Where: S2, S7, S8. (assumed)
- W10 Another app that makes SendCopy send its own secrets or private files. Where: S6. (assumed)

## Not wanted
- N1 A relay that reads or changes what it forwards, or adds devices to groups. The operator is trusted. Users who do not trust an operator can run their own relay. (assumed)
- N2 Attacks by a program that already has the full rights of the user or of the system. (assumed)
- N3 A group member that sends unwanted content to its own group. Members can remove it. (assumed)
- N4 Missing headers or a missing content policy on the static page without a concrete effect. (assumed)

## Validation
- V1 A finding names the untrusted principal, the exact request, event or file, the function that handles it, the control that should stop it, and the result for the affected principal.
- V2 A finding from the source alone cites file and symbol for each step. A fact outside the repository, such as the deployment or an operating system permission, is stated as `holds_if` and not guessed.
- V3 Do not probe the hosted relay, other live infrastructure or real accounts. Reproduce in a local fixture: the Go tests start a relay, and `SENDCOPY_TEST_BACKEND` gives one to the live tests of the core and the apps.

## Surfaces
### S1 Socket.IO API of the relay
- paths: `backend/internal/server/**`, `backend/internal/crypto/**`, `backend/internal/pairing/**`, `backend/internal/ratelimit/**`
- reached by: P1, P2, P3, P4
- input: event payloads, chunks up to 256 KiB, device names, pairing and one-time codes, transfer IDs, LAN addresses and tokens.
- invariants:
  - I1 Only `auth-response` and `get-auth-challenge` work without authentication. Every other event that reads or changes data checks the authenticated device of its socket, or that the offer or receipt went to this socket. Enforced: `isAuthenticated` and `getAuthenticatedDevice` in the handlers, `handle` in `registerJoinHandlers` and `registerTransferV2`.
  - I2 Authentication needs a signature of a fresh challenge that ends after 30 seconds. A `deviceId` belongs to one public key for good, and a key to one `deviceId`. A new sign-in ends the other connections of the device. Enforced: `registerAuthHandlers`, `authcrypto.VerifySignature`, `store.BindDeviceIdentity`, `evictDeviceSocketsLocked`.
  - I3 A socket acts only for the group in which the database still has its device. Enforced: `currentGroupMembershipLocked`, `v2Group`.
  - I4 A new device joins only while the group is open or empty, or after a member accepted it. A removed device always needs a new approval. A group has at most 5 devices and 10 waiting requests. Enforced: `store.AdmitDevice`, `store.RequestJoin`, `store.AnswerJoin`, `config.DeviceLimitsByType`.
  - I5 Each file command checks the route again: membership for `paired`, the entry of the receiver for `known`, the claimed code for `one-time`. A stranger gets the same answer as for an unknown ID. Revocation ends open transfers. Enforced: `v2Role`, `store.SweepResumableTransfers`.
  - I6 Only the sender stages chunks and only the receiver pulls and confirms them, at most 16 chunks ahead. Enforced: `v2Put`, `v2Ack`, `v2LANAck`, `registerTransferV2`.
  - I7 A text to a known device follows the entry of the receiver. With `ask` it reaches the clipboard of the receiver only after an answer. Enforced: `sync-clipboard` and `clipboard-accept` in `registerClipboardHandlers`, `clipboardOfferStillValid`.
  - I8 One-time codes have 6 digits and are valid for 60 seconds, after a claim for 10 minutes. 5 failed claims lock a code for 5 minutes, and all failed claims together are limited to 100 a minute. Enforced: `allowOneTimeLookup`, `recordOneTimeFailure`, `store.ClaimOneTimeTransfer`.
  - I9 Events are limited per socket, and sensitive ones also per IP address. Open transfers, offers, buffered chunks, repeated pulls and unauthenticated connections have limits of their own. Enforced: `config.SocketLimits`, `config.SocketIPLimits`, `store.CreateResumableTransfer`, `v2MakeRoom`, `v2Answer`, `onConnection`.
  - I10 Names, platforms, fingerprints and tags that the relay stores have a limit. Enforced: `validDeviceInfo`, `validKnownDevice`.
- sinks: SQLite writes, events to other devices, chunks in memory, log lines with device names and device IDs.

### S2 HTTP and admin API of the relay
- paths: `backend/internal/server/routes.go`, `backend/internal/server/admin.go`, `backend/internal/server/quota.go`
- reached by: P1, P8
- input: method, path, query, `Authorization` header, forwarding headers.
- invariants:
  - I1 `/api/admin/*` needs `ADMIN_TOKEN` with at least 32 characters, compared in constant time, and only reads. It never returns pairing codes, one-time codes, file names, texts or transfer IDs. Without the token it does not exist and the relay logs no transfers. Enforced: `requireAdmin`, `adminTokenFromEnv`, `store.EnableTransferLog`.
  - I2 Routes are limited per IP address. For the admin API only wrong tokens count, so nobody can lock out the operator. `/group/{code}` only says whether a code exists. Enforced: `withHTTPRateLimit`, `config.HTTPLimits`.
  - I3 A file uses the relay only if its whole rest fits the monthly quota, when the operator sets one. Enforced: `v2Admit`, `quotaFromEnv`.
- sinks: SQLite reads and writes, events to devices of the group, log lines.

### S3 Storage of the relay
- paths: `backend/internal/store/**`, `backend/main.go`
- reached by: P1, P2, P3, P4, P8
- input: records from the handlers, environment, `.env`, the SQLite file.
- invariants:
  - I1 Values are always bound parameters. Only fixed names of tables and columns are put into statements. Enforced: `backend/internal/store/**`.
  - I2 The relay never stores texts or the content of files. Enforced: `clipboard.go`, `transfer_v2.go` in `backend/internal/server`.
  - I3 Records of file transfers, which contain file names, are deleted one hour after the end. Enforced: `config.TransferReceiptRetention`, `store.SweepResumableTransfers`.
  - I4 The transfer log exists only with an admin token, keeps rows for at most 365 days and at most 200,000 rows, and a flood of one sender does not push out the rows of others. Enforced: `logTransferLocked`, `store.CleanupTransferLog`.
  - I5 The process log has no texts, file names or one-time codes, and pairing codes only as a tag that is different after each start. Each entry is one line, so a name cannot look like another entry. Enforced: `redact.Code`, `redact.OneLine`.
- sinks: SQLite file, log output.

### S4 Rust core
- paths: `rust-core/src/**`, `rust-core/native/**`
- reached by: P2, P3, P4, P8
- input: all replies and events of the relay, requests of the app over the C ABI, received files and clipboard bundles.
- invariants:
  - I1 The core connects only with TLS, except to the same device, and refuses addresses with credentials. Messages have at most 512 KiB. Enforced: `endpoint` and `connect` in `rust-core/src/transport.rs`.
  - I2 The seed comes from the app, is never logged and never sent. The core signs only the challenge of the relay, with a key that it derives from the seed for this one relay. So a relay that forwards the challenge of another one gets a useless signature. The relay of SendCopy is the exception: there the key is the seed itself, because its devices signed in that way before. Enforced: `Identity::for_relay` in `rust-core/src/identity.rs`, `origin` in `rust-core/src/transport.rs`.
  - I3 A file is published only after its size and SHA-256 are correct. It never replaces an existing file, and a partial file that is no regular file is refused. Enforced: `fetch`, `publish` and `partial_path` in `rust-core/src/transfer_v2.rs`.
  - I4 The state of a transfer cannot change its file, sender or digest after the offer. Enforced: `ResumableOffer::follow`.
  - I5 Clipboard bundles have at most 4 parts of 16 MiB and 32 MiB in total. Unknown formats, wrong lengths and trailing data are refused, and the names of the output files are fixed. Enforced: `rust-core/src/clipboard_bundle.rs`.
  - I6 An offer without `needsApproval` counts as one that needs an answer. Enforced: `needs_approval`.
- sinks: files at the path that the app chooses, WebSocket, LAN sockets.

### S5 Direct transfer in the local network
- paths: `rust-core/src/lan.rs`, `rust-core/src/transfer_v2.rs`
- reached by: P3, P4, P6
- input: HTTP requests to the port of the sender, answers of the addresses that a receiver tries, addresses and token from the relay.
- invariants:
  - I1 The sender listens only on its own private IPv4 addresses, only during the transfer, and serves only the file of this transfer. Enforced: `LanServer::start`, `serve`, `serve_request`.
  - I2 A request needs an HMAC-SHA256 of its nonce and offset under a random 32-byte token. A nonce works once, so a repeated request gets nothing. Enforced: `serve_request`.
  - I3 The answer is encrypted with XChaCha20. The stream has no tag of its own, so the receiver checks the SHA-256 of the whole file before it publishes it. Enforced: `cipher` in `rust-core/src/lan.rs`, `fetch` in `rust-core/src/transfer_v2.rs`.
  - I4 The receiver connects only to numeric private IPv4 addresses, without DNS, proxy or redirects, and never sends the token itself. Enforced: `private_address`, `LanOffer::parse`, `LanOffer::request`.
  - I5 At most 4 connections per address and 20 seconds without data. Enforced: `MAX_CONNECTIONS`, `STALL_TIMEOUT`.
- sinks: file read of the sender, partial file of the receiver, outgoing TCP connections to addresses that the sender names.

### S6 Native apps
- paths: `native/macos/**`, `native/windows/**`, `native/android/**`, `native/ios/**`, `native/apple/**`
- reached by: P2, P3, P4, P9
- input: names, texts, images and files of other devices, the system clipboard, content from share menus, the file manager and the camera, the newest release on GitHub.
- invariants:
  - I1 Seeds, vault keys and pairing codes are in the Keychain (macOS, iOS), in files under a key of the Android Keystore, or under DPAPI. Enforced: `native/macos/Sources/Clipboard.swift`, `native/ios/Sources/Platform/KeychainSecrets.swift`, `KeystoreSecrets`, `DpapiSecrets`.
  - I2 History and transfers are saved with AES-GCM under the vault key. Enforced: `Vault` of each app.
  - I3 An app asks its user before it receives, except from its own group, from a known device with the action `allow`, after the user entered the code, or during "Receive all" of one sender. Clipboard content is never part of "Receive all". Enforced: `ReceiveConsent` of each app.
  - I4 The name of a received file has no folders, no control characters, no direction marks that hide the real type, and no leading dot, except on Windows, where a dot does not hide a file. Windows refuses device names and alternate data streams. Enforced: `FileRules.destination` (macOS), `ReceivedFile` (Windows, Android, iOS).
  - I5 Received files are marked for the check of the system: quarantine on macOS, Mark of the Web on Windows. SendCopy opens nothing by itself. Enforced: `LSFileQuarantineEnabled` in `native/macos/Info.plist`, `LocalFiles` in `native/windows/Session/LocalFiles.cs`.
  - I6 Content that another app marks as private stays out of the history and out of the group. Copied text goes to the group by itself only when the user turned that on. Enforced: `ClipboardAccess.privateTypes`, `Intake.privateTypes`, `SystemClipboard`.
  - I7 Another app cannot make SendCopy send its own files, and nothing is sent before the user chooses a device. Enforced: `SharedStorage.isForeign` (Android), `Inbox` and `Vault.holds` (iOS), `MessageWindow` (Windows, accepts only one full path).
  - I8 Large images are refused before they are decoded on Android and iOS, and before text is read from them on Apple systems. Enforced: `PngImage`, `PictureText`.
  - I9 The data of the Android app and the iOS app is not in backups. Enforced: `native/android/app/src/main/AndroidManifest.xml`, `native/ios/Sources/Platform/Host.swift`.
  - I10 Only copies from GitHub on macOS and Android update themselves, and only when the user agrees. The file must have the SHA-256 that GitHub publishes. On macOS the disk image and the app must have the Developer ID signature of the installed copy, and the app must have the version of the release. The quarantine mark is removed only after these checks. Android checks the key and refuses an older version. Enforced: `native/macos/Sources/Update.swift`, `GitHubUpdater`, `native/android/app/build.gradle.kts`.
- sinks: system clipboard, chosen receive folder, notifications, simulated paste on macOS and Windows, the installed app (I10).

### S7 Local MCP server
- paths: `native/mcp/**`, `native/macos/Sources/Agents*.swift`
- reached by: P7
- input: JSON-RPC on stdin; lines of JSON on the socket of the Mac app.
- invariants:
  - I1 The app answers agents only while the user allows it; it is off at first. Enforced: `AppModel.serveAgents`, `AppModel.answer(agent:)`.
  - I2 Only processes of the same user of the Mac can ask. Enforced: `AgentServer.start` (rights of the socket), `AgentServer.serve` (`getpeereid`).
  - I3 A file leaves the Mac for an agent only from a folder that the user named, by its real path, so a link does not lead out of it. The app checks it, not the program of the agent. Enforced: `AgentFiles.allowed`.
  - I4 No question returns clipboard content, history or the words of the group. Enforced: `AppModel.answer(agent:)`.
  - I5 A device name that fits several devices or none is refused, never guessed. Enforced: `tools::online`.
  - I6 The settings of Claude keep everything else in them, and stay as they are when they cannot be read. Enforced: `ClaudeDesktop.change`.
- sinks: transfers and texts of the Mac app, the settings file of Claude Desktop, replies on stdout.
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
- G1 No handler of the relay trusts a group, sender or role that a client names. They come from the authenticated socket and the database. Enforced: `backend/internal/server/**`.
- G3 Removing a device, deleting a known-device entry or a stricter rule ends the open transfers that depended on it. Enforced: `store.SweepResumableTransfers`, `sweepV2`.
- G4 Secrets are never in the repository. Git ignores `.env` and databases, and signing keys come from the environment. Enforced: `.gitignore`, `native/android/app/build.gradle.kts`.
