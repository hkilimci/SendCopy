# SendCopy Backend

Go relay server for SendCopy. It speaks the Socket.IO v4 protocol to the
Rust core over WebSockets and exposes an HTTP API. All content is
[encrypted end to end](../docs/encryption-protocol.md): the relay carries it, but
cannot read or change it. The signed member logs of the groups, the cards of the
devices, one-time codes and open transfers are stored in SQLite.

## Upgrading from 1.x

Finish pending transfers and stop the old relay before upgrading. Back up the
SQLite database, the previous binary and the relay settings separately.
The deployment script removes its temporary database backup after a successful
health check. Set `RELAY_ORIGINS` to the public relay address before starting 2.0.

The first start upgrades the database to schema 9 and clears the old groups,
device registrations, pairing codes and pending transfers. Every device needs
SendCopy 2 and must pair again. To roll back, stop the new relay and restore
the matching database, settings and binary together.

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
| `RELAY_ORIGINS` | — | The addresses under which devices know this relay, separated by commas, for example `relay.example.com`. The sign-in of a device names the address, so no other relay can use it here. Without this setting only programs on the same computer can sign in |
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
bash deploy/test-origins.sh
```

The tests use a real Socket.IO connection. Package `e2e` runs the test values that
the Rust core wrote (`rust-core/testdata/e2e-vectors.json`), because relay and
devices have to judge signatures and member logs in exactly the same way.

## Project Structure

```
backend/
├── main.go                    # Server entrypoint (HTTP + Socket.IO + cleanup jobs)
└── internal/
    ├── config/                # Constants and rate-limit configuration
    ├── e2e/                   # Signed cards, session announcements and member logs
    ├── pairing/               # EFF Diceware 4-word pairing codes (embedded wordlist)
    ├── ratelimit/             # HTTP and socket rate limiters
    ├── server/                # HTTP routes, Socket.IO handlers, shared state
    └── store/                 # SQLite schema and data access
```

## HTTP Endpoints

All endpoints return JSON. Rate limits are per client IP (fixed 60 s window).

| Method & Path | Auth | Limit | Response |
| --- | --- | --- | --- |
| `GET /health` | — | 120/min | `{status: "ok", timestamp}` |
| `GET /api/admin/stats` | `Bearer <admin-token>` | wrong tokens: 30/min | Groups, devices, open transfers, and sums of the transfers. `since` (Unix milliseconds) and `group` (ID) limit the transfers. `shift` (0 to 59) is for time zones whose hours start at another minute than those of UTC |
| `GET /api/admin/transfers` | `Bearer <admin-token>` | wrong tokens: 30/min | `{transfers, more}`, newest first, at most 200. Filters: `since`, `before` (ID, for the next page), `group`, `device`, `kind`, `route`, `transport`, `outcome`, `limit` |

## Socket.IO Events

The server implements Socket.IO v4 with the WebSocket transport.
Payloads are JSON objects; request events acknowledge with
`{success: true, ...}` or `{success: false, error, ...}`.

Keys, records and messages are base64 in JSON, except the binary `chunk`.

### Sign-in

1. On connect the server emits `auth-challenge {challenge}` (30 s validity).
   `get-auth-challenge` returns the same one again.
2. The client sends `auth-response {origin, signature, card, session}`. The
   signature covers the origin and the challenge, the card has the name and the
   key of the device, and the session announcement has the key that content for it
   is sealed to now. The ID of a device follows from its key.
3. A new connection of the same device ends the old one.

`announce {card, session}` brings a new name or a new session key. Everything
below needs a sign-in.

### Peers

| Event | Payload | Behavior |
| --- | --- | --- |
| `get-peers` | `{deviceIds}` | `{peers:[{card, session}]}`: everybody that this device may send to. `session` is null while a device is not connected. Devices without a common group are only in it if this device names them, so strangers cannot fill the list |
| `allow-senders` | `{deviceIds}` | Replaces the list of the devices that may send here without a group, at most 50. It only stops strangers early; the device itself decides |

`peers-changed` tells a device to read its peers again.

### Groups

A group is a log of records that its members sign. The relay checks every record,
but it cannot make one. It names the group with the hash of the first record.
Anybody can add the key of a stranger to a group of their own. So a membership
counts for the relay only after the device itself has read the log, and a device
takes part in one group: the one that it asked for last.

| Event | Payload | Behavior |
| --- | --- | --- |
| `group-read` | `{groupId, from}` | `{records, length, pairingCode?}`, at most 500 records. An upload can have 1000. A device that was removed sees the log up to its removal. `unknown_group` for everybody else |
| `group-append` | `{groupId, from, records}` | Adds records, or makes the group with the first one. Records that are there already are fine. `conflict` if others came first, `log_rule` if a record is not allowed. A group can get 20 additions an hour, and only a member can make a group |

`group-changed {groupId}` tells everybody who takes part to read the log again.
After each removal the group gets new words.

### Meetings

Two devices that do not know each other yet exchange a few messages. The relay
finds the other device by the code, forwards the messages and stores nothing. A
meeting ends with the connection of either device and two minutes after the answer.

| Event | Payload | Behavior |
| --- | --- | --- |
| `create-one-time-code` | none | `{code, expiresAt, validitySeconds}`, six digits for 60 s. It replaces an unused one |
| `meet-ask` | `{meetingId, purpose, code, message, hostId?}` | `join` with the four words of a group reaches all members for up to an hour, or with `hostId` only that one. `transfer` uses up a one-time code. The two devices then may send to each other for 10 min or until their transfer is over |
| `get-meet-requests` | none | `{requests:[{meetingId, purpose, code, message, expiresAt}]}` that this device can answer |
| `meet-answer` | `{meetingId, message}` | The first answer counts; later ones get `answered` |
| `meet-message` | `{meetingId, message}` | Goes to the other side as the event `meet-message` |
| `meet-end` | `{meetingId}` | Ends the meeting or declines the request. The other side gets `meet-ended {meetingId, reason}` |

`meet-requests-changed` tells a device to read the requests again. Wrong one-time
codes are limited per device, per IP address and for the whole relay.

### Messages

`message {to, session, answer, chunk}` hands a sealed message to a connected
device, which gets the event `message {chunk, card, session}` with the card and the
session of the sender. `offline` and `stale_session` mean that nothing was
delivered. With `answer: true` a receipt may go back for 24 h after a message, also
to a device that accepts nothing from here. The relay cannot check whether it is a
receipt, but the receiver does.

### File Transfer Events

File transfer uses the `transfer-v2-*` events. See the [transfer protocol](../docs/transfer-protocol.md) for states, routes, expiry, refusal codes and LAN.

### Limits

A group has at most 5 devices, and a device can save 50 others. Fixed-window limits
per device and per IP address cover sign-in, groups, meetings, messages and files.
A device that reads slower than it asks gets `capacity` above 16 MB of waiting
answers and loses its connection above 32 MB. The relay forgets a device after a
year without a sign-in, and a group when none of its devices is left.

## Statistics

The relay needs no history for its work: it deletes a file transfer one hour
after its end and never stores that a text was sent. So the statistics have a
table of their own, `transfer_log`. It gets one row when a transfer ends. The
[Monitor](../docs/native-apps.md#monitor) for macOS shows it.

The relay writes this table only while `ADMIN_TOKEN` is set. Without the token
it logs nothing, and the admin API answers `404`.

| Logged | Never logged |
| --- | --- |
| Start and end, size, bytes that arrived | File names and file contents, which the relay does not know |
| Kind (file or text; an image from the clipboard counts as a file), route, way (relay, LAN or both), result | Texts |
| ID of the group; ID, name and platform of both devices | Words of groups, one-time codes, IP addresses |

- The size of a text is the one after encryption, at least 256 bytes.
- A text to a group is one transfer for each device that gets it.
- Rows are deleted after 365 days. The table keeps at most 200,000 rows, which
  need about 40 MB. Above that, the device that sent the most loses its oldest
  rows first.
- `relay_usage` is independent of this. It counts the relay traffic for the
  quotas, also without the token.
- The log tells who sends to whom. Tell the users of your relay about it before
  you turn it on.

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

Devices sign in with the address that they use, and the relay accepts only those in
`RELAY_ORIGINS`. Groups and devices do not depend on the address, so it can change
later: add the new one to the setting before the devices use it. `setup.sh` writes
the setting. Before upgrading an existing installation, add
`RELAY_ORIGINS=relay.example.com` with your own hostname to
`/etc/sendcopy/relay.env`. The deploy script checks for an address before
replacing the running relay.

Use HTTPS in production, restrict the default `Access-Control-Allow-Origin: *`
CORS setting for browser deployments, and protect the SQLite volume.

## License

GNU Affero General Public License, version 3. See [LICENSE](../LICENSE) and the
[main README](../README.md#license).
