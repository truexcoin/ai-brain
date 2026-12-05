// One person's Brain: their memories and to-do list in a SQLite file of their own. It does what
// supabase/functions/brain/index.ts does with Postgres, with the same thresholds, the same answers and
// the same shapes, so the Mac app and the website can't tell the two apart.
import Database from 'better-sqlite3'
import type { Embedder } from './embed.ts'

// The same numbers as the Supabase connector (measured on gte-small, the model both use).
// Measured on gte-small: unrelated short queries score up to ~0.81 against a real Brain's notes
// ("BRAIN SYSTEM TEST" against an ACT note), while true matches score 0.83 and up.
export const MATCH_THRESHOLD = 0.85
export const MATCH_SPREAD = 0.05
export const DUPLICATE_THRESHOLD = 0.985
export const LINK_THRESHOLD = 0.86
export const LINKS_PER_MEMORY = 2
/** The most memories one Brain holds here, so the map and search stay quick for everyone. */
export const MAX_MEMORIES = 5000
/** How long the core a no-query recall returns may be (about 1,500 tokens). */
export const CORE_CHARS = 6000
/** How long a no-query recall may be when the user chose to start every chat with everything. */
export const EVERYTHING_CHARS = 80000

export type Memory = { id: number; content: string; category: string; source: string; created_at: string; updated_at: string; pinned: boolean }
export type Scored = Memory & { similarity: number }
export type Task = {
  id: number; title: string; notes: string | null; due: string | null; priority: number; done: boolean
  done_at: string | null; source: string; created_at: string; updated_at: string
}
export type TaskPatch = { title?: string; notes?: string | null; due?: string | null; priority?: number; done?: boolean }
export type SaveResult = { saved: true; id: number } | { saved: false; dupe: { id: number; content: string } }

// Postgres's English stop words, so a keyword search for "the" doesn't match everything (as to_tsquery).
const STOP = new Set(('i me my myself we our ours ourselves you your yours yourself yourselves he him his himself she her hers ' +
  'herself it its itself they them their theirs themselves what which who whom this that these those am is are was were be ' +
  'been being have has had having do does did doing a an the and but if or because as until while of at by for with about ' +
  'against between into through during before after above below to from up down in out on off over under again further then ' +
  'once here there when where why how all any both each few more most other some such no nor not only own same so than too ' +
  'very s t can will just don should now').split(' '))

const SCHEMA = `
create table if not exists memories (
  id integer primary key autoincrement,
  content text not null check (length(content) between 1 and 2000),
  category text not null default 'general',
  source text not null default 'unknown',
  created_at text not null,
  updated_at text not null,
  embedding blob,
  pinned integer not null default 0
);
create index if not exists memories_updated_idx on memories (updated_at desc);
create virtual table if not exists memories_fts using fts5(body, tokenize = 'porter unicode61');
create table if not exists tasks (
  id integer primary key autoincrement,
  title text not null check (length(title) between 1 and 300),
  notes text check (notes is null or length(notes) <= 2000),
  due text,
  priority integer not null default 0 check (priority between 0 and 3),
  done integer not null default 0,
  done_at text,
  source text not null default 'unknown' check (length(source) <= 40),
  created_at text not null,
  updated_at text not null
);
create index if not exists tasks_open_idx on tasks (done, due, priority desc);
create table if not exists meta (k text primary key, v text not null);
`

const now = () => new Date().toISOString()
const toBlob = (v: Float32Array) => Buffer.from(v.buffer, v.byteOffset, v.byteLength)
const fromBlob = (b: Buffer | null): Float32Array | null =>
  b ? new Float32Array(b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength)) : null

export function dot(a: ArrayLike<number>, b: ArrayLike<number>): number {
  let s = 0
  for (let i = 0; i < a.length; i++) s += a[i] * b[i]
  return s
}

/** The topic names a query could mean: the whole query and each word, as typed, singular and plural. */
export function topicNames(q: string): Set<string> {
  const whole = q.trim().toLowerCase()
  const out = new Set<string>()
  for (const w of [whole, ...(whole.match(/[\p{L}\p{N}]+/gu) ?? [])]) {
    if (w.length < 3) continue
    out.add(w); out.add(w.replace(/s$/, '')); out.add(w + 's')
  }
  return out
}

/** The query's words, as Postgres would keep them for plainto_tsquery('english', …). */
function queryWords(q: string): string[] {
  return (q.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []).filter((w) => !STOP.has(w))
}

const COLS = 'id, content, category, source, created_at, updated_at, pinned'
type Raw = Omit<Memory, 'pinned'> & { pinned: number }
type Row = Raw & { embedding: Buffer | null }
const toMemory = (r: Raw): Memory => ({ id: r.id, content: r.content, category: r.category, source: r.source,
  created_at: r.created_at, updated_at: r.updated_at, pinned: !!r.pinned })

export class Brain {
  readonly db: Database.Database
  private readonly embedder: Embedder
  // The map is the costly answer (every pair of memories), so it's kept until a memory changes.
  private version = 0
  private mapCache: { version: number; value: Awaited<ReturnType<Brain['buildMap']>> } | null = null

  constructor(file: string, embedder: Embedder) {
    this.db = new Database(file)
    this.db.pragma('journal_mode = WAL')
    this.db.pragma('foreign_keys = ON')
    this.db.exec(SCHEMA)
    this.migrate()
    this.embedder = embedder
  }

  /** Brain files made before a column existed get it here (they live on the server; nothing is lost). */
  private migrate() {
    const cols = (this.db.prepare('pragma table_info(memories)').all() as { name: string }[]).map((c) => c.name)
    if (cols.includes('pinned')) return
    try {
      this.db.exec('alter table memories add column pinned integer not null default 0')
    } catch (e) {
      // Another process got there first.
      if (!/duplicate column/i.test(String(e))) throw e
    }
  }

  close() { this.db.close() }

  counts(): { memories: number; tasks: number } {
    const m = this.db.prepare('select count(*) as n from memories').get() as { n: number }
    const t = this.db.prepare('select count(*) as n from tasks').get() as { n: number }
    return { memories: m.n, tasks: t.n }
  }

  private setFts(id: number, content: string, category: string) {
    this.db.prepare('delete from memories_fts where rowid = ?').run(id)
    this.db.prepare('insert into memories_fts (rowid, body) values (?, ?)').run(id, `${content} ${category}`)
  }

  /** Give an embedding to any memory missing one. */
  async backfill() {
    const missing = this.db.prepare('select id, content from memories where embedding is null limit 25').all() as { id: number; content: string }[]
    for (const m of missing) {
      this.db.prepare('update memories set embedding = ? where id = ?').run(toBlob(await this.embedder(m.content)), m.id)
    }
  }

  private memory(id: number): Memory | undefined {
    const r = this.db.prepare(`select ${COLS} from memories where id = ?`).get(id) as Raw | undefined
    return r && toMemory(r)
  }

  // ------------------------------------------------------------------------------------------
  // Memories

  /**
   * Memories close by meaning, holding every query word (stemmed, stop words aside) or holding the
   * whole query, best first. Empty when the query has no words or nothing matches: no near misses.
   */
  async search(query: string, limit: number): Promise<Scored[]> {
    const q = query.trim()
    if ((q.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? []).length === 0) return []
    await this.backfill()
    const vec = await this.embedder(q)
    const rows = this.db.prepare(`select ${COLS}, embedding from memories`).all() as Row[]
    // Keyword matches (FTS5 with the porter stemmer stands in for Postgres's English full-text search).
    const words = queryWords(q)
    const rank = new Map<number, number>()
    if (words.length) {
      // Every word must be there (as plainto_tsquery ANDs them): one shared word isn't a match.
      const match = words.map((w) => `"${w.replace(/"/g, '""')}"`).join(' AND ')
      const hits = this.db.prepare('select rowid as id, bm25(memories_fts) as r from memories_fts where memories_fts match ?').all(match) as { id: number; r: number }[]
      // bm25 is negative (better is lower); squeeze it into 0..0.1, about where ts_rank sits.
      const best = Math.min(...hits.map((h) => h.r), -1e-9)
      for (const h of hits) rank.set(h.id, 0.1 * (h.r / best))
    }
    const needle = q.toLowerCase()
    // A topic named in the query finds its topic ("cars", "car" or "what car do I drive" finds category
    // cars; "what school do I go to" finds school).
    const topics = topicNames(q)
    const scored = rows.map((r) => {
      const v = fromBlob(r.embedding)
      return { r, sim: v ? dot(v, vec) : 0 }
    })
    const top = Math.max(...scored.map((s) => s.sim), 0)
    const floor = Math.max(MATCH_THRESHOLD, top - MATCH_SPREAD)
    return scored
      .filter(({ r, sim }) => sim >= floor || rank.has(r.id) || r.content.toLowerCase().includes(needle) || topics.has(r.category))
      .sort((a, b) => (b.sim + (rank.get(b.r.id) ?? 0)) - (a.sim + (rank.get(a.r.id) ?? 0)))
      .slice(0, limit)
      .map(({ r, sim }) => ({ ...toMemory(r), similarity: sim }))
  }

  async save(content: string, category: string | undefined, source: string | undefined): Promise<SaveResult> {
    const fact = content.trim()
    const vec = await this.embedder(fact)
    let dupe: { id: number; content: string; s: number } | null = null
    for (const r of this.db.prepare('select id, content, embedding from memories where embedding is not null').iterate() as Iterable<{ id: number; content: string; embedding: Buffer }>) {
      const s = dot(fromBlob(r.embedding)!, vec)
      if (s >= DUPLICATE_THRESHOLD && (!dupe || s > dupe.s)) dupe = { id: r.id, content: r.content, s }
    }
    if (dupe) return { saved: false, dupe: { id: dupe.id, content: dupe.content } }
    this.changed()
    const t = now()
    const cat = (category ?? 'general').toLowerCase()
    const info = this.db.prepare('insert into memories (content, category, source, created_at, updated_at, embedding) values (?, ?, ?, ?, ?, ?)')
      .run(fact, cat, (source ?? 'unknown').toLowerCase(), t, t, toBlob(vec))
    const id = Number(info.lastInsertRowid)
    this.setFts(id, fact, cat)
    return { saved: true, id }
  }

  /**
   * Changes a memory's text (and re-embeds it), its category and/or whether it's pinned. False if
   * there is no such memory. Pinning alone leaves updated_at as it was: the fact didn't change.
   */
  async update(id: number, content: string | undefined, category: string | undefined, pinned?: boolean): Promise<boolean> {
    const m = this.memory(id)
    if (!m) return false
    this.changed()
    const fact = content?.trim()
    const cat = category?.toLowerCase() ?? m.category
    // coalesce keeps whatever pin is there at write time: an AI's edit mid-way through the user's
    // pinning (the embedder can take a moment) must not put the old value back.
    const pin = pinned === undefined ? null : (pinned ? 1 : 0)
    if (fact) {
      const vec = await this.embedder(fact)
      this.db.prepare('update memories set content = ?, embedding = ?, category = ?, pinned = coalesce(?, pinned), updated_at = ? where id = ?').run(fact, toBlob(vec), cat, pin, now(), id)
    } else if (category !== undefined) {
      this.db.prepare('update memories set category = ?, pinned = coalesce(?, pinned), updated_at = ? where id = ?').run(cat, pin, now(), id)
    } else {
      this.db.prepare('update memories set pinned = coalesce(?, pinned) where id = ?').run(pin, id)
      return true
    }
    this.setFts(id, fact || m.content, cat)
    return true
  }

  forget(id: number): boolean {
    const ok = this.db.prepare('delete from memories where id = ?').run(id).changes > 0
    if (ok) { this.db.prepare('delete from memories_fts where rowid = ?').run(id); this.changed() }
    return ok
  }

  /** Recall with no query: the memories the user pinned (never insights), oldest first. */
  pinnedCore(): Memory[] {
    return (this.db.prepare(`select ${COLS} from memories where pinned and category <> 'insight'
      order by created_at, id`).all() as Raw[]).map(toMemory)
  }

  /** Until anything is pinned: who the user is, then how they want the AI to respond. */
  profileCore(): Memory[] {
    return (this.db.prepare(`select ${COLS} from memories where category in ('identity', 'preference')
      order by case category when 'identity' then 0 else 1 end, created_at, id`).all() as Raw[]).map(toMemory)
  }

  /** Every memory, in the order a "start with everything" recall lists them. */
  everything(): Memory[] {
    return (this.db.prepare(`select ${COLS} from memories
      order by case when pinned then 0 when category = 'identity' then 1 when category = 'preference' then 2 else 3 end,
        case when pinned or category in ('identity', 'preference') then created_at end, created_at desc, id`).all() as Raw[]).map(toMemory)
  }

  /** What a no-query recall starts every chat with: the user's core, or everything they've saved. */
  start(): 'core' | 'everything' {
    const row = this.db.prepare("select v from meta where k = 'start'").get() as { v: string } | undefined
    return row?.v === 'everything' ? 'everything' : 'core'
  }

  setStart(v: 'core' | 'everything') {
    this.db.prepare("insert into meta (k, v) values ('start', ?) on conflict (k) do update set v = excluded.v").run(v)
  }

  /** Each category and how many memories it holds, biggest first. */
  topics(): { category: string; n: number }[] {
    return this.db.prepare('select category, count(*) as n from memories group by category order by n desc, category').all() as { category: string; n: number }[]
  }

  /** The dashboard's map: each memory's place (its meaning squeezed onto a flat map) and the close pairs. */
  async map() {
    await this.backfill()
    if (this.mapCache?.version !== this.version) this.mapCache = { version: this.version, value: this.buildMap() }
    return this.mapCache.value
  }

  private buildMap(): { memories: (Memory & { x: number; y: number })[]; links: [number, number, number][] } {
    const rows = this.db.prepare(`select ${COLS}, embedding from memories order by updated_at desc`).all() as Row[]
    const withVec = rows.filter((r) => r.embedding !== null)
    const flat = withVec.map((r) => fromBlob(r.embedding)!)
    const vecs = flat.map((v) => Array.from(v))
    const pos = new Map<number, [number, number]>()
    layout(vecs).forEach((p, i) => pos.set(withVec[i].id, p))
    // Every pair once (the score is the same both ways), on packed float arrays.
    const n = flat.length
    const d = n ? flat[0].length : 0
    const M = new Float32Array(n * d)
    flat.forEach((v, i) => M.set(v, i * d))
    const near: [number, number][][] = Array.from({ length: n }, () => [])
    for (let i = 0; i < n; i++) {
      const oi = i * d
      for (let j = i + 1; j < n; j++) {
        const oj = j * d
        let s = 0
        for (let k = 0; k < d; k++) s += M[oi + k] * M[oj + k]
        if (s >= LINK_THRESHOLD) { near[i].push([j, s]); near[j].push([i, s]) }
      }
    }
    const seen = new Set<string>()
    const links: [number, number, number][] = []
    for (let i = 0; i < n; i++) {
      near[i].sort((a, b) => b[1] - a[1])
      for (const [j, s] of near[i].slice(0, LINKS_PER_MEMORY)) {
        const a = withVec[i].id, b = withVec[j].id
        const key = a < b ? `${a}-${b}` : `${b}-${a}`
        if (seen.has(key)) continue
        seen.add(key)
        links.push([a, b, Math.round(s * 1000) / 1000])
      }
    }
    return {
      memories: rows.map((r) => {
        const [x, y] = pos.get(r.id) ?? [0, 0]
        return { ...toMemory(r), x: Math.round(x * 10000) / 10000, y: Math.round(y * 10000) / 10000 }
      }),
      links,
    }
  }

  // ------------------------------------------------------------------------------------------
  // To-do list

  private task(row: Record<string, unknown> | undefined): Task | null {
    if (!row) return null
    return { ...(row as unknown as Task), done: !!row.done }
  }

  listTasks(which: 'open' | 'done' | 'all', limit = 200): Task[] {
    const sql = which === 'open'
      ? 'select * from tasks where not done order by due is null, due asc, priority desc, id asc limit ?'
      : which === 'done'
        ? 'select * from tasks where done order by done_at is null, done_at desc limit ?'
        : 'select * from tasks order by done asc, due is null, due asc, priority desc, id asc limit ?'
    return (this.db.prepare(sql).all(limit) as Record<string, unknown>[]).map((r) => this.task(r)!)
  }

  addTask(t: { title: string; notes?: string | null; due?: string | null; priority?: number; source?: string }): Task {
    this.changed()
    const ts = now()
    const info = this.db.prepare('insert into tasks (title, notes, due, priority, source, created_at, updated_at) values (?, ?, ?, ?, ?, ?, ?)')
      .run(t.title.trim(), t.notes?.trim() || null, t.due ?? null, t.priority ?? 0, (t.source ?? 'unknown').toLowerCase().slice(0, 40), ts, ts)
    return this.task(this.db.prepare('select * from tasks where id = ?').get(info.lastInsertRowid) as Record<string, unknown>)!
  }

  patchTask(id: number, b: TaskPatch): Task | null {
    const cur = this.task(this.db.prepare('select * from tasks where id = ?').get(id) as Record<string, unknown> | undefined)
    if (!cur) return null
    this.changed()
    const done = b.done ?? cur.done
    const doneAt = b.done === true ? (cur.done_at ?? now()) : b.done === false ? null : cur.done_at
    this.db.prepare('update tasks set title = ?, notes = ?, due = ?, priority = ?, done = ?, done_at = ?, updated_at = ? where id = ?').run(
      b.title?.trim() ?? cur.title,
      b.notes !== undefined ? (b.notes?.trim() || null) : cur.notes,
      b.due !== undefined ? (b.due ?? null) : cur.due,
      b.priority ?? cur.priority,
      done ? 1 : 0, doneAt, now(), id)
    return this.task(this.db.prepare('select * from tasks where id = ?').get(id) as Record<string, unknown>)
  }

  deleteTask(id: number): boolean {
    const ok = this.db.prepare('delete from tasks where id = ?').run(id).changes > 0
    if (ok) this.changed()
    return ok
  }

  // ------------------------------------------------------------------------------------------
  // Moving in from another Brain (Supabase): only into an empty Brain, keeping every id, so the
  // apps' saved state (Mirror, Questions, Tidy undo) still points at the right notes.

  importOpen(): boolean {
    const row = this.db.prepare("select v from meta where k = 'import'").get() as { v: string } | undefined
    if (row) return row.v === 'open'
    const c = this.counts()
    return c.memories === 0 && c.tasks === 0
  }

  /** The move is done: nothing more can be imported. */
  finishImport() { this.closeImport() }

  /** Any change made the normal way ends the chance to import, and the map is redrawn. */
  private changed() {
    this.version++
    this.closeImport()
  }

  private closeImport() {
    this.db.prepare("insert into meta (k, v) values ('import', 'closed') on conflict (k) do update set v = 'closed'").run()
  }

  /** Null if the Brain changed while the notes were being embedded (then nothing is written). */
  async import(memories: (Omit<Memory, 'pinned'> & { pinned?: boolean })[], tasks: Task[]): Promise<{ memories: number; tasks: number } | null> {
    // Embed first (slow), then write everything in one transaction.
    const vecs: Float32Array[] = []
    for (const m of memories) vecs.push(await this.embedder(m.content))
    const insertM = this.db.prepare('insert into memories (id, content, category, source, created_at, updated_at, embedding, pinned) values (?, ?, ?, ?, ?, ?, ?, ?)')
    const insertT = this.db.prepare('insert into tasks (id, title, notes, due, priority, done, done_at, source, created_at, updated_at) values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)')
    const ok = this.db.transaction(() => {
      // Checked again here, after the slow embedding, with nothing able to run in between.
      if (!this.importOpen() || memories.some((m) => this.hasMemoryId(m.id)) || tasks.some((t) => this.hasTaskId(t.id))) return false
      this.db.prepare("insert into meta (k, v) values ('import', 'open') on conflict (k) do nothing").run()
      memories.forEach((m, i) => {
        insertM.run(m.id, m.content, m.category, m.source, m.created_at, m.updated_at, toBlob(vecs[i]), m.pinned ? 1 : 0)
        this.setFts(m.id, m.content, m.category)
      })
      for (const t of tasks) {
        insertT.run(t.id, t.title, t.notes, t.due, t.priority, t.done ? 1 : 0, t.done_at, t.source, t.created_at, t.updated_at)
      }
      return true
    })()
    if (!ok) return null
    this.version++
    return this.counts()
  }

  hasMemoryId(id: number): boolean { return !!this.db.prepare('select 1 from memories where id = ?').get(id) }
  hasTaskId(id: number): boolean { return !!this.db.prepare('select 1 from tasks where id = ?').get(id) }
}

/** The two main directions the memories vary along (PCA by power iteration), as x/y in -1..1. */
export function layout(vecs: number[][]): [number, number][] {
  const n = vecs.length
  if (n === 0) return []
  if (n === 1) return [[0, 0]]
  const d = vecs[0].length
  const mean = new Float64Array(d)
  for (const v of vecs) for (let i = 0; i < d; i++) mean[i] += v[i] / n
  const X = vecs.map((v) => Float64Array.from(v, (x, i) => x - mean[i]))
  const comps: Float64Array[] = []
  for (let k = 0; k < 2; k++) {
    // A fixed starting direction keeps the map in the same place between loads.
    let w = Float64Array.from({ length: d }, (_, i) => Math.sin((i + 1) * (k + 1.7)))
    for (let iter = 0; iter < 80; iter++) {
      const next = new Float64Array(d)
      for (const x of X) {
        const p = dot(x, w)
        for (let i = 0; i < d; i++) next[i] += p * x[i]
      }
      for (const c of comps) {
        const p = dot(next, c)
        for (let i = 0; i < d; i++) next[i] -= p * c[i]
      }
      const norm = Math.sqrt(dot(next, next)) || 1
      w = next.map((x) => x / norm)
    }
    comps.push(w)
  }
  const pts = X.map((x) => [dot(x, comps[0]), dot(x, comps[1])] as [number, number])
  const mx = Math.max(...pts.map((p) => Math.abs(p[0]))) || 1
  const my = Math.max(...pts.map((p) => Math.abs(p[1]))) || 1
  return pts.map(([x, y]) => [x / mx, y / my])
}
