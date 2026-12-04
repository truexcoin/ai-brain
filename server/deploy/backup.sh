#!/bin/sh
# Backs up every Brain Server database, then removes backups older than 14 days.
# Run by brain-server-backup.service (as the brain-server user, with /etc/brain-server.env loaded):
#   systemctl start brain-server-backup.service
# Each backup is a folder named by date and time: <BACKUP_DIR>/2026-12-04-0330/{admin.db,brains/*.db}.
# It prints only counts, never what is in the databases.
set -eu

DATA_DIR="${DATA_DIR:-/var/lib/brain-server}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/brain-server}"
APP="${APP:-/opt/brain-server}"
NODE="${NODE:-/usr/bin/node}"

if [ ! -f "$DATA_DIR/admin.db" ] || [ ! -d "$DATA_DIR/brains" ]; then
  echo "Nothing to back up yet (no admin.db)."
  exit 0
fi

name="$(date +%Y-%m-%d-%H%M)"
dest="$BACKUP_DIR/$name"
part="$dest.partial"
rm -rf "$part"
mkdir -p -m 700 "$BACKUP_DIR"
# Copies go into a .partial folder first, so a backup that fails halfway never looks complete.
cd "$APP"
"$NODE" src/cli.ts backup "$part"
rm -rf "$dest"
mv "$part" "$dest"

# Keep 14 days. Only folders this script made are ever removed.
find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d -name '20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]-*' -mtime +13 \
  -exec rm -rf {} +
echo "Backup $name done; $(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type d ! -name '*.partial' | wc -l | tr -d ' ') kept."
