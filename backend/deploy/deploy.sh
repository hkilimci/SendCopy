#!/usr/bin/env bash
# Tests and builds the relay, copies it to the server and restarts it there. Needs Go here, and setup.sh on the server before.
# If the new relay does not answer, the previous one comes back with the database as it was.
set -euo pipefail
cd "$(dirname "$0")/.."
SERVER="${1:?Usage: deploy.sh root@<server>}"
# An old installation can answer /health while refusing every public client.
ssh "$SERVER" bash -s < deploy/check-origins.sh
case "$(ssh "$SERVER" uname -m)" in
  x86_64) ARCH=amd64 ;;
  aarch64) ARCH=arm64 ;;
  *) echo "The server has an unknown processor." >&2; exit 1 ;;
esac
go test ./...
CGO_ENABLED=0 GOOS=linux GOARCH="$ARCH" go build -trimpath -o "bin/sendcopy-server-linux-$ARCH" .
scp "bin/sendcopy-server-linux-$ARCH" "$SERVER:/opt/sendcopy/sendcopy-server.new"
ssh "$SERVER" bash -s <<'REMOTE'
set -euo pipefail
cd /opt/sendcopy
DB=/var/lib/sendcopy/sendcopy.db
answers() {
  for _ in $(seq 20); do
    curl -fsS -o /dev/null --max-time 2 http://127.0.0.1:3000/health 2>/dev/null && return 0
    sleep 0.5
  done
  return 1
}
systemctl stop sendcopy
rm -f sendcopy-server.previous "$DB.previous"
[[ ! -e sendcopy-server ]] || mv sendcopy-server sendcopy-server.previous
[[ ! -e "$DB" ]] || cp -p "$DB" "$DB.previous"
chmod 755 sendcopy-server.new
mv sendcopy-server.new sendcopy-server
systemctl start sendcopy
if answers; then
  # It may hold what the relay has deleted since.
  rm -f "$DB.previous"
  exit 0
fi
echo "The new relay does not answer:" >&2
journalctl -u sendcopy -n 20 --no-pager >&2
systemctl stop sendcopy
if [[ -e sendcopy-server.previous ]]; then
  mv sendcopy-server.previous sendcopy-server
  [[ ! -e "$DB.previous" ]] || mv "$DB.previous" "$DB"
  systemctl start sendcopy
  if answers; then echo "The previous relay runs again." >&2; else echo "The previous relay does not answer either." >&2; fi
fi
exit 1
REMOTE
echo "Deployed $(git describe --always --dirty) to $SERVER"
