#!/bin/sh
# One-time setup of container 306 "brain-server" (Debian 12) for Brain Server. Run as root inside the
# fresh container, once, before the first `sh deploy-server.sh`. Safe to run again: it skips what is
# already done and never overwrites /etc/brain-server.env.
#
# It installs Node 24 (NodeSource's apt repo), makes the brain-server user and its folders, writes
# /etc/brain-server.env, installs the systemd units and installs cloudflared. It does NOT log
# cloudflared in or make the tunnel: that needs the server owner (see ~/Projects/HOME-SERVER.md).
#
# After the server owner has OK'd creating the container: on the Mac, in ~/Projects/ai-brain, pack this folder
#   COPYFILE_DISABLE=1 tar -C server -czf /tmp/brain-setup.tgz deploy
# copy it to the Proxmox host with scp (the host and key are in ~/Projects/HOME-SERVER.md), then on
# the host:
#   pct push 306 /root/brain-setup.tgz /root/brain-setup.tgz && rm /root/brain-setup.tgz
#   pct exec 306 -- sh -c 'mkdir -p /root/brain-setup && tar -xzf /root/brain-setup.tgz -C /root/brain-setup 2>/dev/null && sh /root/brain-setup/deploy/setup-container.sh'
#
# Set WITH_BUILD_TOOLS=1 to also install a C++ toolchain. Not needed today: better-sqlite3 13 and
# onnxruntime-node ship prebuilt linux-x64 binaries, and npm never compiles them.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
NAME=brain-server
DATA_DIR=/var/lib/brain-server
BACKUP_DIR=/var/backups/brain-server
APP=/opt/brain-server
ENV_FILE=/etc/brain-server.env
NODE_MAJOR=24

[ "$(id -u)" = 0 ] || { echo "Run this as root inside the container."; exit 1; }
[ "$(hostname)" = "$NAME" ] || { echo "This container's hostname is $(hostname), not $NAME. Stopping, so another project's container is never changed."; exit 1; }
for f in brain-server.service brain-server-backup.service brain-server-backup.timer; do
  [ -f "$HERE/$f" ] || { echo "Missing $HERE/$f: copy the whole server/deploy folder in."; exit 1; }
done
export DEBIAN_FRONTEND=noninteractive

echo "Installing base packages..."
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg >/dev/null
if [ "${WITH_BUILD_TOOLS:-0}" = 1 ]; then
  echo "Installing build tools..."
  apt-get install -y -qq build-essential python3 >/dev/null
fi

node_ok() {
  command -v node >/dev/null 2>&1 &&
    node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a>22||(a===22&&b>=18)?0:1)'
}
if node_ok && [ "$(node -p 'process.versions.node.split(".")[0]')" = "$NODE_MAJOR" ]; then
  echo "Node $(node -v) is already installed."
else
  echo "Installing Node $NODE_MAJOR from NodeSource..."
  install -d -m 0755 /etc/apt/keyrings
  curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  chmod 0644 /etc/apt/keyrings/nodesource.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_$NODE_MAJOR.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  # Prefer NodeSource's nodejs over Debian's (Debian 12 ships Node 18).
  printf 'Package: nodejs\nPin: origin deb.nodesource.com\nPin-Priority: 600\n' > /etc/apt/preferences.d/nodejs
  apt-get update -qq
  apt-get install -y -qq nodejs >/dev/null
  node_ok || { echo "Node $(node -v 2>/dev/null) is too old: Brain Server needs 22.18 or later."; exit 1; }
  echo "Installed Node $(node -v), npm $(npm -v)."
fi
[ -x /usr/bin/node ] || { echo "Node isn't at /usr/bin/node, where brain-server.service expects it."; exit 1; }

echo "Making the $NAME user and its folders..."
if ! id "$NAME" >/dev/null 2>&1; then
  useradd --system --user-group --home-dir "$DATA_DIR" --no-create-home --shell /usr/sbin/nologin "$NAME"
fi
install -d -m 0700 -o "$NAME" -g "$NAME" "$DATA_DIR" "$DATA_DIR/model" "$BACKUP_DIR"
install -d -m 0755 -o root -g root "$APP"

if [ -f "$ENV_FILE" ]; then
  echo "$ENV_FILE already exists; left as it is."
else
  echo "Writing $ENV_FILE..."
  (umask 077 && cat > "$ENV_FILE" <<'EOF'
# Brain Server settings, read by brain-server.service and brain-server-backup.service.
# Mode 600, owned by root. Never print this file: secrets may be added to it later.
PUBLIC_URL=https://mybrain.truexsystems.com
DATA_DIR=/var/lib/brain-server
MODEL_DIR=/var/lib/brain-server/model
BACKUP_DIR=/var/backups/brain-server
PORT=4800
EOF
  )
fi
chown root:root "$ENV_FILE"
chmod 600 "$ENV_FILE"

echo "Installing the systemd units..."
for f in brain-server.service brain-server-backup.service brain-server-backup.timer; do
  install -m 0644 "$HERE/$f" "/etc/systemd/system/$f"
done
systemctl daemon-reload
# Enabled, not started: there is no code until the first deploy, which starts both.
systemctl enable --quiet brain-server.service brain-server-backup.timer

if command -v cloudflared >/dev/null 2>&1; then
  echo "cloudflared is already installed."
else
  echo "Installing cloudflared from Cloudflare's apt repo..."
  install -d -m 0755 /usr/share/keyrings
  curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg -o /usr/share/keyrings/cloudflare-main.gpg
  echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' \
    > /etc/apt/sources.list.d/cloudflared.list
  apt-get update -qq
  apt-get install -y -qq cloudflared >/dev/null
fi
install -d -m 0755 /etc/cloudflared
install -m 0644 "$HERE/cloudflared-config.yml.example" /etc/cloudflared/config.yml.example

cat <<'EOF'

Container is ready for the first deploy.
Next:
  1. On the Mac, in ~/Projects/ai-brain: sh deploy-server.sh
  2. The tunnel (needs the server owner): follow "Giving it a public address" in ~/Projects/HOME-SERVER.md,
     with tunnel name brain-server and host mybrain.truexsystems.com. The config to fill in is
     /etc/cloudflared/config.yml.example.
  3. Make the first admin passkey: see "First admin passkey" in server/README.md.
EOF
