// Brain Server's HTTP side. Three doors:
//   /b/<key>/mcp and /b/<key>/api/…   one person's Brain, the same routes as the Supabase connector
//   POST /signin                       name + password → this Mac's connector addresses
//   /admin                             the admin dashboard (people, never their memories), passkey sign-in
// Nobody can make an account: only the admin adds people.
import { Hono } from 'hono'
import type { Context, Next } from 'hono'
import { bodyLimit } from 'hono/body-limit'
import { getConnInfo } from '@hono/node-server/conninfo'
import {
  generateAuthenticationOptions, generateRegistrationOptions, verifyAuthenticationResponse, verifyRegistrationResponse,
} from '@simplewebauthn/server'
import type { AuthenticationResponseJSON, AuthenticatorTransport, RegistrationResponseJSON } from '@simplewebauthn/server'
import { WebStandardStreamableHTTPServerTransport } from '@modelcontextprotocol/sdk/server/webStandardStreamableHttp.js'
import { z } from 'zod'
import { chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { Brain, MAX_MEMORIES } from './brain.ts'
import type { Task } from './brain.ts'
import type { Embedder } from './embed.ts'
import { buildServer, dateSchema } from './mcp.ts'
import { addressBucket, LABELS, Limiter, nameKey, People } from './people.ts'
import type { Person } from './people.ts'

export type Config = {
  dataDir: string             // admin.db and brains/<person>.db
  embedder: Embedder
  publicUrl: string           // e.g. https://mybrain.truexsystems.com (no trailing slash)
  trustProxy?: boolean        // behind the Cloudflare Tunnel: take the visitor's address from CF-Connecting-IP
  secureCookies?: boolean     // false only for local testing over http
  backupDir?: string          // shown on the dashboard (time of the newest backup)
  log?: (line: string) => void
  clock?: () => number
}

const ADMIN_COOKIE = 'brain_admin'
const SESSION_HOURS = 12   // then Touch ID again
const ADMIN_DIR = new URL('../admin/', import.meta.url).pathname

const nameSchema = z.string().trim().min(1).max(40).regex(/^[\p{L}\p{N} .'_-]+$/u)
const settingsSchema = z.object({ start: z.enum(['core', 'everything']) }).strict()
const categorySchema = z.string().trim().min(1).max(40).regex(/^[\p{L}\p{N} _-]+$/u)
const createSchema = z.object({ content: z.string().trim().min(1).max(2000), category: categorySchema.optional() })
const patchSchema = z
  .object({ content: z.string().trim().min(1).max(2000).optional(), category: categorySchema.optional(), pinned: z.boolean().optional() })
  .refine((b) => b.content !== undefined || b.category !== undefined || b.pinned !== undefined, 'Nothing to change.')
const idSchema = z.coerce.number().int().positive()
const taskCreateSchema = z.object({
  title: z.string().trim().min(1).max(300),
  notes: z.string().max(2000).nullable().optional(),
  due: dateSchema.nullable().optional(),
  priority: z.number().int().min(0).max(3).optional(),
  source: z.string().trim().min(1).max(40).regex(/^[\p{L}\p{N} _-]+$/u).optional(),
})
const taskPatchSchema = z
  .object({
    title: z.string().trim().min(1).max(300).optional(),
    notes: z.string().max(2000).nullable().optional(),
    due: dateSchema.nullable().optional(),
    priority: z.number().int().min(0).max(3).optional(),
    done: z.boolean().optional(),
  })
  .refine((b) => Object.keys(b).length > 0, 'Nothing to change.')

// What a Brain moving in from Supabase sends: exactly what that connector's GET routes return.
const isoSchema = z.string().max(40).refine((s) => !Number.isNaN(Date.parse(s)), 'Not a date.').transform((s) => new Date(s).toISOString())
const importSchema = z.object({
  memories: z.array(z.object({
    id: z.number().int().positive().max(2 ** 31),
    content: z.string().trim().min(1).max(2000),
    category: z.string().trim().min(1).max(40).transform((s) => s.toLowerCase()),
    source: z.string().trim().min(1).max(60).transform((s) => s.toLowerCase()),
    created_at: isoSchema,
    updated_at: isoSchema,
    pinned: z.boolean().optional(),
  })).max(500).default([]),
  tasks: z.array(z.object({
    id: z.number().int().positive().max(2 ** 31),
    title: z.string().trim().min(1).max(300),
    notes: z.string().max(2000).nullable(),
    due: dateSchema.nullable(),
    priority: z.number().int().min(0).max(3),
    done: z.boolean(),
    done_at: isoSchema.nullable(),
    source: z.string().trim().min(1).max(40),
    created_at: isoSchema,
    updated_at: isoSchema,
  })).max(500).default([]),
  finish: z.boolean().optional(),
})

async function readJson(c: Context): Promise<unknown> {
  try { return await c.req.json() } catch { return null }
}

const taskJson = (t: Task) => ({
  id: t.id, title: t.title, notes: t.notes, due: t.due, priority: t.priority, done: t.done,
  done_at: t.done_at, source: t.source, created_at: t.created_at, updated_at: t.updated_at,
})

type Vars = { Variables: { brain: Brain; person: Person; label: string } }

export function buildApp(cfg: Config) {
  const log = cfg.log ?? ((l: string) => console.log(l))
  const clock = cfg.clock ?? Date.now
  mkdirSync(join(cfg.dataDir, 'brains'), { recursive: true, mode: 0o700 })
  // Private even when the folders already existed (made by systemd or by hand).
  chmodSync(cfg.dataDir, 0o700)
  chmodSync(join(cfg.dataDir, 'brains'), 0o700)
  const people = new People(join(cfg.dataDir, 'admin.db'))
  const limiter = new Limiter(5, 15 * 60_000, clock)
  const brains = new Map<string, Brain>()

  const brainFile = (id: string) => join(cfg.dataDir, 'brains', `${id}.db`)
  const openBrain = (id: string): Brain => {
    let b = brains.get(id)
    if (!b) {
      b = new Brain(brainFile(id), cfg.embedder)
      brains.set(id, b)
    }
    return b
  }
  const dropBrain = (id: string) => {
    brains.get(id)?.close()
    brains.delete(id)
    for (const suffix of ['', '-wal', '-shm']) rmSync(brainFile(id) + suffix, { force: true })
  }
  const connectorUrl = (key: string) => `${cfg.publicUrl}/b/${key}/mcp`
  const visitor = (c: Context): string => {
    if (cfg.trustProxy) {
      const ip = c.req.header('cf-connecting-ip')
      if (ip) return addressBucket(ip.slice(0, 64))
    }
    try { return addressBucket(getConnInfo(c).remote.address ?? '') } catch { return 'other' }
  }

  // Password checks (scrypt, 32 MB each) run at most 4 at a time, with a short queue; past that the
  // server says it's busy instead of letting a flood of sign-ins starve everything else.
  let checking = 0
  const waiting: (() => void)[] = []
  const slot = async (): Promise<(() => void) | null> => {
    if (checking >= 4) {
      if (waiting.length >= 16) return null
      await new Promise<void>((r) => waiting.push(r))
    }
    checking++
    return () => { checking--; waiting.shift()?.() }
  }

  // Per key: enough for any AI or app, not enough to keep the search model busy for everyone else.
  const keyCalls = new Limiter(240, 60_000, clock)

  const app = new Hono<Vars>()

  // Every answer: no caching, no sniffing, no referrer (paths carry keys). The log line names the
  // route's pattern, never its path, so keys, ids and names stay out of it.
  app.use('*', async (c, next) => {
    const t0 = clock()
    await next()
    c.header('Cache-Control', 'no-store')
    c.header('X-Content-Type-Options', 'nosniff')
    c.header('Referrer-Policy', 'no-referrer')
    c.header('X-Frame-Options', 'DENY')
    log(`${c.req.method} ${c.req.routePath} ${c.res.status} ${clock() - t0}ms`)
  })

  app.onError((err, c) => {
    log(`error ${c.req.method} ${c.req.routePath}: ${err.name}`)
    return c.json({ error: 'server_error' }, 500)
  })

  const small = bodyLimit({ maxSize: 256 * 1024, onError: (c) => c.json({ error: 'too_large' }, 413) })
  const large = bodyLimit({ maxSize: 8 * 1024 * 1024, onError: (c) => c.json({ error: 'too_large' }, 413) })

  app.get('/', (c) => c.html(`<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Brain Server</title><body style="font:16px system-ui;background:#0d0d16;color:#ddd;display:grid;place-items:center;min-height:90vh">
<p>This is a private Brain server. To use it, ask the person who runs it to add you, then sign in from the Brain app.</p>`))
  app.get('/health', (c) => c.json({ ok: true }))

  // ------------------------------------------------------------------------------------------
  // One person's Brain, behind a key.

  async function requireKey(c: Context<Vars>, next: Next) {
    const found = people.personForKey(c.req.param('key') ?? '')
    if (!found) return c.json({ error: 'not found' }, 404)
    // The JSON routes belong to the Brain app and the website (the dashboard key). The AIs' keys
    // only reach the MCP connector.
    if (c.req.path.includes('/api/') && found.label !== 'dashboard') return c.json({ error: 'not found' }, 404)
    const k = `key:${found.person.id}:${found.label}`
    if (keyCalls.blocked(k)) return c.json({ error: 'slow_down', message: 'Too many requests. Wait a minute, then try again.' }, 429)
    keyCalls.fail(k)
    c.set('person', found.person)
    c.set('label', found.label)
    c.set('brain', openBrain(found.person.id))
    await next()
  }

  app.all('/b/:key/mcp', small, requireKey, async (c) => {
    // Stateless: POST only (no long-lived GET stream), a fresh server + transport per request.
    if (c.req.method !== 'POST') return c.json({ error: 'method_not_allowed' }, 405, { Allow: 'POST' })
    const server = buildServer(c.get('brain'))
    const transport = new WebStandardStreamableHTTPServerTransport({ sessionIdGenerator: undefined })
    await server.connect(transport)
    return transport.handleRequest(c.req.raw)
  })

  app.get('/b/:key/api/memories', requireKey, async (c) => c.json(await c.get('brain').map()))

  // What a no-query recall starts every chat with. Only the user's apps can change it, never an AI.
  app.get('/b/:key/api/settings', requireKey, (c) => c.json({ start: c.get('brain').start() }))
  app.patch('/b/:key/api/settings', small, requireKey, async (c) => {
    const body = settingsSchema.safeParse(await readJson(c))
    if (!body.success) return c.json({ error: 'invalid', message: 'Choose "core" or "everything".' }, 400)
    c.get('brain').setStart(body.data.start)
    return c.json({ start: c.get('brain').start() })
  })

  app.get('/b/:key/api/search', requireKey, async (c) => {
    const q = (c.req.query('q') ?? '').slice(0, 200)
    const rows = await c.get('brain').search(q, 30)
    return c.json({ results: rows.map((r) => ({ id: r.id, score: Math.round(r.similarity * 1000) / 1000, pinned: r.pinned })) })
  })

  app.post('/b/:key/api/memories', small, requireKey, async (c) => {
    const body = createSchema.safeParse(await readJson(c))
    if (!body.success) return c.json({ error: 'invalid', message: 'Write the memory as 1 to 2000 characters.' }, 400)
    if (c.get('brain').counts().memories >= MAX_MEMORIES) return c.json({ error: 'full', message: `This Brain is full (${MAX_MEMORIES} memories). Delete some to make room.` }, 409)
    const result = await c.get('brain').save(body.data.content, body.data.category, 'dashboard')
    if (!result.saved) return c.json({ error: 'duplicate', id: result.dupe.id, content: result.dupe.content }, 409)
    return c.json({ id: result.id }, 201)
  })

  app.patch('/b/:key/api/memories/:id', small, requireKey, async (c) => {
    const id = idSchema.safeParse(c.req.param('id'))
    const body = patchSchema.safeParse(await readJson(c))
    if (!id.success || !body.success) return c.json({ error: 'invalid', message: 'Nothing valid to change.' }, 400)
    const ok = await c.get('brain').update(id.data, body.data.content, body.data.category, body.data.pinned)
    return ok ? c.json({ id: id.data }) : c.json({ error: 'not_found' }, 404)
  })

  app.delete('/b/:key/api/memories/:id', requireKey, async (c) => {
    const id = idSchema.safeParse(c.req.param('id'))
    if (!id.success) return c.json({ error: 'invalid' }, 400)
    return c.get('brain').forget(id.data) ? c.body(null, 204) : c.json({ error: 'not_found' }, 404)
  })

  app.get('/b/:key/api/tasks', requireKey, async (c) => {
    const which = c.req.query('show') === 'all' ? 'all' : c.req.query('show') === 'done' ? 'done' : 'open'
    return c.json({ tasks: c.get('brain').listTasks(which).map(taskJson) })
  })

  app.post('/b/:key/api/tasks', small, requireKey, async (c) => {
    const body = taskCreateSchema.safeParse(await readJson(c))
    if (!body.success) return c.json({ error: 'invalid', message: 'Give the task a title of 1 to 300 characters, and any due date as a real YYYY-MM-DD date.' }, 400)
    return c.json(taskJson(c.get('brain').addTask({ ...body.data, source: body.data.source ?? 'app' })), 201)
  })

  app.patch('/b/:key/api/tasks/:id', small, requireKey, async (c) => {
    const id = idSchema.safeParse(c.req.param('id'))
    const body = taskPatchSchema.safeParse(await readJson(c))
    if (!id.success || !body.success) return c.json({ error: 'invalid', message: 'Nothing valid to change.' }, 400)
    const t = c.get('brain').patchTask(id.data, body.data)
    return t ? c.json(taskJson(t)) : c.json({ error: 'not_found' }, 404)
  })

  app.delete('/b/:key/api/tasks/:id', requireKey, async (c) => {
    const id = idSchema.safeParse(c.req.param('id'))
    if (!id.success) return c.json({ error: 'invalid' }, 400)
    return c.get('brain').deleteTask(id.data) ? c.body(null, 204) : c.json({ error: 'not_found' }, 404)
  })

  // Only on Brain Server: who this key belongs to (the app's Settings shows it).
  app.get('/b/:key/api/account', requireKey, (c) =>
    c.json({ name: c.get('person').name, server: cfg.publicUrl, kind: 'brain-server', counts: c.get('brain').counts() }))

  // Moving in from another Brain: the dashboard key only, and only into a Brain nothing else has
  // written to yet. Sent in batches; `finish` closes it.
  app.post('/b/:key/api/import', large, requireKey, async (c) => {
    if (c.get('label') !== 'dashboard') return c.json({ error: 'not found' }, 404)
    const brain = c.get('brain')
    if (!brain.importOpen()) {
      return c.json({ error: 'not_empty', message: 'This Brain already has notes in it, so nothing was moved in. Ask the person who runs the server for a fresh account.' }, 409)
    }
    const body = importSchema.safeParse(await readJson(c))
    if (!body.success) return c.json({ error: 'invalid', message: "Some of what was sent isn't a memory or task this Brain can keep." }, 400)
    const { memories, tasks, finish } = body.data
    const mIds = new Set(memories.map((m) => m.id))
    const tIds = new Set(tasks.map((t) => t.id))
    if (mIds.size !== memories.length || tIds.size !== tasks.length
      || memories.some((m) => brain.hasMemoryId(m.id)) || tasks.some((t) => brain.hasTaskId(t.id))) {
      return c.json({ error: 'conflict', message: 'Some of these were already moved in.' }, 409)
    }
    if (brain.counts().memories + memories.length > MAX_MEMORIES) {
      return c.json({ error: 'full', message: `A Brain on this server holds up to ${MAX_MEMORIES} memories.` }, 409)
    }
    const counts = await brain.import(memories, tasks as Task[])
    if (!counts) return c.json({ error: 'conflict', message: 'This Brain changed while moving in, so nothing more was moved. Ask the person who runs the server for a fresh account.' }, 409)
    if (finish) brain.finishImport()
    log(`import ${memories.length} memories, ${tasks.length} tasks`)
    return c.json({ ok: true, counts })
  })

  // ------------------------------------------------------------------------------------------
  // Sign in: a name and the password the admin gave them. Makes fresh keys for this Mac.

  app.post('/signin', small, async (c) => {
    // JSON only: a form on another site can't send it without a preflight, so it can't drive
    // sign-in failures from visitors' browsers.
    if (!(c.req.header('content-type') ?? '').toLowerCase().startsWith('application/json')) {
      return c.json({ error: 'invalid', message: 'Type your name and password.' }, 400)
    }
    const ip = `ip:${visitor(c)}`
    const raw = (await readJson(c)) as { name?: unknown; password?: unknown } | null
    const name = typeof raw?.name === 'string' ? raw.name.slice(0, 60) : ''
    const password = typeof raw?.password === 'string' ? raw.password.slice(0, 200) : ''
    const who = `name:${nameKey(name)}`
    if (limiter.blocked(ip, who)) {
      return c.json({ error: 'locked', message: 'Too many wrong tries. Wait 15 minutes, then try again.' }, 429)
    }
    if (!name || !password) return c.json({ error: 'invalid', message: 'Type your name and password.' }, 400)
    // Charge the try before the slow check, so parallel tries can't slip past the limit.
    limiter.fail(ip, who)
    const release = await slot()
    if (!release) {
      limiter.undo(ip, who)
      return c.json({ error: 'busy', message: 'The server is busy. Wait a moment, then try again.' }, 503)
    }
    let person
    try { person = await people.verify(name, password) } finally { release() }
    if (!person) {
      // Only names on the list are written to the sign-in log, so nothing typed by a stranger
      // (or a password typed into the name box) ends up on the admin's page.
      people.log(people.nameExists(name) ? name : '(a name not on the list)', 'person', false)
      return c.json({ error: 'wrong', message: "That name and password don't match. Check them with the person who runs this server." }, 401)
    }
    limiter.undo(ip)
    limiter.clear(who)
    if (person.status !== 'active') {
      people.log(person.name, 'person', false)
      return c.json({ error: 'paused', message: 'Your access to this server is paused. Ask the person who runs it.' }, 403)
    }
    openBrain(person.id)   // makes their Brain the first time
    const keys = people.issueKeys(person.id)
    people.log(person.name, 'person', true)
    const connectors = Object.fromEntries(LABELS.map((l) => [l, connectorUrl(keys[l])]))
    return c.json({ name: person.name, server: cfg.publicUrl, connectors })
  })

  // ------------------------------------------------------------------------------------------
  // The admin dashboard. A session cookie (HttpOnly, SameSite=Strict) plus a header a page on
  // another site can't send without a preflight this server never approves.

  const cookieOf = (c: Context) => {
    const m = (c.req.header('cookie') ?? '').match(new RegExp(`(?:^|;\\s*)${ADMIN_COOKIE}=([A-Za-z0-9_-]{20,100})`))
    return m?.[1]
  }
  const setCookie = (c: Context, value: string, maxAge: number) => {
    c.header('Set-Cookie', `${ADMIN_COOKIE}=${value}; Path=/admin; HttpOnly; SameSite=Strict; Max-Age=${maxAge}${cfg.secureCookies === false ? '' : '; Secure'}`)
  }
  const sameSite = (c: Context) => {
    if (c.req.header('x-brain-admin') !== '1') return false
    const origin = c.req.header('origin')
    return !origin || origin === cfg.publicUrl
  }

  async function requireAdmin(c: Context<Vars>, next: Next) {
    if (!sameSite(c)) return c.json({ error: 'forbidden' }, 403)
    if (!people.sessionValid(cookieOf(c))) return c.json({ error: 'signed_out' }, 401)
    await next()
  }

  const adminHeaders = (c: Context) => {
    c.header('Content-Security-Policy', "default-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
  }
  const types: Record<string, string> = { html: 'text/html; charset=utf-8', css: 'text/css; charset=utf-8', js: 'text/javascript; charset=utf-8', svg: 'image/svg+xml' }
  const WEBAUTHN_JS = new URL('../node_modules/@simplewebauthn/browser/dist/bundle/index.umd.min.js', import.meta.url).pathname
  const serveAdmin = (c: Context, file: string) => {
    adminHeaders(c)
    const ext = file.split('.').pop()!
    const path = file === 'webauthn.js' ? WEBAUTHN_JS : join(ADMIN_DIR, file)
    return c.body(readFileSync(path), 200, { 'Content-Type': types[ext] })
  }
  app.get('/admin', (c) => c.redirect('/admin/', 302))
  app.get('/admin/', (c) => serveAdmin(c, 'index.html'))
  app.get('/admin/:file{(admin\\.css|admin\\.js|webauthn\\.js|icon\\.svg)}', (c) => serveAdmin(c, c.req.param('file')))

  // Passkey sign-in (Touch ID), the same way as the server panel: discoverable passkeys, user
  // verification every time, each challenge good once for five minutes.
  // At most 5 waiting challenges per address (its oldest goes first), so nobody can push the
  // admin's out by asking for lots of them.
  const challenges = new Map<string, { expires: number; setup: string | null; ip: string }>()
  const addChallenge = (c: Context, ch: string, setup: string | null) => {
    const t = clock()
    const ip = visitor(c)
    for (const [k, v] of challenges) if (v.expires <= t) challenges.delete(k)
    const mine = [...challenges].filter(([, v]) => v.ip === ip)
    if (mine.length >= 5) challenges.delete(mine[0][0])
    if (challenges.size >= 5000) challenges.delete(challenges.keys().next().value!)
    challenges.set(ch, { expires: t + 5 * 60_000, setup, ip })
  }
  const takeChallenge = (ch: string, setup: string | null) => {
    const r = challenges.get(ch)
    challenges.delete(ch)
    return !!r && r.expires > clock() && r.setup === setup
  }
  const rpID = new URL(cfg.publicUrl).hostname
  const origin = cfg.publicUrl
  // Any admin auth request, per address (IPv6 by /64): generous for a person, tight for a script.
  // No shared bucket for everyone: that would let a stranger lock the admin out. Passkeys can't be
  // guessed, so per-address limits are enough.
  const authCalls = new Limiter(30, 60_000, clock)
  const authFails = new Limiter(10, 15 * 60_000, clock)
  const limitedAuth = (c: Context) => {
    const ip = `admin:${visitor(c)}`
    if (authCalls.blocked(ip) || authFails.blocked(ip)) return true
    authCalls.fail(ip)
    return false
  }
  const authFailed = (c: Context) => authFails.fail(`admin:${visitor(c)}`)
  const isObj = (v: unknown): v is Record<string, unknown> => typeof v === 'object' && v !== null && !Array.isArray(v)
  const tooMany = (c: Context) => c.json({ error: 'locked', message: 'Too many tries. Wait 15 minutes, then try again.' }, 429)
  const startSession = (c: Context) => setCookie(c, people.newSession(SESSION_HOURS), SESSION_HOURS * 3600)

  app.get('/admin/api/session', (c) => {
    if (!sameSite(c)) return c.json({ error: 'forbidden' }, 403)
    return c.json({ signedIn: people.sessionValid(cookieOf(c)), hasPasskey: people.hasPasskey() })
  })

  app.post('/admin/api/login/options', small, async (c) => {
    if (!sameSite(c)) return c.json({ error: 'forbidden' }, 403)
    if (limitedAuth(c)) return tooMany(c)
    const options = await generateAuthenticationOptions({ rpID, userVerification: 'required', allowCredentials: [], timeout: 60_000 })
    addChallenge(c, options.challenge, null)
    return c.json(options)
  })

  app.post('/admin/api/login/verify', small, async (c) => {
    if (!sameSite(c)) return c.json({ error: 'forbidden' }, 403)
    if (limitedAuth(c)) return tooMany(c)
    const response = (await readJson(c)) as AuthenticationResponseJSON | null
    const fail = () => {
      authFailed(c)
      people.log('admin', 'admin', false)
      return c.json({ error: 'sign_in_failed', message: "That passkey didn't sign you in. Use the one you set up for this server." }, 401)
    }
    if (!isObj(response) || typeof response.id !== 'string' || response.id.length > 1024 || !isObj(response.response)) return fail()
    const stored = people.passkey(response.id)
    if (!stored) return fail()
    try {
      const result = await verifyAuthenticationResponse({
        response,
        expectedChallenge: (ch) => takeChallenge(ch, null),
        expectedOrigin: origin,
        expectedRPID: rpID,
        requireUserVerification: true,
        credential: { id: stored.id, publicKey: new Uint8Array(Buffer.from(stored.publicKey, 'base64url')), counter: stored.counter, transports: stored.transports as AuthenticatorTransport[] },
      })
      if (!result.verified) return fail()
      people.passkeyUsed(stored.id, result.authenticationInfo.newCounter)
    } catch {
      return fail()
    }
    people.log('admin', 'admin', true)
    startSession(c)
    return c.json({ ok: true })
  })

  // The setup link is /admin/#setup=<token>: the page posts the token, so it never sits in a URL the
  // server (or Cloudflare) logs.
  app.post('/admin/api/setup/check', small, async (c) => {
    if (!sameSite(c)) return c.json({ error: 'forbidden' }, 403)
    if (limitedAuth(c)) return tooMany(c)
    const raw = await readJson(c)
    if (!people.checkSetupToken(isObj(raw) ? raw.token : null)) {
      authFailed(c)
      return c.json({ error: 'link_used_or_expired', message: 'This setup link was used or has expired. Make a new one on the server.' }, 410)
    }
    return c.json({ ok: true })
  })

  app.post('/admin/api/setup/options', small, async (c) => {
    if (!sameSite(c)) return c.json({ error: 'forbidden' }, 403)
    if (limitedAuth(c)) return tooMany(c)
    const raw = await readJson(c)
    const hash = people.checkSetupToken(isObj(raw) ? raw.token : null)
    if (!hash) {
      authFailed(c)
      return c.json({ error: 'link_used_or_expired', message: 'This setup link was used or has expired. Make a new one on the server.' }, 410)
    }
    const options = await generateRegistrationOptions({
      rpName: 'Brain Server', rpID,
      userID: new Uint8Array(people.adminUserId()) as Uint8Array<ArrayBuffer>,
      userName: 'Brain Server admin', userDisplayName: 'Brain Server admin',
      attestationType: 'none', timeout: 120_000,
      authenticatorSelection: { residentKey: 'required', requireResidentKey: true, userVerification: 'required' },
    })
    addChallenge(c, options.challenge, hash)
    return c.json(options)
  })

  app.post('/admin/api/setup/verify', small, async (c) => {
    if (!sameSite(c)) return c.json({ error: 'forbidden' }, 403)
    if (limitedAuth(c)) return tooMany(c)
    const raw = await readJson(c)
    const body = isObj(raw) ? raw : {}
    const hash = people.checkSetupToken(body.token)
    const response = body.response as RegistrationResponseJSON | undefined
    if (!hash) {
      authFailed(c)
      return c.json({ error: 'link_used_or_expired', message: 'This setup link was used or has expired. Make a new one on the server.' }, 410)
    }
    if (!isObj(response) || typeof response.id !== 'string' || !isObj(response.response)) {
      authFailed(c)
      return c.json({ error: 'invalid' }, 400)
    }
    let info
    try {
      const result = await verifyRegistrationResponse({
        response, expectedChallenge: (ch) => takeChallenge(ch, hash), expectedOrigin: origin, expectedRPID: rpID, requireUserVerification: true,
      })
      if (!result.verified) throw new Error('not verified')
      info = result.registrationInfo
    } catch {
      authFailed(c)
      return c.json({ error: 'setup_failed', message: "The passkey wasn't saved. Try the link again." }, 400)
    }
    // Spend the link first: if two tabs race, only one saves a passkey.
    if (!people.spendSetupToken(hash)) return c.json({ error: 'link_used_or_expired', message: 'This setup link was used or has expired. Make a new one on the server.' }, 410)
    people.addPasskey({
      id: info.credential.id,
      publicKey: Buffer.from(info.credential.publicKey).toString('base64url'),
      counter: info.credential.counter,
      transports: info.credential.transports ?? [],
    })
    log('admin added a passkey')
    people.log('admin', 'admin', true)
    startSession(c)
    return c.json({ ok: true })
  })

  app.post('/admin/api/logout', requireAdmin, (c) => {
    people.endSession(cookieOf(c))
    setCookie(c, 'x'.repeat(20), 0)
    return c.json({ ok: true })
  })

  app.get('/admin/api/state', requireAdmin, (c) => {
    const list = people.list().map((p) => {
      const exists = existsSync(brainFile(p.id))
      const counts = exists ? openBrain(p.id).counts() : { memories: 0, tasks: 0 }
      return { ...p, memories: counts.memories, tasks: counts.tasks, keys: people.keyCount(p.id), last_used: people.lastUsed(p.id) }
    })
    let diskBytes = 0
    for (const f of readdirSync(cfg.dataDir, { recursive: true }) as string[]) {
      try { const s = statSync(join(cfg.dataDir, f)); if (s.isFile()) diskBytes += s.size } catch { /* gone */ }
    }
    let lastBackup: string | null = null
    if (cfg.backupDir && existsSync(cfg.backupDir)) {
      const times = readdirSync(cfg.backupDir).map((f) => statSync(join(cfg.backupDir!, f)).mtimeMs)
      if (times.length) lastBackup = new Date(Math.max(...times)).toISOString()
    }
    return c.json({ server: cfg.publicUrl, people: list, signins: people.recentSignins(), diskBytes, lastBackup, passkeys: people.passkeys() })
  })

  app.post('/admin/api/people', small, requireAdmin, async (c) => {
    const raw = (await readJson(c)) as { name?: unknown } | null
    const name = nameSchema.safeParse(raw?.name)
    if (!name.success) return c.json({ error: 'invalid', message: 'Use a name of 1 to 40 letters, numbers, spaces, dots, dashes or apostrophes.' }, 400)
    const added = await people.add(name.data)
    if (!added) return c.json({ error: 'taken', message: 'Someone with that name is already on the list. Add a last initial.' }, 409)
    log('admin added a person')
    return c.json({ person: added.person, password: added.password, server: cfg.publicUrl }, 201)
  })

  const pid = (c: Context) => c.req.param('id') ?? ''
  const personRoute = (path: string) => `/admin/api/people/:id{[A-Za-z0-9_-]{8,20}}${path}`

  app.post(personRoute('/password'), requireAdmin, async (c) => {
    const pw = await people.resetPassword(pid(c))
    return pw ? c.json({ password: pw, server: cfg.publicUrl }) : c.json({ error: 'not_found' }, 404)
  })
  app.post(personRoute('/pause'), requireAdmin, (c) =>
    people.setStatus(pid(c), 'paused') ? c.json({ ok: true }) : c.json({ error: 'not_found' }, 404))
  app.post(personRoute('/resume'), requireAdmin, (c) =>
    people.setStatus(pid(c), 'active') ? c.json({ ok: true }) : c.json({ error: 'not_found' }, 404))
  app.post(personRoute('/signout'), requireAdmin, (c) =>
    people.get(pid(c)) ? c.json({ removed: people.signOutEverywhere(pid(c)) }) : c.json({ error: 'not_found' }, 404))
  app.delete(personRoute(''), small, requireAdmin, async (c) => {
    const p = people.get(pid(c))
    if (!p) return c.json({ error: 'not_found' }, 404)
    const raw = (await readJson(c)) as { confirm?: unknown } | null
    if (typeof raw?.confirm !== 'string' || nameKey(raw.confirm) !== nameKey(p.name)) {
      return c.json({ error: 'confirm', message: `Type ${p.name} to remove them.` }, 400)
    }
    people.remove(p.id)
    dropBrain(p.id)
    log('admin removed a person')
    return c.json({ ok: true })
  })

  app.all('*', (c) => c.json({ error: 'not found' }, 404))

  const close = () => {
    for (const b of brains.values()) b.close()
    brains.clear()
    people.close()
  }
  return { app, people, close, openBrain }
}
