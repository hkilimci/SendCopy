#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

check() {
  local result=reject
  if printf '%s\n' "$2" | bash check-origins.sh /dev/stdin 2>/dev/null; then result=accept; fi
  if [[ "$result" != "$1" ]]; then
    echo "Expected $1 for $2" >&2
    exit 1
  fi
}
check reject 'PORT=3000'
check reject '# RELAY_ORIGINS=old.example.com'
check reject 'RELAY_ORIGINS='
check reject 'RELAY_ORIGINS=" , "'
check reject 'RELAY_ORIGINS=https://'
check reject $'RELAY_ORIGINS=old.example.com\nRELAY_ORIGINS='
check accept 'RELAY_ORIGINS=relay.example.com'
check accept 'RELAY_ORIGINS="https://relay.example.com/, wss://other.example.com:8443"'
check accept "RELAY_ORIGINS='[2001:db8::1]:8443'"
check accept $'RELAY_ORIGINS=\nRELAY_ORIGINS=new.example.com'
echo "Relay origin checks passed."
