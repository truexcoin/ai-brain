# Brain Server

An invite-only home for Brains, in place of Supabase. Each person gets their own Brain (memories,
to-dos and the MCP connector their AIs use), stored in its own SQLite database. Memories are
searched by meaning with gte-small, the same embedding model Supabase runs, here on the server's
CPU. Nothing is sent to another service.

It runs at https://mybrain.truexsystems.com, in container 306 `brain-server` on the home
Proxmox server, behind a Cloudflare Tunnel. See `~/Projects/HOME-SERVER.md` for the server's
conventions.

| What | Where (in the container) |
| --- | --- |
| Code | `/opt/brain-server` (the previous version is kept in `/opt/brain-server.old`) |
| Service | `brain-server.service`, `node src/main.ts` as user `brain-server`, on 127.0.0.1:4800 |
| Settings | `/etc/brain-server.env` (mode 600): `PUBLIC_URL`, `DATA_DIR`, `MODEL_DIR`, `BACKUP_DIR`, `PORT` |
| Data | `/var/lib/brain-server`: `admin.db`, `brains/<person>.db`, `model/` |
| Backups | `/var/backups/brain-server/<date-time>/` |

## Adding people

Only the admin adds people, in the dashboard at https://mybrain.truexsystems.com/admin. The admin
signs in with a passkey; there are no passwords. The dashboard shows people, never their memories.
There is no sign-up page.

### First admin passkey

Run this on the Proxmox host (`HOME-SERVER.md` says how to log in). It prints a one-time setup
link, valid for 10 minutes:

```sh
pct exec 306 -- sh -c 'cd /opt/brain-server && set -a && . /etc/brain-server.env && set +a && runuser -u brain-server -- node src/cli.ts admin-setup-link'
```

- The link is a secret: anyone who opens it first can add a passkey for the admin. Open it straight
  from the terminal in your own browser. Don't paste it into a chat, a note or a ticket.
- The admin should run this themselves, not an AI agent, because whatever runs it sees the link.
- The same command adds another passkey later (a new device, for example).
- Lost every passkey? `admin-reset` in place of `admin-setup-link` removes them all and signs every
  admin session out. Then make a new setup link.

(The container has no `sudo`; `runuser` does the same job.)

## Backups

`brain-server-backup.timer` runs every night at about 03:30. It makes consistent copies of
`admin.db` and every `brains/*.db` (SQLite's online backup, safe while the server runs) in
`/var/backups/brain-server/<date-time>/` and keeps 14 days. `deploy-server.sh` also makes one
before it replaces the code. The dashboard shows when the newest backup was made.

- Back up now: `pct exec 306 -- systemctl start brain-server-backup.service`
- What happened: `pct exec 306 -- journalctl -u brain-server-backup -n 20`
- The backups hold everyone's memories. Never copy them, or the live databases, off the server to
  look at them.

To restore, stop the service, copy the chosen folder's files over `/var/lib/brain-server` (keep the
`model/` folder), `chown -R brain-server:brain-server /var/lib/brain-server`, and start the service.

## Deploying

From `~/Projects/ai-brain`, with the server owner's OK. (`deploy-server.sh` names the home server,
so like `deploy-dashboard.sh` it is kept out of git.)

```sh
sh deploy-server.sh
```

It runs the tests, packs `server/` (without `node_modules`, databases, models or env files), sends
it to container 306, backs up the databases, runs `npm ci --omit=dev`, downloads the model if
there is none, updates the systemd units if they changed, restarts, and checks `/health` in the
container and at https://mybrain.truexsystems.com. It refuses to run unless container 306 is named
`brain-server`.

### Setting up the container (once)

1. The server owner creates CT 306 (Debian 12, 2 cores, 2048 MB memory, 512 MB swap, 8 GB
   disk), as in "Making a new container" in `~/Projects/HOME-SERVER.md`, with `--hostname brain-server`.
2. Copy `server/deploy/` in and run `setup-container.sh` as root (the exact commands are at the top
   of that script). It installs Node 24 and cloudflared, makes the `brain-server` user, its folders
   and `/etc/brain-server.env`, and installs the systemd units.
3. `sh deploy-server.sh`.
4. The tunnel, with the server owner (the Cloudflare login needs them): steps 2 to 6 of "Giving it
   a public address" in `HOME-SERVER.md`, using `server/deploy/cloudflared-config.yml.example` as
   the config.
5. Make the first admin passkey (above).

## Local development

Needs Node 22.18 or later (it runs the TypeScript directly).

```sh
cd server
npm install
npm test                                   # node:test, no network
DATA_DIR="$(mktemp -d)" node scripts/dev.ts --link
```

That serves http://localhost:4810 with a stand-in embedder and prints a passkey setup link for the
admin dashboard. To use the real model, run `MODEL_DIR=<dir> npm run model` once and pass the same
`MODEL_DIR` to `dev.ts`. Keep `DATA_DIR` outside the repo, or at least outside the folders the
`.gitignore` allows.
