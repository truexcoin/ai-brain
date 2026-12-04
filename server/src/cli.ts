// Server-side chores, run in the container:
//   node src/cli.ts download-model        fetch gte-small into MODEL_DIR (deploy time only)
//   node src/cli.ts admin-setup-link      prints a one-time link (10 minutes) that adds an admin passkey
//   node src/cli.ts admin-reset           removes every admin passkey and signs every admin session out
//   node src/cli.ts backup <dir>          a consistent copy of every database, for the nightly backup
import { mkdirSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
import Database from 'better-sqlite3'
import { downloadModel } from './embed.ts'
import { People } from './people.ts'

const dataDir = process.env.DATA_DIR || '/var/lib/brain-server'
const [cmd, arg] = process.argv.slice(2)

if (cmd === 'download-model') {
  const dir = process.env.MODEL_DIR || `${dataDir}/model`
  mkdirSync(dir, { recursive: true })
  await downloadModel(dir)
  console.log('Model ready.')
} else if (cmd === 'admin-setup-link' || cmd === 'admin-reset') {
  mkdirSync(dataDir, { recursive: true, mode: 0o700 })
  const people = new People(join(dataDir, 'admin.db'))
  if (cmd === 'admin-reset') {
    console.log(`Removed ${people.removePasskeys()} passkeys. Every admin session was signed out.`)
  } else {
    const url = (process.env.PUBLIC_URL || '').replace(/\/+$/, '')
    if (!url) { console.error('Set PUBLIC_URL.'); process.exit(1) }
    console.log(`${url}/admin/#setup=${people.newSetupToken()}`)
  }
  people.close()
} else if (cmd === 'backup' && arg) {
  mkdirSync(join(arg, 'brains'), { recursive: true, mode: 0o700 })
  const files = ['admin.db', ...readdirSync(join(dataDir, 'brains')).filter((f) => f.endsWith('.db')).map((f) => join('brains', f))]
  for (const f of files) {
    const db = new Database(join(dataDir, f), { readonly: true })
    await db.backup(join(arg, f))
    db.close()
  }
  console.log(`Backed up ${files.length} databases.`)
} else {
  console.error('Usage: node src/cli.ts download-model | admin-setup-link | admin-reset | backup <dir>')
  process.exit(1)
}
