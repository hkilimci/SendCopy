#!/usr/bin/env bash
# Run on the server before touching the running relay or its database.
set -euo pipefail
settings="${1:-/etc/sendcopy/relay.env}"
if ! awk '
  /^[[:space:]]*RELAY_ORIGINS=/ {
    sub(/^[^=]*=/, "")
    origins = $0
  }
  END {
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", origins)
    if (origins ~ /^".*"$/ || origins ~ /^\047.*\047$/) origins = substr(origins, 2, length(origins)-2)
    count = split(origins, addresses, ",")
    for (i=1; i<=count; i++) {
      address = tolower(addresses[i])
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", address)
      sub(/^(https|wss):\/\//, "", address)
      sub(/\/+$/, "", address)
      if (address ~ /^([a-z0-9][-a-z0-9.]*|\[[a-f0-9:]+\])(:[0-9]+)?$/) exit 0
    }
    exit 1
  }
' "$settings"; then
  echo "Deployment stopped. Set RELAY_ORIGINS in $settings to the public relay address, for example RELAY_ORIGINS=relay.example.com." >&2
  exit 1
fi
