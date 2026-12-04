// The server's own records (admin.db): who may use it, their keys, the admin's passkeys, admin
// sessions and a short sign-in log. Never anyone's memories: those live in each person's own file.
// Passwords are kept only as scrypt hashes and keys only as SHA-256 hashes.
import Database from 'better-sqlite3'
import { createHash, randomBytes, randomInt, scrypt as scryptCb, timingSafeEqual } from 'node:crypto'
import { isIP } from 'node:net'
import { promisify } from 'node:util'

const scrypt = promisify(scryptCb) as (pw: string, salt: Buffer, len: number, opts: object) => Promise<Buffer>
const SCRYPT = { N: 1 << 15, r: 8, p: 1, maxmem: 64 * 1024 * 1024 }

export const LABELS = ['claude', 'chatgpt', 'perplexity', 'dashboard'] as const
export type Label = (typeof LABELS)[number]

export type Person = {
  id: string; name: string; status: 'active' | 'paused'; created_at: string; last_signin: string | null
}

const SCHEMA = `
create table if not exists people (
  id text primary key,
  name text not null,
  name_key text not null unique,
  pw_hash text not null,
  status text not null default 'active' check (status in ('active', 'paused')),
  created_at text not null,
  last_signin text
);
create table if not exists keys (
  key_hash text primary key,
  person_id text not null references people(id) on delete cascade,
  label text not null,
  created_at text not null,
  last_used text
);
create index if not exists keys_person_idx on keys (person_id);
create table if not exists settings (k text primary key, v text not null);
create table if not exists passkeys (
  id text primary key,
  public_key text not null,
  counter integer not null,
  transports text not null,
  created_at text not null,
  last_used text
);
create table if not exists setup_tokens (
  token_hash text primary key,
  expires_at integer not null,
  used integer not null default 0
);
create table if not exists sessions (
  token_hash text primary key,
  expires_at integer not null
);
create table if not exists signins (
  id integer primary key autoincrement,
  at text not null,
  who text not null,
  kind text not null,
  ok integer not null
);
`

export type StoredPasskey = { id: string; publicKey: string; counter: number; transports: string[]; createdAt: string; lastUsed: string | null }

export const sha256 = (s: string) => createHash('sha256').update(s).digest('hex')
export const nameKey = (name: string) => name.trim().toLowerCase().replace(/\s+/g, ' ')
const now = () => new Date().toISOString()

/** 20 characters from an alphabet with no look-alikes (no 0/o, 1/l/i), in groups of five. About 99 bits. */
export function newPassword(): string {
  const abc = 'abcdefghjkmnpqrstuvwxyz23456789'
  let s = ''
  for (let i = 0; i < 20; i++) s += abc[randomInt(abc.length)]
  return s.match(/.{5}/g)!.join('-')
}
/** How a typed password is compared: case, spaces and dashes don't matter. */
export const normalisePassword = (pw: string) => pw.toLowerCase().replace(/[\s-]+/g, '')

export async function hashPassword(pw: string): Promise<string> {
  const salt = randomBytes(16)
  const h = await scrypt(pw, salt, 32, SCRYPT)
  return `scrypt$${salt.toString('base64')}$${h.toString('base64')}`
}

export async function checkPassword(pw: string, stored: string): Promise<boolean> {
  const [kind, salt, hash] = stored.split('$')
  if (kind !== 'scrypt' || !salt || !hash) return false
  const want = Buffer.from(hash, 'base64')
  const got = await scrypt(pw, Buffer.from(salt, 'base64'), want.length, SCRYPT)
  return got.length === want.length && timingSafeEqual(got, want)
}

// A hash to check against when a name doesn't exist, so a wrong name takes as long as a wrong password.
let dummy: Promise<string> | null = null
const dummyHash = () => (dummy ??= hashPassword(randomBytes(12).toString('hex')))

export class People {
  readonly db: Database.Database

  constructor(file: string) {
    this.db = new Database(file)
    this.db.pragma('journal_mode = WAL')
    this.db.pragma('foreign_keys = ON')
    this.db.exec(SCHEMA)
  }

  close() { this.db.close() }

  // ------------------------------------------------------------------------------------------
  // People

  list(): Person[] {
    return this.db.prepare('select id, name, status, created_at, last_signin from people order by name_key').all() as Person[]
  }

  get(id: string): Person | undefined {
    return this.db.prepare('select id, name, status, created_at, last_signin from people where id = ?').get(id) as Person | undefined
  }

  /** Adds a person and returns their password (shown once, never stored). Null if the name is taken. */
  async add(name: string): Promise<{ person: Person; password: string } | null> {
    const key = nameKey(name)
    if (this.db.prepare('select 1 from people where name_key = ?').get(key)) return null
    const password = newPassword()
    const id = randomBytes(9).toString('base64url')
    this.db.prepare('insert into people (id, name, name_key, pw_hash, created_at) values (?, ?, ?, ?, ?)')
      .run(id, name.trim().replace(/\s+/g, ' '), key, await hashPassword(normalisePassword(password)), now())
    return { person: this.get(id)!, password }
  }

  /**
   * A new password. The old one stops working at once, and so does every key it handed out: a new
   * password is for a lost or leaked one, so whoever used the old one is signed out everywhere too.
   */
  async resetPassword(id: string): Promise<string | null> {
    if (!this.get(id)) return null
    const password = newPassword()
    const hash = await hashPassword(normalisePassword(password))
    this.db.transaction(() => {
      this.db.prepare('update people set pw_hash = ? where id = ?').run(hash, id)
      this.db.prepare('delete from keys where person_id = ?').run(id)
    })()
    return password
  }

  setStatus(id: string, status: 'active' | 'paused'): boolean {
    return this.db.prepare('update people set status = ? where id = ?').run(status, id).changes > 0
  }

  /** Every key this person has: their AIs and apps stop working until they sign in again. */
  signOutEverywhere(id: string): number {
    return this.db.prepare('delete from keys where person_id = ?').run(id).changes
  }

  remove(id: string): boolean {
    return this.db.prepare('delete from people where id = ?').run(id).changes > 0   // keys go with it (cascade)
  }

  nameExists(name: string): boolean {
    return !!this.db.prepare('select 1 from people where name_key = ?').get(nameKey(name))
  }

  /** Checks a sign-in. The same work is done whether the name exists or not. */
  async verify(name: string, password: string): Promise<Person | null> {
    const row = this.db.prepare('select id, pw_hash, status from people where name_key = ?').get(nameKey(name)) as
      { id: string; pw_hash: string; status: string } | undefined
    const ok = await checkPassword(normalisePassword(password), row?.pw_hash ?? (await dummyHash()))
    if (!row || !ok) return null
    return this.get(row.id)!
  }

  // ------------------------------------------------------------------------------------------
  // Keys: one per AI or app per Mac, stored as hashes, like the Supabase connector's brain_keys.

  /** A fresh key for each label; returns the raw keys (only the hashes are kept). */
  issueKeys(personId: string): Record<Label, string> {
    const out = {} as Record<Label, string>
    const ins = this.db.prepare('insert into keys (key_hash, person_id, label, created_at) values (?, ?, ?, ?)')
    this.db.transaction(() => {
      for (const label of LABELS) {
        const key = randomBytes(32).toString('base64url')
        ins.run(sha256(key), personId, label, now())
        out[label] = key
      }
    })()
    this.db.prepare('update people set last_signin = ? where id = ?').run(now(), personId)
    // Keep the keys of the newest 20 sign-ins; older ones (a Mac long since wiped) stop working.
    this.db.prepare(`delete from keys where person_id = ? and key_hash not in
      (select key_hash from keys where person_id = ? order by created_at desc, rowid desc limit ?)`).run(personId, personId, 20 * LABELS.length)
    return out
  }

  /** The active person a key belongs to, or null (unknown key, or a paused or removed person). */
  personForKey(key: string): { person: Person; label: string } | null {
    if (!key || key.length > 200) return null
    const row = this.db.prepare(`select p.id, k.label, k.key_hash, k.last_used from keys k join people p on p.id = k.person_id
      where k.key_hash = ? and p.status = 'active'`).get(sha256(key)) as { id: string; label: string; key_hash: string; last_used: string | null } | undefined
    if (!row) return null
    // Note when it was last used, at most once an hour (it's shown on the admin dashboard).
    const t = now()
    if (!row.last_used || Date.parse(t) - Date.parse(row.last_used) > 3600_000) {
      this.db.prepare('update keys set last_used = ? where key_hash = ?').run(t, row.key_hash)
    }
    return { person: this.get(row.id)!, label: row.label }
  }

  keyCount(personId: string): number {
    return (this.db.prepare('select count(*) as n from keys where person_id = ?').get(personId) as { n: number }).n
  }

  lastUsed(personId: string): string | null {
    return (this.db.prepare('select max(last_used) as t from keys where person_id = ?').get(personId) as { t: string | null }).t
  }

  // ------------------------------------------------------------------------------------------
  // The admin signs in with a passkey (Touch ID), as on the server panel. Only public keys and
  // counters are kept. A passkey is added through a one-time setup link from the command line.

  hasPasskey(): boolean {
    return !!this.db.prepare('select 1 from passkeys').get()
  }

  passkey(id: string): StoredPasskey | undefined {
    const r = this.db.prepare('select * from passkeys where id = ?').get(id) as
      { id: string; public_key: string; counter: number; transports: string; created_at: string; last_used: string | null } | undefined
    return r && { id: r.id, publicKey: r.public_key, counter: r.counter, transports: JSON.parse(r.transports), createdAt: r.created_at, lastUsed: r.last_used }
  }

  passkeys(): { createdAt: string; lastUsed: string | null }[] {
    return (this.db.prepare('select created_at, last_used from passkeys order by created_at').all() as { created_at: string; last_used: string | null }[])
      .map((r) => ({ createdAt: r.created_at, lastUsed: r.last_used }))
  }

  addPasskey(p: { id: string; publicKey: string; counter: number; transports: string[] }) {
    this.db.prepare('insert or replace into passkeys (id, public_key, counter, transports, created_at) values (?, ?, ?, ?, ?)')
      .run(p.id, p.publicKey, p.counter, JSON.stringify(p.transports), now())
  }

  passkeyUsed(id: string, counter: number) {
    this.db.prepare('update passkeys set counter = ?, last_used = ? where id = ?').run(counter, now(), id)
  }

  removePasskeys(): number {
    this.db.prepare('delete from sessions').run()
    return this.db.prepare('delete from passkeys').run().changes
  }

  /** The one WebAuthn user handle every admin passkey belongs to (random, made once). */
  adminUserId(): Uint8Array {
    const row = this.db.prepare("select v from settings where k = 'admin_user'").get() as { v: string } | undefined
    if (row) return new Uint8Array(Buffer.from(row.v, 'base64url'))
    const id = randomBytes(32)
    this.db.prepare("insert into settings (k, v) values ('admin_user', ?)").run(id.toString('base64url'))
    return new Uint8Array(id)
  }

  /** A one-time setup link's token, good for 10 minutes. Only its hash is kept. */
  newSetupToken(): string {
    const token = randomBytes(32).toString('base64url')
    this.db.prepare('delete from setup_tokens where expires_at < ?').run(Date.now() - 86_400_000)
    this.db.prepare('insert into setup_tokens (token_hash, expires_at) values (?, ?)').run(sha256(token), Date.now() + 10 * 60_000)
    return token
  }

  /** The token's hash when it is unused and unexpired, else null. */
  checkSetupToken(token: unknown): string | null {
    if (typeof token !== 'string' || !/^[A-Za-z0-9_-]{43}$/.test(token)) return null
    const hash = sha256(token)
    const r = this.db.prepare('select expires_at, used from setup_tokens where token_hash = ?').get(hash) as { expires_at: number; used: number } | undefined
    return r && !r.used && r.expires_at > Date.now() ? hash : null
  }

  /** Spends a token; false if it was already spent or expired (two tabs racing). */
  spendSetupToken(hash: string): boolean {
    return this.db.prepare('update setup_tokens set used = 1 where token_hash = ? and used = 0 and expires_at > ?').run(hash, Date.now()).changes > 0
  }

  newSession(hours: number): string {
    const token = randomBytes(32).toString('base64url')
    this.db.prepare('delete from sessions where expires_at < ?').run(Date.now())
    this.db.prepare('insert into sessions (token_hash, expires_at) values (?, ?)').run(sha256(token), Date.now() + hours * 3600_000)
    return token
  }

  sessionValid(token: string | undefined): boolean {
    if (!token || token.length > 100) return false
    const row = this.db.prepare('select expires_at from sessions where token_hash = ?').get(sha256(token)) as { expires_at: number } | undefined
    return !!row && row.expires_at > Date.now()
  }

  endSession(token: string | undefined) {
    if (token) this.db.prepare('delete from sessions where token_hash = ?').run(sha256(token))
  }

  endAllSessions() { this.db.prepare('delete from sessions').run() }

  // ------------------------------------------------------------------------------------------
  // Sign-in log (no addresses kept)

  log(who: string, kind: 'person' | 'admin', ok: boolean) {
    this.db.prepare('insert into signins (at, who, kind, ok) values (?, ?, ?, ?)').run(now(), who.slice(0, 60), kind, ok ? 1 : 0)
    this.db.prepare('delete from signins where id <= (select max(id) - 500 from signins)').run()
  }

  recentSignins(limit = 40): { at: string; who: string; kind: string; ok: boolean }[] {
    return (this.db.prepare('select at, who, kind, ok from signins order by id desc limit ?').all(limit) as
      { at: string; who: string; kind: string; ok: number }[]).map((r) => ({ ...r, ok: !!r.ok }))
  }
}

/**
 * The address a limit counts against: IPv4 as it is, IPv6 by its /64 (one home or phone gets a
 * whole /64, so counting single addresses would give an attacker endless fresh buckets). Anything
 * that isn't an address counts as one shared bucket.
 */
export function addressBucket(raw: string): string {
  const ip = raw.trim().replace(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/i, '$1')
  const kind = isIP(ip)
  if (kind === 4) return ip
  if (kind !== 6) return 'other'
  // Expand :: and keep the first four groups.
  const [head, tail = ''] = ip.toLowerCase().split('::')
  const h = head ? head.split(':') : []
  const t = ip.includes('::') ? (tail ? tail.split(':') : []) : []
  const groups = ip.includes('::') ? [...h, ...Array(8 - h.length - t.length).fill('0'), ...t] : h
  return groups.slice(0, 4).map((g) => g.replace(/^0+(?=.)/, '')).join(':') + '::/64'
}

/**
 * Failed sign-ins, in memory only: 5 failures for a name or from one address within 15 minutes
 * locks that name or address for 15 minutes.
 */
export class Limiter {
  private readonly fails = new Map<string, number[]>()
  private readonly max: number
  private readonly windowMs: number
  private readonly clock: () => number

  constructor(max = 5, windowMs = 15 * 60_000, clock: () => number = Date.now) {
    this.max = max
    this.windowMs = windowMs
    this.clock = clock
  }

  private recent(key: string): number[] {
    const t = this.clock()
    const list = (this.fails.get(key) ?? []).filter((x) => t - x < this.windowMs)
    if (list.length) this.fails.set(key, list)
    else this.fails.delete(key)
    return list
  }

  blocked(...keys: string[]): boolean {
    return keys.some((k) => this.recent(k).length >= this.max)
  }

  fail(...keys: string[]) {
    for (const k of keys) this.fails.set(k, [...this.recent(k), this.clock()])
    // Never grows without bound, and never forgets a live lockout to make room: expired entries
    // go first, then the oldest ones that aren't locked.
    if (this.fails.size > 20_000) {
      for (const k of [...this.fails.keys()]) if (this.recent(k).length === 0) this.fails.delete(k)
      for (const k of [...this.fails.keys()]) {
        if (this.fails.size <= 15_000) break
        if (this.recent(k).length < this.max) this.fails.delete(k)
      }
    }
  }

  /** Takes back the newest failure recorded for these keys (a sign-in charged up front that worked). */
  undo(...keys: string[]) {
    for (const k of keys) {
      const list = this.fails.get(k)
      if (!list) continue
      list.pop()
      if (!list.length) this.fails.delete(k)
    }
  }

  clear(key: string) { this.fails.delete(key) }
}
