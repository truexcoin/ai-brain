// Starts Brain Server. Settings come from the environment (in production, /etc/brain-server.env):
//   PUBLIC_URL   the server's address, e.g. https://mybrain.truexsystems.com
//   DATA_DIR     where admin.db and the Brains live (default /var/lib/brain-server)
//   MODEL_DIR    where `npm run model` put gte-small (default <DATA_DIR>/model)
//   BACKUP_DIR   shown on the dashboard (default /var/backups/brain-server)
//   PORT         default 4800; it listens on 127.0.0.1 only
import { serve } from '@hono/node-server'
process.umask(0o077)   // databases and backups: the service user only
import { buildApp } from './app.ts'
import { gteSmall } from './embed.ts'

const dataDir = process.env.DATA_DIR || '/var/lib/brain-server'
const publicUrl = (process.env.PUBLIC_URL || '').replace(/\/+$/, '')
if (!/^https?:\/\/[^/]+$/.test(publicUrl)) {
  console.error('Set PUBLIC_URL to the server address, e.g. https://mybrain.example.com')
  process.exit(1)
}
const local = publicUrl.startsWith('http://')
const embedder = await gteSmall(process.env.MODEL_DIR || `${dataDir}/model`)
const { app, people, close } = buildApp({
  dataDir, embedder, publicUrl,
  trustProxy: !local,
  secureCookies: !local,
  backupDir: process.env.BACKUP_DIR || '/var/backups/brain-server',
})
if (!people.hasPasskey()) console.log('No admin passkey yet: run `node src/cli.ts admin-setup-link` and open the link it prints.')
const port = Number(process.env.PORT || 4800)
const server = serve({ fetch: app.fetch, port, hostname: '127.0.0.1' }, () => console.log(`Brain Server on 127.0.0.1:${port}`))
for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => { server.close(); close(); process.exit(0) })
}
