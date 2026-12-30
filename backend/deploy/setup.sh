#!/usr/bin/env bash
# Prepares a new Ubuntu server for the relay: Caddy with HTTPS, firewall, updates, logs and the service. deploy.sh then brings the relay itself.
# Run it as root on the server. A second run with another address changes only the address; settings and data stay.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ADDRESS="${1:?Usage: setup.sh <address of the relay, for example relay.example.com>}"
[[ "$ADDRESS" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || { echo "Not a host name: $ADDRESS" >&2; exit 1; }
[[ $EUID -eq 0 ]] || { echo "Run this as root." >&2; exit 1; }
# Without a key, turning off passwords would lock everyone out.
[[ -s /root/.ssh/authorized_keys ]] || { echo "Add your SSH key to /root/.ssh/authorized_keys first." >&2; exit 1; }

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl gpg openssh-server sqlite3 ufw unattended-upgrades
CADDY=https://dl.cloudsmith.io/public/caddy/stable
curl -fsSL "$CADDY/gpg.key" | gpg --dearmor --yes -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -fsSL "$CADDY/debian.deb.txt" -o /etc/apt/sources.list.d/caddy-stable.list
chmod 644 /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
apt-get update
apt-get install -y caddy

# Security updates and Caddy, every day. A restart cuts transfers off, and they continue by themselves.
cat > /etc/apt/apt.conf.d/52sendcopy <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Origins-Pattern { "site=dl.cloudsmith.io"; };
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "02:00";
CONF

# Before the file of cloud-init, because the first value counts.
printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' > /etc/ssh/sshd_config.d/10-sendcopy.conf
mkdir -p /run/sshd
sshd -t
systemctl reload-or-restart ssh

ufw allow 22/tcp
ufw allow 80/tcp
ufw allow 443/tcp
ufw --force enable

# The privacy policy names these 14 days. Only closed files are deleted, so close one each day. Ubuntu also copies the log to
# /var/log/syslog, which stays longer; the name of this file puts it behind the setting of Ubuntu.
mkdir -p /etc/systemd/journald.conf.d
printf '[Journal]\nMaxRetentionSec=14day\nMaxFileSec=1day\nSystemMaxUse=1G\nForwardToSyslog=no\n' > /etc/systemd/journald.conf.d/zz-sendcopy.conf
systemctl restart systemd-journald

id sendcopy >/dev/null 2>&1 || useradd --system --home-dir /var/lib/sendcopy --shell /usr/sbin/nologin sendcopy
install -d -m 755 /opt/sendcopy
install -d -m 700 /etc/sendcopy
[[ -e /etc/sendcopy/relay.env ]] || install -m 600 "$HERE/relay.env.example" /etc/sendcopy/relay.env
sed -i '/^RELAY_ORIGINS=/d' /etc/sendcopy/relay.env
echo "RELAY_ORIGINS=$ADDRESS" >> /etc/sendcopy/relay.env
install -m 644 "$HERE/sendcopy.service" /etc/systemd/system/sendcopy.service
systemctl daemon-reload
systemctl enable sendcopy

sed "s/^RELAY_ADDRESS /$ADDRESS /" "$HERE/Caddyfile" > /etc/caddy/Caddyfile.new
caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile.new
mv /etc/caddy/Caddyfile.new /etc/caddy/Caddyfile
systemctl reload-or-restart caddy
echo "The server is ready for https://$ADDRESS"
