# SendCopy Backend

Go relay server for SendCopy. It speaks the Socket.IO v4 protocol to the
Rust core and native clients and exposes the HTTP/MCP API. Device metadata, groups, known
devices, one-time transfers, and API keys are stored in SQLite.

## Requirements

- Go 1.26 or newer

## Quick Start

```bash
cd backend
go run .                          # development (reads .env if present)
go build -o bin/sendcopy-server .
./bin/sendcopy-server             # production binary
```

The server listens on `0.0.0.0:3000` by default. Health check:
`GET http://localhost:3000/health`.

Environment variables:

| Variable | Default | Description |
| --- | --- | --- |
| `PORT` | `3000` | HTTP/Socket.IO port |
| `HOST` | `0.0.0.0` | Bind address |
| `DB_PATH` | — | Explicit SQLite path override |
| `RELAY_GROUP_QUOTA_GB` | — | File traffic of a group per month in GiB, for example `5`. Empty or `0` is no limit |
| `RELAY_TOTAL_QUOTA_GB` | — | File traffic of the whole relay per month in GiB, for example `350`. The apps do not show it; the [Monitor](../docs/native-apps.md#monitor) does. Empty or `0` is no limit |
| `RELAY_QUOTA_RESET_DAY` | `1` | Day of the month, 1 to 28, on which both quotas start again at 00:00 UTC. Use the billing day of the host |
| `ADMIN_TOKEN` | — | Turns on the [transfer log and the admin API](#statistics). At least 32 characters without spaces, for example from `openssl rand -hex 32`. Another one is ignored |
| `TRUSTED_PROXY_CIDRS` | `127.0.0.1/32,::1/128` | Addresses of your reverse proxy, separated by commas. Only from there the relay uses the rightmost `X-Forwarded-For` value as the client address |
| `NODE_ENV` | — | When `production`, default DB path is `/data/sendcopy.db`; otherwise `sendcopy.db` in the backend module directory (found from cwd/executable, fallback cwd) |

A local `.env` file in the working directory is loaded without overriding
existing environment variables. A comment needs its own line there: behind a
value it becomes a part of the value.

## Tests

```bash
cd backend
go test ./...
```

The test suite covers migrations against a legacy SQLite schema, one-time
claim lockouts, crypto auth/pairing/clipboard/file/known-device flows over a
real Socket.IO connection, the HTTP/MCP routes, and the MCP stdio tools.

## Project Structure

```
backend/
├── main.go                    # Server entrypoint (HTTP + Socket.IO + cleanup jobs)
├── cmd/mcp-server/            # Standalone MCP stdio server
└── internal/
    ├── config/                # Constants and rate-limit configuration
    ├── crypto/                # Ed25519 challenge/signature/fingerprint helpers
    ├── pairing/               # EFF Diceware 4-word pairing codes (embedded wordlist)
    ├── ratelimit/             # HTTP and socket rate limiters
    ├── server/                # HTTP routes, Socket.IO handlers, shared state
    └── store/                 # SQLite schema, migrations, and data access
```

## HTTP Endpoints

All endpoints return JSON. Rate limits are per client IP (fixed 60 s window).

| Method & Path | Auth | Limit | Response |
| --- | --- | --- | --- |
| `GET /health` | — | 120/min | `{status: "ok", timestamp}` |
| `GET /group/:code` | — | 30/min | `{valid: true}` or `404 {error}` |
| `GET /api/mcp/devices` | `Bearer <api-key>` | 60/min | `{success, devices:[{deviceId, deviceName, platform, isConnected}]}` |
| `POST /api/mcp/clipboard` | `Bearer <api-key>` | 60/min | Omit `targetDeviceId` to broadcast `{text}`. Explicit targets must be nonblank strings. Returns `{success, id, sentTo, queuedCount, deliveredCount, targetDeviceId?}`. HTTP 200 when all queued recipients confirm, 202 if any remain unconfirmed after 2s. |
| `POST /api/mcp/one-time/clipboard` | `Bearer <api-key>` | 60/min | Body `{text}`; stores one-time clipboard, returns `{success, code, expiresAt, validitySeconds}` |

| `GET /api/admin/stats` | `Bearer <admin-token>` | wrong tokens: 30/min | Groups, devices, open transfers, and sums of the transfers. `since` (Unix milliseconds) and `group` (ID) limit the transfers. `shift` (0 to 59) is for time zones whose hours start at another minute than those of UTC |
| `GET /api/admin/transfers` | `Bearer <admin-token>` | wrong tokens: 30/min | `{transfers, more}`, newest first, at most 200. Filters: `since`, `before` (ID, for the next page), `group`, `device`, `kind`, `route`, `transport`, `outcome`, `limit` |

MCP clipboard errors: `400` missing text, `404` target device not found,
`409` target offline / no online devices in group.

## Socket.IO Events

The server implements Socket.IO v4 with polling and WebSocket transports.
Payloads are JSON objects; request events acknowledge with
`{success: true, ...}` or `{success: false, error, ...}`.

### Connection & Authentication

1. On connect the server emits `auth-challenge {challenge}` (30 s validity).
2. Client sends `auth-response {deviceId, publicKey, signature, deviceInfo}`
   where `signature` is the Ed25519 signature of the challenge string and
   `publicKey` is base64 of the 32-byte key.
3. Server verifies the signature, enforces a global 1:1 `deviceId`/public key
   binding across groups, acknowledges `{success, fingerprint}`, and emits
   `auth-success {fingerprint, message}`.
4. Heartbeat: `ping` → server emits `pong`.

Authenticated sockets are required for pairing, clipboard, one-time, known
device, API key, and file events unless noted otherwise.

### Pairing Events

| Event | Payload | Success ack / emitted events |
| --- | --- | --- |
| `generate-pairing-code` | `{approval?}` | `{success, pairingCode, validitySeconds?}` (4 EFF words joined by `-`). With `approval: true` every new device needs a member's yes. Without it, new devices can join for 10 min |
| `open-pairing` | none | Member only; lets new devices join without approval for 10 min. A device that was removed from the group always needs approval |
| `pair-device` | `{pairingCode, deviceInfo:{deviceId, deviceName, platform}}` | `{success, pairingCode, deviceCount, verifiedDeviceId, subscriptionType}`; emits `device-paired` and `devices-updated` to group viewers. A device that is not admitted gets the reason `approval_required`, and its request waits for 1 hour |
| `get-join-state` | `{pairingCode}` | `{success, state}`: `pending`, `approved` or `none`. After `approved` the device sends `pair-device` again |
| `cancel-join-request` | none | Withdraws the requests of this device |
| `get-join-requests` | none | Member only; `{success, requests:[{deviceId, deviceName, platform, fingerprint, expiresAt}]}` |
| `answer-join-request` | `{deviceId, accept}` | Any member; the requester receives `join-answered {pairingCode, accepted}`. An accepted device keeps its place for 1 hour, so a member cannot accept more devices than the group has room for |
| `leave-group` | none | `{success}`; emits `device-left` / deletes empty group |
| `remove-device` | `{targetDeviceId}` | `{success}`; target receives `device-removed`, group receives `device-left` |
| `update-device-info` | `{deviceInfo:{deviceName, platform}}` | `{success}`; works also without a group; broadcasts `devices-updated` |

`join-requests-changed` tells the members to read the requests again. A group
holds at most 10 waiting requests. A removed device can ask to join the same
group again.

`devices-updated` contains `devices:[{deviceId, deviceName, platform,
publicKey, fingerprint, isConnected, incomingTransferAction}]`.
`incomingTransferAction` is the action the listed device set for the viewer
(`ask`, `allow`, `deny`, `oneTimeCode`, or `null`).

### Clipboard Events

| Event | Payload | Behavior |
| --- | --- | --- |
| `sync-clipboard` | `{id, text, timestamp, targetDeviceId?, knownDeviceTransfer?}` | Group broadcast/targeted relay via `clipboard-update`; known-device routing by `targetDeviceId` respects receiver action (`allow` immediate, `ask` creates approval, `deny`/`oneTimeCode` rejected with `requiresOneTimeCode`) |
| `mcp-clipboard-received` | `{id}` | Send after queuing a `clipboard-update` with `requestReceipt: true`. Only confirmed client queue receipts count toward `deliveredCount`. Older clients can receive without confirming. |
| `clipboard-accept` | `{clipboardTransferId}` | Receiver only; emits `clipboard-update` to receiver and `clipboard-accepted` to sender |
| `clipboard-reject` | `{clipboardTransferId}` | Receiver only; emits `clipboard-rejected {reason: "declined"}` to sender |
| `delete-clipboard-item` | `{id}` | Broadcasts `clipboard-item-deleted {id}` to group except sender |

Approval offers emit `clipboard-incoming` to the receiver and expire after
`TransferOfferTimeout` (2 min), emitting `clipboard-rejected {reason: "timeout"}`.
Disconnecting the receiver emits `clipboard-rejected {reason: "unavailable"}`.

### One-Time Transfers

| Event | Payload | Behavior |
| --- | --- | --- |
| `create-one-time-file` | `{fileName, fileSize, mimeType?}` | Validates file params; ack `{success, code, fileName, fileSize, expiresAt, validitySeconds}` |
| `claim-one-time-transfer` | `{code}` | Claims the code and keeps it for 10 min; repeating the claim is safe. Ack has `transferType`, `creatorDeviceId`, `senderDeviceName`, file details, and `text` for text stored through MCP. For files the creator gets `one-time-file-ready-to-send {code, fileName, fileSize, receiverDeviceId, receiverDeviceName}` |
| `one-time-received` | `{code}` | Receiver, after saving stored text; the relay then deletes it |
| `one-time-status` | `{code}` | Either participant; includes `receiverDeviceId` and `receiverDeviceName` once claimed |

Claim lockout: 5 failed claims lock the code for 5 minutes; claim attempts are
rate limited per socket, per IP, and per IP + device identity. Same-group and
self-claims are rejected.

### Known Devices

Devices that exchange a one-time code become contacts for 30 days, so that each
can save the other. When one of them saves, the other one gets an entry with the
action `ask`. A known device can send without a code when the receiver's entry
allows it: `ask` needs an answer for each transfer, `allow` needs none, and
`oneTimeCode` or `deny` refuses. `isConnected` is true only when both devices
have saved each other. `known-devices-changed` tells a device to read its lists
again. Inside a group these settings have no effect.

| Event | Payload | Behavior |
| --- | --- | --- |
| `add-known-device` | `{knownDeviceInfo:{deviceId, deviceName, platform, fingerprint?}, settings?:{transferType?, action?, tag?}}` | Upsert known device; ack `{success, knownDevice}`; notifies remote device `known-device-remote-action-updated` |
| `get-known-devices` | none | Ack `{success, knownDevices:[...]}` including `remoteAction` |
| `get-contacts` | none | Ack `{success, contacts:[{deviceId, deviceName, platform, fingerprint, metAt}]}` with devices that are not saved yet |
| `update-known-device-settings` | `{knownDeviceId, settings:{deviceName?, transferType?, action?, tag?}}` | Partial update; `tag: null` or empty clears tag; notifies remote device on action change |
| `delete-known-device` | `{knownDeviceId}` | Deletes entry and notifies remote device with `remoteAction: null` |
| `check-known-device` | `{targetDeviceId}` | Ack `{success, isKnown, knownDevice}` |

### API Key Events (MCP)

| Event | Payload | Behavior |
| --- | --- | --- |
| `generate-api-key` | `{name?}` | Replaces any existing key for the device; ack `{success, apiKey, name}` |
| `has-api-key` | none | Ack `{success, hasApiKey}` |
| `revoke-api-key` | none | Deletes all keys for the device; ack `{success}` |

API keys are stored as `sha256:<hex>` and returned only once when generated.

### File Transfer Events

File transfer uses only the `transfer-v2-*` event namespace. See [V2 protocol specification](../docs/transfer-protocol.md) for states, routes, expiry, refusal codes and LAN.

### Limits

Device limits default to the `free` plan: 5 devices per group, 50 known
devices, and one API key per device. Per-socket and per-IP fixed-window limits
cover pairing, auth, claims, API keys, clipboard, and file events. Empty groups
are purged daily at 23:59 local time and expired one-time codes are cleaned up
every 30 seconds.

## Statistics

The relay needs no history for its work: it deletes a file transfer one hour
after its end and never stores that a text was sent. So the statistics have a
table of their own, `transfer_log`. It gets one row when a transfer ends. The
[Monitor](../docs/native-apps.md#monitor) for macOS shows it.

The relay writes this table only while `ADMIN_TOKEN` is set. Without the token
it logs nothing, and the admin API answers `404`.

| Logged | Never logged |
| --- | --- |
| Start and end, size, bytes that arrived | File names, file contents and digests |
| Kind (file, text, image or rich text), route, way (relay, LAN or both), result | Texts |
| ID of the group; ID, name and platform of both devices | Pairing codes, one-time codes, IP addresses |

- A text to a group is one transfer for each device that gets it.
- Rows are deleted after 365 days. The table keeps at most 200,000 rows, which
  need about 40 MB. Above that, the device that sent the most loses its oldest
  rows first.
- `relay_usage` is independent of this. It counts the relay traffic for the
  quotas, also without the token.
- The log tells who sends to whom. Tell the users of your relay about it before
  you turn it on.

## MCP Stdio Server

Build the standalone MCP server:

```bash
cd backend
go build -o bin/sendcopy-mcp ./cmd/mcp-server
```

See `../mcp-example.json` for a sample client configuration. It requires
`SENDCOPY_API_KEY` and reads `SENDCOPY_SERVER_URL` (default
`http://localhost:3000`). Tools:

- `list_devices` — list group devices with online/offline status
- `send_clipboard` — send `text` to all devices or `target_device_id`
- `create_one_time_clipboard` — create a 6-digit one-time code with `text`

## Deployment

The backend runs on any Go 1.26+ host. `Procfile` and `railway.json` build and
start `./sendcopy-server`. Behind a reverse proxy, set `TRUSTED_PROXY_CIDRS` to
the addresses of the proxy. Otherwise all clients look like one IP address and
share its limits, for example for sign-ins. In production mount persistent storage at `/data`
(or set `DB_PATH`) so `sendcopy.db` survives restarts.

### On an Ubuntu server

`deploy/` sets up a new Ubuntu server with Caddy in front of the relay. It was
tested with Ubuntu 24.04 on ARM and 26.04 on x86-64. You need root access with an SSH key, and a DNS
record that already points to the server, because Caddy needs it to get the
certificate.

```bash
scp -r backend/deploy root@SERVER:/root/
ssh root@SERVER /root/deploy/setup.sh relay.example.com
backend/deploy/deploy.sh root@SERVER
```

- `setup.sh` runs on the server. It installs Caddy, turns off sign-in with a
  password, opens only the ports 22, 80 and 443, turns on automatic updates with
  a restart at 02:00 when one is needed, keeps logs for about 14 days and adds
  the `sendcopy` service. Run it again with another address to change the address.
- `deploy.sh` runs on your computer and brings each new version. It tests and
  builds the relay and restarts it. If the new version does not answer, the
  previous one comes back with its database.
- The settings are in `/etc/sendcopy/relay.env` on the server. The quotas in it
  are made for a server with 20 TB of traffic a month, so check them. Run
  `systemctl restart sendcopy` after a change.
- The database is `/var/lib/sendcopy/sendcopy.db`. Turn on the backups of your
  host, because nothing here makes any.

### Address

Choose the final address of the relay before devices use it. The apps have
another key for each address, and the relay binds a device to its first key. After
a change of the address, it refuses the devices that it already knows, and only an
empty database lets them in again.

Use HTTPS in production, restrict the default `Access-Control-Allow-Origin: *`
CORS setting for browser deployments, and protect the SQLite volume.

## License

GNU Affero General Public License, version 3. See [LICENSE](../LICENSE) and the
[main README](../README.md#license).
