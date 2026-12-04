// A local Brain Server for trying things: http on localhost, the stand-in embedder unless MODEL_DIR is set.
// DATA_DIR=<empty dir> node scripts/dev.ts [--link] [--person <name>]…
//   --link prints a passkey setup link; --person adds someone (if the name is free) and prints their password.
import { serve } from '@hono/node-server'
import { buildApp } from '../src/app.ts'
import { fakeEmbedder, gteSmall } from '../src/embed.ts'
const port = Number(process.env.PORT || 4810)
const embedder = process.env.MODEL_DIR ? await gteSmall(process.env.MODEL_DIR) : fakeEmbedder()
const { app, people } = buildApp({ dataDir: process.env.DATA_DIR!, embedder, publicUrl: `http://localhost:${port}`, secureCookies: false, log: () => {} })
if (process.argv.includes('--link')) console.log(`LINK http://localhost:${port}/admin/#setup=${people.newSetupToken()}`)
for (let i = 0; i < process.argv.length - 1; i++) {
  if (process.argv[i] !== '--person') continue
  const added = await people.add(process.argv[i + 1])
  console.log(added ? `PERSON ${added.person.name} ${added.password}` : `PERSON ${process.argv[i + 1]} taken`)
}
serve({ fetch: app.fetch, port, hostname: '127.0.0.1' }, () => console.log('ready', port))
