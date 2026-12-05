// Brain dashboard. Talks only to /api on the local dashboard server (serve.py), which adds the
// Brain's key. Every memory is untrusted text: it is only ever put on the page with textContent.

import { createMap } from './map.js'
import { createSound } from './sound.js'

// '/api', or '/demo/api' when the page is served under a path (the public demo).
const API_ROOT = new URL('api', new URL('.', location.href)).pathname

const $ = (id) => document.getElementById(id)
const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)').matches
const REFRESH_MS = 45_000

// Topic colours. Unknown topics get a steady colour from their name.
// Fluorescent-protein hues (as in "Brainbow" microscopy), so the neurons look really lit.
const PALETTE = {
  person: '#ff5fa8', project: '#5b8cff', cars: '#ff9a3c', preference: '#a77bff', tennis: '#b6ff3c',
  sport: '#4dff8f', tech: '#2ff0d8', identity: '#ffd84a', school: '#3fd6ff', music: '#ff4f6d',
  health: '#6bff6b', family: '#f39bff', work: '#8fb8ff', money: '#ffe94a', goal: '#ff8a7a',
  career: '#9da8ff', test: '#94a3b8', general: '#cfd8e6', hobby: '#ffb25c',
}
function colorOf(cat) {
  if (PALETTE[cat]) return PALETTE[cat]
  let h = 0
  for (const ch of cat) h = (h * 31 + ch.codePointAt(0)) % 360
  return hslToHex(h, 85, 70)
}

const state = {
  memories: [],
  byId: new Map(),
  links: [],
  topic: null,
  core: false,        // the Core filter: what every AI loads first
  query: '',
  results: null,      // Map id -> score while a search is showing
  sort: 'recent',
  selected: null,
  editing: null,
  loaded: false,
  busy: false,
}

// ---------------------------------------------------------------------------------------------
// API

async function api(path, { method = 'GET', body } = {}) {
  const headers = { 'X-Brain-Dashboard': '1', Accept: 'application/json' }
  if (body !== undefined) headers['Content-Type'] = 'application/json'
  const res = await fetch(API_ROOT + path, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
    cache: 'no-store',
    credentials: 'same-origin',
  })
  let data = null
  if (res.status !== 204) {
    try { data = await res.json() } catch { data = null }
  }
  if (res.status === 401 && data?.error === 'signed_out' && !path.startsWith('/log')) showGate()
  return { ok: res.ok, status: res.status, data }
}

function isMemory(m) {
  return m && Number.isInteger(m.id) && typeof m.content === 'string' && typeof m.category === 'string' &&
    typeof m.source === 'string' && Number.isFinite(m.x) && Number.isFinite(m.y)
}

// ---------------------------------------------------------------------------------------------
// Core: the memories the user pins, which every AI loads at the start of a chat. Older connectors
// don't send `pinned`, so the pin controls only show when the memories carry it.

const CORE_CHARS = 6000
const pinsOn = () => state.memories.some((m) => typeof m.pinned === 'boolean')
const isPinned = (m) => m?.pinned === true
/** Pinned memories in the order AIs load them (oldest first). Insights never load first. */
function coreList() {
  return state.memories.filter((m) => isPinned(m) && m.category !== 'insight')
    .sort((a, b) => String(a.created_at).localeCompare(String(b.created_at)) || a.id - b.id)
}
/** How the core adds up: characters, and how many pins fit under the cap (AIs stop at the first that won't). */
function coreSize() {
  const list = coreList()
  let chars = 0, fit = 0, full = false
  for (const m of list) {
    chars += m.content.length
    if (!full && chars <= CORE_CHARS) fit++
    else full = true
  }
  return { count: list.length, chars, fit }
}

// Start every chat with: 'core' or 'everything', from GET /api/settings. null until it's known, and
// for an older connector that answers 404: then the setting stays hidden.
let startWith = null

// ---------------------------------------------------------------------------------------------
// Map

const tip = $('tip')
const sound = createSound()
// ?embed: the Mac app shows only the map and draws its own lists, search and panels around it.
const EMBED = new URLSearchParams(location.search).has('embed')
document.documentElement.classList.toggle('embed', EMBED)
const toApp = (msg) => { try { window.webkit?.messageHandlers?.brain?.postMessage(msg) } catch { /* not in the app */ } }
let embedInsets = { left: 0, right: 0, top: 0, bottom: 0 }   // set by the Mac app's panels
const mapOpts = {
  reducedMotion,
  // The part of the window the glass panels leave open (the 3D network centres itself in it).
  insets() {
    if (EMBED) return embedInsets
    if (matchMedia('(max-width: 860px)').matches) return { left: 0, right: 0, top: 0, bottom: 56 }
    const r = document.querySelector('.rail').getBoundingClientRect()
    const p = document.querySelector('.panel').getBoundingClientRect()
    return { left: r.right, right: innerWidth - p.left, top: 84, bottom: 84 }
  },
  onEvent: (type, info) => sound.play(type, info),
  onHover(h) {
    if (!h) { tip.hidden = true; return }
    const m = state.byId.get(h.id)
    if (!m) return
    $('tip-cat').textContent = m.category
    $('tip-text').textContent = m.content
    tip.style.setProperty('--c', colorOf(m.category))
    tip.hidden = false
    const box = tip.parentElement.getBoundingClientRect()
    const tw = tip.offsetWidth, th = tip.offsetHeight
    let x = h.x + 16, y = h.y + 16
    if (x + tw > box.width - 12) x = h.x - tw - 16
    if (y + th > box.height - 12) y = h.y - th - 16
    tip.style.setProperty('--tx', `${Math.max(8, x)}px`)
    tip.style.setProperty('--ty', `${Math.max(8, y)}px`)
    tip.style.transform = `translate(${Math.max(8, x)}px, ${Math.max(8, y)}px)`
  },
  onSelect(id) {
    if (EMBED) toApp({ type: 'select', id })
    if (id === null) return select(null)
    revealInList(id)
    select(id, { scroll: true })
  },
}
// The 3D neural network when the browser can draw it (and ?flat isn't asked for); the flat
// canvas map otherwise. Both answer the same calls.
const neural = new URLSearchParams(location.search).has('flat') ? null : await import('./neural.js').catch((e) => { console.warn('3D map unavailable, using the flat map:', e); return null })
const in3d = !!neural?.webglOk()
const map = in3d ? neural.createNeural($('map'), mapOpts) : createMap($('map'), mapOpts)
document.documentElement.classList.toggle('is-3d', in3d)
$('zoom-in').addEventListener('click', () => map.zoomBy(1.4))
$('zoom-out').addEventListener('click', () => map.zoomBy(1 / 1.4))
$('zoom-reset').addEventListener('click', () => map.resetView())

// The Mac app steers the map through these (it sends ids, topics and search text, never markup).
if (EMBED) {
  window.brainEmbed = {
    select(id) { select(Number.isInteger(id) && state.byId.has(id) ? id : null) },
    topic(cat) { setTopic(typeof cat === 'string' && cat ? cat : null) },
    search(q) { typeof q === 'string' && q.trim() ? runSearch(q) : clearSearch() },
    reload() { return load({ quiet: true }) },
    zoom(f) { if (Number.isFinite(f) && f > 0) map.zoomBy(f) },
    reset() { map.resetView() },
    depth() { $('galaxy-btn').click() },
    // Where the Mac app's glass panels cover the map, in CSS pixels, so the network centres between them.
    insets(o) {
      const n = (v) => (Number.isFinite(v) ? Math.max(0, Math.min(v, 4000)) : 0)
      embedInsets = { left: n(o?.left), right: n(o?.right), top: n(o?.top), bottom: n(o?.bottom) }
      map.relayout?.()
    },
  }
}

// ---------------------------------------------------------------------------------------------
// Loading

let loadSeq = 0

async function load({ bornIds = [], flashId = null, quiet = false, bornDelay = 0 } = {}) {
  const seq = ++loadSeq
  let r
  try {
    r = await api('/memories')
  } catch {
    if (!quiet) showBanner("Can't reach the Brain dashboard. Check your connection, then retry.")
    return false
  }
  if (seq !== loadSeq) return false
  if (!r.ok || !Array.isArray(r.data?.memories)) {
    if (quiet) return false
    if (r.status === 502) showBanner("Can't reach your Brain. Check your internet connection, then retry.")
    else if (r.status === 404) showBanner("Your Brain doesn't have the dashboard routes yet. Deploy the updated function, then retry.")
    else showBanner('Your Brain sent back something unexpected. Retry in a moment.')
    return false
  }
  hideBanner()

  const before = new Set(state.byId.keys())
  state.memories = r.data.memories.filter(isMemory)
  state.byId = new Map(state.memories.map((m) => [m.id, m]))
  state.links = (Array.isArray(r.data.links) ? r.data.links : []).filter(
    (l) => Array.isArray(l) && state.byId.has(l[0]) && state.byId.has(l[1]) && Number.isFinite(l[2]),
  )
  $('demo-badge').hidden = !r.data.demo
  if (state.selected !== null && !state.byId.has(state.selected)) state.selected = null
  if (state.topic !== null && !state.memories.some((m) => m.category === state.topic)) setTopic(null, { render: false })
  if (state.core && !pinsOn()) state.core = false

  // Memories saved elsewhere (Claude, ChatGPT) since the last look get a birth on the map.
  const arrived = state.loaded ? state.memories.filter((m) => !before.has(m.id)).map((m) => m.id) : []
  const born = [...new Set([...bornIds, ...arrived])]
  map.setData(state.memories, state.links, colorOf, { bornId: born[0] ?? null, bornDelay: bornIds.length ? bornDelay : 0 })
  for (const id of born.slice(1)) map.burst(id)
  map.setSelected(state.selected)

  const first = !state.loaded
  state.loaded = true
  if (EMBED) toApp({ type: 'loaded', count: state.memories.length })
  renderStats(first)
  renderChips()
  if (state.editing === null) renderList({ enter: first })
  if (flashId !== null) flash(flashId)
  if (tab === 'mirror') { renderYou(); maybePortrait() }
  if (quiet && arrived.length && !bornIds.length) {
    const m = state.byId.get(arrived[0])
    toast(arrived.length === 1 ? `New memory from ${m.source}` : `${arrived.length} new memories`, {
      action: 'Show',
      onAction: () => { revealInList(m.id); select(m.id, { scroll: true }) },
    })
  }
  return true
}

// ---------------------------------------------------------------------------------------------
// Header stats

function renderStats(animate) {
  const topics = new Set(state.memories.map((m) => m.category)).size
  countTo($('stat-count'), state.memories.length, animate)
  countTo($('stat-topics'), topics, animate)
  countTo($('stat-links'), state.links.length, animate)
}

function countTo(el, value, animate) {
  const from = Number(el.textContent) || 0
  if (!animate || reducedMotion || from === value) { el.textContent = String(value); return }
  const t0 = performance.now()
  const step = (t) => {
    const k = Math.min(1, (t - t0) / 900)
    el.textContent = String(Math.round(from + (value - from) * (1 - Math.pow(1 - k, 3))))
    if (k < 1) requestAnimationFrame(step)
  }
  requestAnimationFrame(step)
}

// ---------------------------------------------------------------------------------------------
// Topic chips

function topicCounts() {
  const counts = new Map()
  for (const m of state.memories) counts.set(m.category, (counts.get(m.category) ?? 0) + 1)
  return [...counts].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
}

function renderChips() {
  const box = $('chips')
  box.replaceChildren(
    chip('All', state.memories.length, null, state.topic === null && !state.core),
    ...(pinsOn() ? [coreChip()] : []),
    ...topicCounts().map(([cat, n]) => chip(cat, n, cat, state.topic === cat)),
  )
}

/** The Core filter, beside All: the pinned memories every AI loads first. */
function coreChip() {
  const b = document.createElement('button')
  b.type = 'button'
  b.className = 'chip chip--core'
  b.setAttribute('aria-pressed', String(state.core))
  const count = document.createElement('span')
  count.className = 'chip__n'
  count.textContent = String(state.memories.filter(isPinned).length)
  b.append(pinIcon('chip__pin'), span('', 'Core'), count)
  b.addEventListener('click', () => setCore(!state.core))
  return b
}

function setCore(on) {
  state.core = on
  if (on && state.topic !== null) { state.topic = null; map.setTopic(null) }
  renderChips()
  renderList({ enter: true })
}

/** A small pin, drawn (never markup from the Brain). */
function pinIcon(cls) {
  const NS = 'http://www.w3.org/2000/svg'
  const svg = document.createElementNS(NS, 'svg')
  svg.setAttribute('viewBox', '0 0 24 24')
  svg.setAttribute('aria-hidden', 'true')
  svg.setAttribute('class', cls)
  const path = document.createElementNS(NS, 'path')
  path.setAttribute('d', 'M9 3h6l-1 6 4 4H6l4-4zM12 13v8')
  svg.append(path)
  return svg
}

function chip(label, n, cat, pressed) {
  const b = document.createElement('button')
  b.type = 'button'
  b.className = 'chip'
  b.setAttribute('aria-pressed', String(pressed))
  if (cat !== null) {
    b.style.setProperty('--c', colorOf(cat))
    const dot = document.createElement('span')
    dot.className = 'chip__dot'
    b.append(dot)
  }
  const name = document.createElement('span')
  name.textContent = label
  const count = document.createElement('span')
  count.className = 'chip__n'
  count.textContent = String(n)
  b.append(name, count)
  b.addEventListener('click', () => setTopic(state.topic === cat && !state.core ? null : cat))
  return b
}

function setTopic(cat, { render = true } = {}) {
  state.core = false
  state.topic = cat
  map.setTopic(cat)
  if (render) { renderChips(); renderList({ enter: true }) }
}

// ---------------------------------------------------------------------------------------------
// List

const fmtDay = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric' })
const fmtYear = new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric', year: 'numeric' })
const rtf = new Intl.RelativeTimeFormat(undefined, { numeric: 'auto' })

function when(iso) {
  const d = new Date(iso)
  if (Number.isNaN(d.getTime())) return ''
  const mins = (Date.now() - d.getTime()) / 60000
  if (mins < 1) return 'just now'
  if (mins < 60) return rtf.format(-Math.round(mins), 'minute')
  if (mins < 60 * 24) return rtf.format(-Math.round(mins / 60), 'hour')
  if (mins < 60 * 24 * 7) return rtf.format(-Math.round(mins / 1440), 'day')
  return (d.getFullYear() === new Date().getFullYear() ? fmtDay : fmtYear).format(d)
}

function visibleMemories() {
  let items = state.memories
  if (state.results !== null) {
    items = items.filter((m) => state.results.has(m.id)).sort((a, b) => state.results.get(b.id) - state.results.get(a.id))
  } else if (state.sort === 'oldest') {
    items = [...items].sort((a, b) => a.created_at.localeCompare(b.created_at))
  } else if (state.sort === 'topic') {
    items = [...items].sort((a, b) => a.category.localeCompare(b.category) || b.updated_at.localeCompare(a.updated_at))
  }
  if (state.topic !== null) items = items.filter((m) => m.category === state.topic)
  if (state.core) {
    // The order AIs load them in (oldest first), unless a search is ranking them.
    items = items.filter(isPinned)
    if (state.results === null) items = [...items].sort((a, b) => String(a.created_at).localeCompare(String(b.created_at)) || a.id - b.id)
  }
  return items
}

/** The note above the Core list: what it is, and how big it is against the cap. */
function renderCore() {
  const box = $('core')
  box.hidden = !state.core
  document.querySelector('#tab-memories .panel__title').textContent = state.core ? 'Core' : 'Memories'
  if (!state.core) return
  const { count, chars, fit } = coreSize()
  const everything = startWith === 'everything'
  $('core-lead').textContent = everything
    ? 'You chose Everything in Settings, so AIs load every memory at the start of a chat, not just your Core. Pinned memories come first.'
    : 'Pinned memories are what every AI sees at the start of a chat. Keep it to what you\'d want any AI to know.'
  const meter = $('core-meter')
  if (everything) {
    // No 6,000-character cap applies, so no meter and no notes about it.
    $('core-size').textContent = count ? `${count.toLocaleString()} pinned ${count === 1 ? 'memory' : 'memories'}.` : 'Nothing pinned yet.'
    meter.hidden = true
    $('core-note').hidden = true
    return
  }
  const tokens = Math.round(Math.min(chars, CORE_CHARS) / 4)
  $('core-size').textContent = count
    ? `${chars.toLocaleString()} of ${CORE_CHARS.toLocaleString()} characters, about ${tokens.toLocaleString()} of 1,500 tokens.`
    : 'Nothing pinned yet.'
  meter.hidden = !count
  meter.querySelector('i').style.setProperty('--v', String(Math.min(1, chars / CORE_CHARS)))
  meter.classList.toggle('is-over', chars > CORE_CHARS)
  const insights = state.memories.filter((m) => isPinned(m) && m.category === 'insight').length
  const notes = []
  if (!count) notes.push('Until you pin something, every AI starts with your identity and preference memories. Select a memory and choose Pin to Core.')
  if (count > fit) notes.push(`That's over the limit, so AIs get the oldest ${fit} and leave out ${count - fit}. Unpin some to make room.`)
  if (insights) notes.push(`Insights never load first, so ${insights === 1 ? 'the pinned insight is' : `the ${insights} pinned insights are`} left out.`)
  $('core-note').textContent = notes.join(' ')
  $('core-note').hidden = !notes.length
}

function renderList({ enter = false } = {}) {
  const list = $('list')
  const items = visibleMemories()
  renderCore()
  list.classList.toggle('is-entering', enter && !reducedMotion)
  list.replaceChildren(...items.map((m, i) => card(m, i)))

  const empty = $('empty')
  empty.hidden = items.length > 0
  if (items.length === 0) {
    if (state.memories.length === 0) {
      $('empty-title').textContent = 'Your Brain is empty'
      $('empty-text').textContent = 'Press Remember to add the first fact, or tell Claude or ChatGPT something about you.'
    } else if (state.results !== null) {
      $('empty-title').textContent = 'Nothing matches'
      $('empty-text').textContent = 'Try other words, or clear the search.'
    } else if (state.core) {
      $('empty-title').textContent = 'Your Core is empty'
      $('empty-text').textContent = 'Pick All, select a memory you want every AI to know, and choose Pin to Core.'
    } else {
      $('empty-title').textContent = 'Nothing in this topic'
      $('empty-text').textContent = 'Pick All to see every memory.'
    }
  }

  const line = $('resultline')
  if (state.results !== null) {
    const n = items.length
    line.textContent = n === 0 ? `No memories match “${state.query}”.` : `${n} ${n === 1 ? 'memory matches' : 'memories match'} “${state.query}”, closest first.`
  } else {
    line.textContent = ''
  }
}

function card(m, i) {
  const li = document.createElement('li')
  li.className = 'card'
  li.dataset.id = String(m.id)
  li.style.setProperty('--c', colorOf(m.category))
  li.style.setProperty('--i', String(i))
  const isSelected = m.id === state.selected
  if (isSelected) li.classList.add('is-selected')

  const hit = document.createElement('button')
  hit.type = 'button'
  hit.className = 'card__select'
  hit.setAttribute('aria-expanded', String(m.id === state.selected))

  const top = span('card__top')
  const cat = span('card__cat', m.category)
  top.append(cat)
  if (isPinned(m)) {
    const pin = span('card__pin')
    pin.append(pinIcon(''), span('', 'Core'))
    pin.title = 'Pinned to Core'
    top.append(pin)
  }
  if (state.results?.has(m.id)) {
    const score = state.results.get(m.id)
    const pct = Math.round(Math.max(0, Math.min(1, (score - 0.75) / 0.25)) * 100)
    const s = span('card__score')
    const meter = span('meter')
    const fill = document.createElement('i')
    fill.style.setProperty('--v', String(pct / 100))
    meter.append(fill)
    s.append(meter, document.createTextNode(`${pct}%`))
    s.setAttribute('aria-label', `${pct} percent match`)
    top.append(s)
  }

  const text = span('card__text', m.content)
  const meta = span('card__meta')
  meta.append(span('', `#${m.id}`), span('', m.source), span('', when(m.updated_at)))
  hit.append(top, text, meta)
  hit.addEventListener('click', () => select(state.selected === m.id ? null : m.id))
  li.append(hit)

  const actions = document.createElement('div')
  actions.className = 'card__actions'
  const edit = button('Edit', 'btn btn--ghost btn--small', () => startEdit(m.id))
  const forget = button('Forget', 'btn btn--danger btn--small', () => armForget(forget, m.id))
  actions.append(edit)
  // Insights never load first, so they can't be pinned (one pinned elsewhere can still be unpinned).
  if (pinsOn() && (isPinned(m) || m.category !== 'insight')) {
    const pin = button(isPinned(m) ? 'Unpin' : 'Pin to Core', 'btn btn--ghost btn--small', () => setPinned(m.id, !isPinned(m), pin))
    pin.setAttribute('aria-pressed', String(isPinned(m)))
    actions.append(pin)
  }
  actions.append(forget)
  li.append(actions)
  if (isSelected) {
    const rel = related(m.id)
    if (rel) li.append(rel)
  }
  return li
}

function span(cls, text) {
  const s = document.createElement('span')
  if (cls) s.className = cls
  if (text !== undefined) s.textContent = text
  return s
}

function button(label, cls, onClick) {
  const b = document.createElement('button')
  b.type = 'button'
  b.className = cls
  b.textContent = label
  b.addEventListener('click', onClick)
  return b
}

function cardEl(id) {
  return $('list').querySelector(`.card[data-id="${CSS.escape(String(id))}"]`)
}

function select(id, { scroll = false } = {}) {
  if (state.editing !== null && state.editing !== id) cancelEdit()
  state.selected = id
  map.setSelected(id)
  if (id !== null) map.centerOn(id)
  for (const el of $('list').querySelectorAll('.card')) {
    const on = Number(el.dataset.id) === id
    el.classList.toggle('is-selected', on)
    el.querySelector('.card__select')?.setAttribute('aria-expanded', String(on))
    el.querySelector('.related')?.remove()
    if (on) {
      const rel = related(id)
      if (rel) el.append(rel)
    }
  }
  if (id !== null && scroll) {
    const el = cardEl(id)
    el?.scrollIntoView({ block: 'nearest', behavior: reducedMotion ? 'auto' : 'smooth' })
    el?.querySelector('.card__select')?.focus({ preventScroll: true })
  }
}

/** The memories closest in meaning to this one (the map's lines), as buttons that jump to them. */
function related(id) {
  const near = state.links
    .filter((l) => l[0] === id || l[1] === id)
    .map((l) => [l[0] === id ? l[1] : l[0], l[2]])
    .filter(([other]) => state.byId.has(other))
    .sort((a, b) => b[1] - a[1])
    .slice(0, 4)
  if (!near.length) return null
  const box = document.createElement('div')
  box.className = 'related'
  box.append(Object.assign(document.createElement('p'), { className: 'related__title', textContent: 'Connected memories' }))
  for (const [other, sim] of near) {
    const m = state.byId.get(other)
    const b = document.createElement('button')
    b.type = 'button'
    b.className = 'related__item'
    b.style.setProperty('--c', colorOf(m.category))
    b.append(span('related__dot'), span('related__text', m.content), span('related__sim', `${Math.round(sim * 100)}%`))
    b.setAttribute('aria-label', `${m.content} (${m.category})`)
    b.addEventListener('click', (e) => {
      e.stopPropagation()
      revealInList(other)
      select(other, { scroll: true })
      map.burst(other)
    })
    box.append(b)
  }
  return box
}

/** Makes sure a memory's card is in the list (clears a filter or search that hides it). */
function revealInList(id) {
  if (cardEl(id)) return
  const m = state.byId.get(id)
  if (!m) return
  if (state.results !== null && !state.results.has(id)) clearSearch({ render: false })
  if (state.topic !== null && state.topic !== m.category) setTopic(null, { render: false })
  renderChips()
  renderList()
}

function flash(id) {
  const el = cardEl(id)
  if (!el) return
  el.classList.remove('is-flash')
  void el.offsetWidth
  el.classList.add('is-flash')
  el.scrollIntoView({ block: 'nearest', behavior: reducedMotion ? 'auto' : 'smooth' })
}

async function setPinned(id, on, btn) {
  if (btn) btn.disabled = true
  const r = await api(`/memories/${id}`, { method: 'PATCH', body: { pinned: on } }).catch(() => null)
  if (!r?.ok) {
    if (btn) btn.disabled = false
    toast(r?.status === 404 ? 'This memory was forgotten somewhere else.' : `Couldn't ${on ? 'pin' : 'unpin'} it. Check your connection and try again.`, { error: true })
    return false
  }
  await load({ quiet: true })
  if (state.byId.has(id) && cardEl(id)) {
    select(id)
    cardEl(id).querySelector('.card__actions [aria-pressed]')?.focus({ preventScroll: true })
  }
  const { chars } = coreSize()
  toast(on ? (chars > CORE_CHARS ? `Pinned #${id}. Your Core is over 6,000 characters, so AIs leave the newest pins out.` : `Pinned #${id} to Core`) : `Unpinned #${id}`)
  return true
}

// ---------------------------------------------------------------------------------------------
// Edit

function startEdit(id) {
  const m = state.byId.get(id)
  const el = cardEl(id)
  if (!m || !el) return
  state.editing = id
  const form = document.createElement('form')
  form.className = 'edit'
  const label = document.createElement('label')
  label.className = 'sr-only'
  label.textContent = 'Memory text'
  const area = document.createElement('textarea')
  area.rows = 3
  area.maxLength = 2000
  area.required = true
  area.value = m.content
  area.id = `edit-${id}`
  label.htmlFor = area.id
  const catLabel = document.createElement('label')
  catLabel.className = 'sr-only'
  catLabel.textContent = 'Topic'
  const cat = document.createElement('input')
  cat.className = 'input'
  cat.maxLength = 40
  cat.value = m.category
  cat.id = `edit-cat-${id}`
  cat.pattern = '[A-Za-z0-9 _\\-]+'
  cat.setAttribute('list', 'topic-list')
  catLabel.htmlFor = cat.id
  const err = document.createElement('p')
  err.className = 'sheet__error'
  err.setAttribute('role', 'alert')
  let pinBox = null
  const pinRow = document.createElement('label')
  if (pinsOn() && (isPinned(m) || m.category !== 'insight')) {
    pinRow.className = 'edit__pin'
    pinBox = document.createElement('input')
    pinBox.type = 'checkbox'
    pinBox.checked = isPinned(m)
    pinRow.append(pinBox, document.createTextNode('Pin to Core'))
  }
  const row = document.createElement('div')
  row.className = 'card__actions'
  row.style.display = 'flex'
  const cancel = button('Cancel', 'btn btn--ghost btn--small', cancelEdit)
  const save = document.createElement('button')
  save.type = 'submit'
  save.className = 'btn btn--primary btn--small'
  save.textContent = 'Save Changes'
  row.append(cancel, save)
  form.append(label, area, catLabel, cat, ...(pinBox ? [pinRow] : []), err, row)
  form.addEventListener('submit', async (e) => {
    e.preventDefault()
    const content = area.value.trim()
    const category = cat.value.trim().toLowerCase()
    if (!content) { err.textContent = 'Write something first.'; return }
    if (!/^[\p{L}\p{N} _-]{1,40}$/u.test(category)) { err.textContent = 'Use letters, numbers, spaces or dashes for the topic.'; return }
    const patch = {}
    if (content !== m.content) patch.content = content
    if (category !== m.category) patch.category = category
    if (pinBox && pinBox.checked !== isPinned(m)) patch.pinned = pinBox.checked
    if (!Object.keys(patch).length) { cancelEdit(); return }
    save.disabled = true
    save.textContent = 'Saving…'
    const r = await api(`/memories/${id}`, { method: 'PATCH', body: patch }).catch(() => null)
    if (!r?.ok) {
      save.disabled = false
      save.textContent = 'Save Changes'
      err.textContent = r?.status === 404 ? 'This memory was forgotten somewhere else.' : "Couldn't save. Check your connection and try again."
      return
    }
    state.editing = null
    toast(`Updated #${id}`)
    await load({ flashId: id })
    map.burst(id)
    select(id)
  })
  form.addEventListener('keydown', (e) => {
    if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) { e.preventDefault(); form.requestSubmit() }
    if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); cancelEdit() }
  })
  el.querySelector('.card__select').hidden = true
  el.querySelector('.card__actions').hidden = true
  el.append(form)
  area.focus()
  area.setSelectionRange(area.value.length, area.value.length)
}

function cancelEdit() {
  const id = state.editing
  state.editing = null
  renderList()
  if (id !== null) {
    select(id)
    cardEl(id)?.querySelector('.card__select')?.focus()
  }
}

// ---------------------------------------------------------------------------------------------
// Forget (two taps, then Undo)

function armForget(btn, id) {
  if (!btn.classList.contains('is-armed')) {
    btn.classList.add('is-armed')
    btn.textContent = 'Tap Again to Forget'
    clearTimeout(btn._t)
    btn._t = setTimeout(() => { btn.classList.remove('is-armed'); btn.textContent = 'Forget' }, 3000)
    return
  }
  clearTimeout(btn._t)
  forget(id)
}

async function forget(id) {
  const m = state.byId.get(id)
  if (!m) return
  const el = cardEl(id)
  el?.classList.add('is-leaving')
  map.vanish(id)
  const r = await api(`/memories/${id}`, { method: 'DELETE' }).catch(() => null)
  if (!r || (!r.ok && r.status !== 404)) {
    el?.classList.remove('is-leaving')
    toast("Couldn't forget it. Check your connection and try again.", { error: true })
    return
  }
  state.selected = null
  await load()
  toast(`Forgot #${id}`, {
    action: 'Undo',
    ms: 7000,
    onAction: async () => {
      const back = await api('/memories', { method: 'POST', body: { content: m.content, category: m.category } }).catch(() => null)
      if (back?.status === 201) {
        await load({ bornIds: [back.data.id], flashId: back.data.id })
        toast(`Brought it back as #${back.data.id}`)
      } else {
        toast("Couldn't bring it back. Add it again with Remember.", { error: true })
      }
    },
  })
}

// ---------------------------------------------------------------------------------------------
// Search

const searchForm = $('search-form')
const searchInput = $('search')
let searchTimer = 0
let searchSeq = 0

async function runSearch(q) {
  const seq = ++searchSeq
  state.query = q
  if (!q.trim()) { clearSearch(); return }
  searchForm.classList.add('is-busy')
  const r = await api(`/search?q=${encodeURIComponent(q)}`).catch(() => null)
  if (seq !== searchSeq) return
  searchForm.classList.remove('is-busy')
  if (!r?.ok || !Array.isArray(r.data?.results)) {
    toast("Search didn't work. Check your connection and try again.", { error: true })
    return
  }
  state.results = new Map(
    r.data.results.filter((x) => state.byId.has(x.id) && Number.isFinite(x.score)).map((x) => [x.id, x.score]),
  )
  map.setMatches(state.results)
  if (state.results.size) sound.play('sweep')
  renderList({ enter: true })
}

function clearSearch({ render = true } = {}) {
  searchSeq++
  searchForm.classList.remove('is-busy')
  state.query = ''
  state.results = null
  searchInput.value = ''
  map.setMatches(null)
  if (render) renderList({ enter: true })
}

searchInput.addEventListener('input', () => {
  clearTimeout(searchTimer)
  const q = searchInput.value
  if (!q.trim()) { clearSearch(); return }
  searchTimer = setTimeout(() => runSearch(q), 350)
})
searchForm.addEventListener('submit', (e) => {
  e.preventDefault()
  clearTimeout(searchTimer)
  runSearch(searchInput.value)
})
searchInput.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') { e.preventDefault(); clearSearch(); searchInput.blur() }
})

$('sort').addEventListener('change', (e) => {
  state.sort = e.target.value
  renderList({ enter: true })
})

// ---------------------------------------------------------------------------------------------
// Compose

const compose = $('compose')
const composeText = $('compose-text')
const composeCat = $('compose-cat')
const composeErr = $('compose-error')
const composeSave = $('compose-save')
let composeTopic = null

function openCompose() {
  composeText.value = ''
  composeCat.value = ''
  composeErr.replaceChildren()
  composeTopic = null
  $('compose-count').textContent = '0 / 2000'
  renderComposeTopics()
  compose.showModal()
  composeText.focus()
}

function renderComposeTopics() {
  const box = $('compose-cats')
  const tops = topicCounts().slice(0, 10).map(([c]) => c)
  for (const c of ['preference', 'identity', 'project', 'person', 'goal']) if (!tops.includes(c)) tops.push(c)
  box.replaceChildren(...tops.map((c) => {
    const b = document.createElement('button')
    b.type = 'button'
    b.className = 'chip'
    b.setAttribute('role', 'radio')
    b.setAttribute('aria-checked', String(composeTopic === c && !composeCat.value))
    b.style.setProperty('--c', colorOf(c))
    const dot = span('chip__dot')
    b.append(dot, span('', c))
    b.addEventListener('click', () => {
      composeTopic = composeTopic === c ? null : c
      composeCat.value = ''
      renderComposeTopics()
    })
    return b
  }))
}

composeText.addEventListener('input', () => {
  $('compose-count').textContent = `${composeText.value.length} / 2000`
})
composeCat.addEventListener('input', () => {
  if (composeCat.value) { composeTopic = null; renderComposeTopics() }
})
composeText.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) { e.preventDefault(); composeSave.click() }
})

$('compose-form').addEventListener('submit', async (e) => {
  if (e.submitter?.value !== 'save') return
  e.preventDefault()
  const content = composeText.value.trim()
  const category = (composeCat.value.trim() || composeTopic || 'general').toLowerCase()
  composeErr.replaceChildren()
  if (!content) { composeErr.textContent = 'Write the memory first.'; composeText.focus(); return }
  if (!/^[\p{L}\p{N} _-]{1,40}$/u.test(category)) {
    composeErr.textContent = 'Use letters, numbers, spaces or dashes for the topic.'
    composeCat.focus()
    return
  }
  composeSave.disabled = true
  composeSave.textContent = 'Saving…'
  const r = await api('/memories', { method: 'POST', body: { content, category } }).catch(() => null)
  composeSave.disabled = false
  composeSave.textContent = 'Save Memory'
  if (r?.status === 201 && Number.isInteger(r.data?.id)) {
    const from = composeSave.getBoundingClientRect()
    compose.close()
    const id = r.data.id
    if (state.results !== null) clearSearch({ render: false })
    if (state.topic !== null && state.topic !== category) setTopic(null, { render: false })
    await load({ bornIds: [id], flashId: id, bornDelay: COMET_MS })
    toast(`Remembered as #${id}`)
    // The new memory flies from the Save button to its place on the map, and lands there.
    map.centerOn(id)
    await comet(from, id, colorOf(category))
    if (state.byId.has(id)) select(id, { scroll: true })
    return
  }
  if (r?.status === 409 && Number.isInteger(r.data?.id)) {
    const dupeId = r.data.id
    composeErr.textContent = `Already remembered as #${dupeId}: “${String(r.data.content ?? '')}”. `
    const show = button('Show It', 'btn btn--ghost btn--small', () => {
      compose.close()
      revealInList(dupeId)
      select(dupeId, { scroll: true })
      map.burst(dupeId)
    })
    composeErr.append(show)
    return
  }
  composeErr.textContent = r?.status === 400
    ? String(r.data?.message ?? 'That memory isn’t valid.')
    : "Couldn't save. Check your connection and try again."
})

$('new-btn').addEventListener('click', openCompose)

const COMET_MS = 760

/** A glowing point that flies along a curve from a rectangle to a memory's place on the map. */
function comet(fromRect, id, color) {
  const p = map.homeOf(id)
  if (reducedMotion || !p || !fromRect.width) return Promise.resolve()
  const box = $('map').getBoundingClientRect()
  const x1 = box.left + p.x, y1 = box.top + p.y
  if (x1 < box.left || y1 < box.top || x1 > box.right || y1 > box.bottom || y1 < 0 || y1 > innerHeight) return Promise.resolve()
  const x0 = fromRect.left + fromRect.width / 2, y0 = fromRect.top + fromRect.height / 2
  const dx = x1 - x0, dy = y1 - y0
  const bend = dx < 0 ? -0.28 : 0.28
  const cx = (x0 + x1) / 2 - dy * bend, cy = (y0 + y1) / 2 + dx * bend
  const path = []
  for (let i = 0; i <= 24; i++) {
    const k = i / 24, u = 1 - k
    path.push({ k, x: u * u * x0 + 2 * u * k * cx + k * k * x1, y: u * u * y0 + 2 * u * k * cy + k * k * y1 })
  }
  const parts = [0, 1, 2, 3, 4].map((i) => {
    const el = document.createElement('div')
    el.className = i ? 'comet comet--trail' : 'comet'
    el.style.setProperty('--c', color)
    el.setAttribute('aria-hidden', 'true')
    document.body.append(el)
    const peak = i ? 0.6 - i * 0.11 : 1
    const frames = path.map(({ k, x, y }) => ({
      transform: `translate(${x}px, ${y}px) scale(${1.5 - k * 0.9})`,
      opacity: peak * Math.min(1, k / 0.08) * (i ? 1 - k * 0.4 : 1),
    }))
    const anim = el.animate(frames, { duration: COMET_MS, delay: i * 28, easing: 'cubic-bezier(0.45, 0, 0.2, 1)', fill: 'both' })
    return anim.finished.catch(() => {}).finally(() => el.remove())
  })
  return parts[0]
}

// Pointing at a card lights its memory on the map, and a soft light follows the pointer.
const listEl = $('list')
listEl.addEventListener('pointermove', (e) => {
  if (e.pointerType !== 'mouse') return
  const c = e.target instanceof Element ? e.target.closest('.card') : null
  if (c) {
    const r = c.getBoundingClientRect()
    c.style.setProperty('--mx', `${e.clientX - r.left}px`)
    c.style.setProperty('--my', `${e.clientY - r.top}px`)
  }
  map.peek(c ? Number(c.dataset.id) : null)
})
listEl.addEventListener('pointerleave', () => map.peek(null))

// ---------------------------------------------------------------------------------------------
// Banner, toasts, keys

function showBanner(text) {
  $('banner-text').textContent = text
  $('banner').hidden = false
  if (!state.loaded) {
    $('list').replaceChildren()
    $('empty').hidden = true
  }
}
function hideBanner() { $('banner').hidden = true }
$('banner-retry').addEventListener('click', () => load())

function toast(text, { action, onAction, error = false, ms = 3500 } = {}) {
  const box = $('toasts')
  const el = document.createElement('div')
  el.className = 'toast' + (error ? ' toast--error' : '')
  el.append(span('toast__dot'), span('', text))
  let done = false
  const close = () => {
    if (done) return
    done = true
    el.classList.add('is-out')
    setTimeout(() => el.remove(), reducedMotion ? 0 : 260)
  }
  if (action) {
    el.append(button(action, 'btn btn--ghost btn--small', () => { close(); onAction() }))
  }
  box.append(el)
  while (box.children.length > 3) box.firstElementChild.remove()
  setTimeout(close, ms)
}

document.addEventListener('keydown', (e) => {
  const typing = e.target instanceof HTMLElement && e.target.closest('input, textarea, select, [contenteditable="true"]')
  if (compose.open || settings.open || !gate.hidden || e.metaKey || e.ctrlKey || e.altKey) return
  if (e.key === '/' && !typing) { e.preventDefault(); searchInput.focus() }
  else if (e.key.toLowerCase() === 'n' && !typing) { e.preventDefault(); openCompose() }
  else if (e.key === 'Escape' && !typing) {
    if (state.selected !== null) select(null)
    else if (state.results !== null) clearSearch()
    else if (state.topic !== null) setTopic(null)
  }
})

// A topic list for the edit field's suggestions.
const datalist = document.createElement('datalist')
datalist.id = 'topic-list'
document.body.append(datalist)
const fillTopics = () => datalist.replaceChildren(...topicCounts().map(([c]) => Object.assign(document.createElement('option'), { value: c })))

// ---------------------------------------------------------------------------------------------
// Start

// ---------------------------------------------------------------------------------------------
// Sign-in gate (only when the server asks for a password)

const gate = $('gate')
const gateForm = $('gate-form')
const gatePass = $('gate-password')
const gateErr = $('gate-error')
const gateBtn = $('gate-btn')
let stopSky = null
let signedIn = false

function showGate() {
  if (!gate.hidden) return
  signedIn = false
  if (compose.open) compose.close()
  state.loaded = false
  state.memories = []
  state.byId = new Map()
  state.links = []
  state.selected = null
  state.editing = null
  map.clear()
  resetClaudeViews()
  $('list').replaceChildren()
  $('toasts').replaceChildren()
  hideBanner()
  gate.hidden = false
  gate.classList.remove('is-leaving', 'is-unlocking')
  document.querySelector('.top').inert = true
  document.querySelector('.layout').inert = true
  gateErr.textContent = ''
  gatePass.value = ''
  stopSky = sky($('gate-sky'))
  gatePass.focus()
}

function hideGate() {
  document.querySelector('.top').inert = false
  document.querySelector('.layout').inert = false
  const done = () => { gate.hidden = true; stopSky?.(); stopSky = null }
  if (reducedMotion) return done()
  gate.classList.add('is-unlocking', 'is-leaving')
  setTimeout(done, 520)
}

gateForm.addEventListener('submit', async (e) => {
  e.preventDefault()
  const password = gatePass.value
  if (!password) return
  gateBtn.disabled = true
  gateBtn.textContent = 'Checking…'
  gateErr.textContent = ''
  const r = await api('/login', { method: 'POST', body: { password } }).catch(() => null)
  gateBtn.disabled = false
  gateBtn.textContent = 'Unlock'
  if (r?.status === 204) {
    signedIn = true
    hideGate()
    start()
    return
  }
  const card = gateForm
  card.classList.remove('is-shake')
  void card.offsetWidth
  card.classList.add('is-shake')
  if (r?.status === 401) gateErr.textContent = 'That password isn’t right. Try again.'
  else if (r?.status === 429) {
    const mins = Math.ceil((Number(r.data?.retryAfter) || 900) / 60)
    gateErr.textContent = `Too many tries. Wait ${mins} minute${mins === 1 ? '' : 's'}, then try again.`
  } else gateErr.textContent = 'Couldn’t reach the Brain. Check your connection and try again.'
  gatePass.select()
})

$('signout-btn').addEventListener('click', async () => {
  await api('/logout', { method: 'POST' }).catch(() => null)
  showGate()
})

/** The sign-in backdrop: slow drifting points joined when near. Still under reduced motion. */
function sky(canvas) {
  const ctx = canvas.getContext('2d')
  const pts = Array.from({ length: 70 }, (_, i) => ({
    x: Math.random(), y: Math.random(), vx: (Math.random() - 0.5) * 0.00012, vy: (Math.random() - 0.5) * 0.00012,
    c: Object.values(PALETTE)[i % 8],
  }))
  let raf = 0, alive = true
  const draw = () => {
    const dpr = Math.min(devicePixelRatio || 1, 2)
    const w = canvas.clientWidth, h = canvas.clientHeight
    if (canvas.width !== Math.round(w * dpr)) { canvas.width = Math.round(w * dpr); canvas.height = Math.round(h * dpr) }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
    ctx.clearRect(0, 0, w, h)
    for (const p of pts) {
      if (!reducedMotion) { p.x = (p.x + p.vx + 1) % 1; p.y = (p.y + p.vy + 1) % 1 }
    }
    ctx.lineWidth = 1
    for (let i = 0; i < pts.length; i++) {
      for (let j = i + 1; j < pts.length; j++) {
        const dx = (pts[i].x - pts[j].x) * w, dy = (pts[i].y - pts[j].y) * h
        const d = Math.hypot(dx, dy)
        if (d < 130) {
          ctx.strokeStyle = `rgba(160, 150, 255, ${(1 - d / 130) * 0.16})`
          ctx.beginPath(); ctx.moveTo(pts[i].x * w, pts[i].y * h); ctx.lineTo(pts[j].x * w, pts[j].y * h); ctx.stroke()
        }
      }
    }
    for (const p of pts) {
      ctx.fillStyle = p.c
      ctx.globalAlpha = 0.7
      ctx.beginPath(); ctx.arc(p.x * w, p.y * h, 1.8, 0, Math.PI * 2); ctx.fill()
      ctx.globalAlpha = 1
    }
    if (alive && !reducedMotion) raf = requestAnimationFrame(draw)
  }
  draw()
  const onResize = () => { if (reducedMotion) draw() }
  addEventListener('resize', onResize)
  return () => { alive = false; cancelAnimationFrame(raf); removeEventListener('resize', onResize) }
}

// ---------------------------------------------------------------------------------------------
// Start

function start() {
  refreshClaude()
  $('list').replaceChildren(...Array.from({ length: 6 }, () => Object.assign(document.createElement('li'), { className: 'skeleton' })))
  refreshQuestions()
  refreshMirror()
  loadStart()
  load().then(fillTopics).then(() => loadAutoTidy()).then(() => { if (tab === 'tidy') showAutoLeft() })
}

;(async () => {
  let s = null
  try { s = await api('/session') } catch { s = null }
  $('signout-btn').hidden = !s?.data?.passwordRequired
  $('set-signout-row').hidden = !s?.data?.passwordRequired
  if (s?.data && !s.data.authed) { showGate(); return }
  signedIn = true
  start()
})()

setInterval(() => {
  if (!signedIn || document.hidden || compose.open || state.editing !== null || !state.loaded) return
  load({ quiet: true }).then(fillTopics)
}, REFRESH_MS)
document.addEventListener('visibilitychange', () => {
  if (signedIn && !document.hidden && state.loaded && state.editing === null && !compose.open) load({ quiet: true }).then(fillTopics)
})

function hslToHex(h, s, l) {
  s /= 100; l /= 100
  const k = (n) => (n + h / 30) % 12
  const a = s * Math.min(l, 1 - l)
  const f = (n) => Math.round(255 * (l - a * Math.max(-1, Math.min(k(n) - 3, Math.min(9 - k(n), 1))))).toString(16).padStart(2, '0')
  return `#${f(0)}${f(8)}${f(4)}`
}

// ---------------------------------------------------------------------------------------------
// Tabs: Memories, Ask, Tidy

const TABS = ['memories', 'ask', 'tidy', 'questions', 'mirror']
let tab = 'memories'

function showTab(name, { focus = false } = {}) {
  if (name === tab) return
  const was = tab
  tab = name
  TABS.forEach((t, i) => {
    const btn = $(`tabbtn-${t}`)
    const on = t === name
    btn.setAttribute('aria-selected', String(on))
    btn.tabIndex = on ? 0 : -1
    $(`tab-${t}`).hidden = !on
    if (on) document.querySelector('.tabs').style.setProperty('--tab', String(i))
  })
  if (was === 'ask' && state.results === null) map.setMatches(null)
  if (name === 'ask' && askCited.size && state.results === null) map.setMatches(new Map([...askCited].map((id) => [id, 0.95])))
  if (focus && name === 'ask' && !askInput.disabled) askInput.focus()
  if (name === 'tidy') showAutoLeft()
  if (name === 'questions') refreshQuestions()
  if (name === 'mirror') refreshMirror()
}
for (const t of TABS) $(`tabbtn-${t}`).addEventListener('click', () => showTab(t, { focus: true }))
document.querySelector('.tabs').addEventListener('keydown', (e) => {
  const fwd = e.key === 'ArrowRight' || e.key === 'ArrowDown', back = e.key === 'ArrowLeft' || e.key === 'ArrowUp'
  if (!fwd && !back) return
  e.preventDefault()
  const next = TABS[(TABS.indexOf(tab) + (fwd ? 1 : TABS.length - 1)) % TABS.length]
  showTab(next)
  $(`tabbtn-${next}`).focus()
})

// ---------------------------------------------------------------------------------------------
// Claude: shared

let claudeInfo = null   // { on, left, demo } from /api/session

async function refreshClaude() {
  const r = await api('/session').catch(() => null)
  claudeInfo = r?.data?.claude ?? null
  renderClaudeState()
}

function renderClaudeState() {
  const on = !!claudeInfo?.on
  for (const id of ['tab-ask', 'tab-tidy', 'tab-questions', 'tab-mirror']) {
    const panel = $(id)
    let note = panel.querySelector('.claude-off')
    if (!on && !note) {
      note = document.createElement('p')
      note.className = 'claude-off'
      note.textContent = 'Claude isn’t connected yet. Add your Claude API key on the server to turn this on.'
      panel.prepend(note)
    } else if (on && note) note.remove()
  }
  askInput.disabled = askSend.disabled = !on || askBusy
  $('tidy-run').disabled = $('tidy-all').disabled = $('tidy-all-go').disabled = $('tidy-all-undo').disabled = !on || tidyBusy
  renderQuizPanel()
  renderMirrorPanel()
  renderMeta()
}

function renderMeta() {
  if (!claudeInfo?.on) { $('ask-meta').textContent = ''; return }
  const left = claudeInfo.left
  $('ask-meta').textContent = claudeInfo.demo
    ? 'Demo stand-in: answers are canned and nothing is sent to Claude.'
    : `Claude Opus 5.5 · ${left} ${left === 1 ? 'request' : 'requests'} left today`
}

function claudeErrorText(code) {
  switch (code) {
    case 'busy': return 'Claude is busy with another request. Try again in a moment.'
    case 'daily_limit': {
      const reset = new Date(Date.UTC(new Date().getUTCFullYear(), new Date().getUTCMonth(), new Date().getUTCDate() + 1))
      return `You’ve used today’s Claude requests. They reset at ${reset.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}.`
    }
    case 'claude_off': return 'Claude isn’t connected yet. Add your Claude API key on the server to turn this on.'
    case 'key': return 'Claude refused the API key. Check the key in the Anthropic Console, then update it on the server.'
    case 'refused': return 'Claude declined to answer that one. Try asking another way.'
    case 'unreachable': return 'Couldn’t reach Claude. Check your connection and try again.'
    case 'signed_out': return 'You were signed out. Sign in again to continue.'
    case 'stale': return 'These questions were answered or replaced on another device. Start a new round.'
    case 'mirror_stale': return 'This reading was replaced on another device. Open the new one from the Mirror tab.'
    default: return 'Something went wrong asking Claude. Try again.'
  }
}

/** POSTs and reads server-sent events. Returns null when it finished, or an error code. */
async function streamApi(path, body, onEvent) {
  let res
  try {
    res = await fetch(API_ROOT + path, {
      method: 'POST',
      headers: { 'X-Brain-Dashboard': '1', 'Content-Type': 'application/json', Accept: 'text/event-stream' },
      body: JSON.stringify(body),
      cache: 'no-store',
      credentials: 'same-origin',
    })
  } catch { return 'unreachable' }
  if (!res.ok) {
    let d = null
    try { d = await res.json() } catch { d = null }
    if (res.status === 401 && d?.error === 'signed_out') { showGate(); return 'signed_out' }
    return typeof d?.error === 'string' ? d.error : 'failed'
  }
  const reader = res.body.getReader()
  const dec = new TextDecoder()
  let buf = '', ended = null
  try {
    for (;;) {
      const { value, done } = await reader.read()
      if (done) break
      buf += dec.decode(value, { stream: true })
      let i
      while ((i = buf.indexOf('\n\n')) >= 0) {
        const chunk = buf.slice(0, i)
        buf = buf.slice(i + 2)
        for (const line of chunk.split('\n')) {
          if (!line.startsWith('data: ')) continue
          let ev
          try { ev = JSON.parse(line.slice(6)) } catch { continue }
          if (ev?.t === 'done') ended = 'done'
          else if (ev?.t === 'error') ended = typeof ev.code === 'string' ? ev.code : 'failed'
          else if (ev && typeof ev === 'object') {
            if (ev.t === 'start' && Number.isFinite(ev.left) && claudeInfo) { claudeInfo.left = ev.left; renderMeta() }
            onEvent(ev)
          }
        }
      }
    }
  } catch { return ended && ended !== 'done' ? ended : 'unreachable' }
  return ended === 'done' ? null : (ended ?? 'unreachable')
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms))

function resetClaudeViews() {
  if (settings.open) settings.close()
  resetImport()
  askHistory.length = 0
  askCited.clear()
  $('ask-log').replaceChildren()
  $('ask-intro').hidden = false
  $('tidy-list').replaceChildren()
  $('tidy-status').textContent = ''
  $('tidy-intro').hidden = false
  tidyAll = null
  $('tidy-report').hidden = true
  closeTidyAllConfirm({ focus: false })
  if (qstage.open) qstage.close()
  quiz.status = null
  quiz.answers = null
  mirror.status = null
  mirror.idx = 0
  you.tried = false; you.error = null
  claudeInfo = null
  showTab('memories')
}

/** Opens a memory in the list (from a citation or a Tidy card). */
function openMemory(id) {
  if (!state.byId.has(id)) return
  showTab('memories')
  revealInList(id)
  select(id, { scroll: true })
  map.ping(id)
}

// ---------------------------------------------------------------------------------------------
// Ask your Brain

const askForm = $('ask-form')
const askInput = $('ask-input')
const askSend = $('ask-send')
const askHistory = []        // the last few { q, a } turns, for follow-up questions
const askCited = new Set()   // memories the last answer used
let askBusy = false
const askStatus = Object.assign(document.createElement('p'), { className: 'sr-only', id: 'ask-status' })
askStatus.setAttribute('role', 'status')
$('tab-ask').append(askStatus)

const SUGGESTIONS = ['What am I working on right now?', 'Who are the people in my life?', 'What are my goals?', 'What should a new AI know about me?']
for (const q of SUGGESTIONS) {
  const b = document.createElement('button')
  b.type = 'button'
  b.className = 'chip'
  b.textContent = q
  b.addEventListener('click', () => { if (!askBusy && claudeInfo?.on) ask(q) })
  $('ask-suggest').append(b)
}

askInput.addEventListener('input', () => {
  askInput.style.height = 'auto'
  askInput.style.height = `${Math.min(140, askInput.scrollHeight)}px`
})
askInput.addEventListener('keydown', (e) => {
  if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); askForm.requestSubmit() }
})
askForm.addEventListener('submit', (e) => {
  e.preventDefault()
  const q = askInput.value.trim()
  if (!q || askBusy || !claudeInfo?.on) return
  askInput.value = ''
  askInput.style.height = ''
  ask(q)
})

function scrollAsk() {
  const box = $('ask-scroll')
  if (box.scrollHeight > box.clientHeight) box.scrollTop = box.scrollHeight
}

async function ask(question) {
  askBusy = true
  renderClaudeState()
  $('ask-intro').hidden = true
  askCited.clear()
  if (state.results === null) map.setMatches(null)

  const qEl = document.createElement('li')
  qEl.className = 'msg msg--q'
  qEl.textContent = question
  const aEl = document.createElement('li')
  aEl.className = 'msg msg--a is-live'
  const think = document.createElement('p')
  think.className = 'msg__think'
  const thinkText = document.createElement('span')
  thinkText.textContent = 'Reading your memories…'
  think.append(thinkText)
  const textEl = document.createElement('p')
  textEl.className = 'msg__text'
  aEl.append(think, textEl)
  $('ask-log').append(qEl, aEl)
  scrollAsk()
  map.setBusy(true)

  let thought = '', answer = '', buf = '', started = false
  const emitText = (t) => {
    if (!t) return
    answer += t
    const w = document.createElement('span')
    w.className = 'word'
    w.textContent = t
    textEl.append(w)
  }
  const emitCite = (id) => {
    const m = state.byId.get(id)
    if (!m) { emitText(`[#${id}]`); return }
    answer += `[#${id}]`
    const b = document.createElement('button')
    b.type = 'button'
    b.className = 'cite'
    b.style.setProperty('--c', colorOf(m.category))
    b.textContent = `#${id}`
    b.title = m.content
    b.setAttribute('aria-label', `Memory ${id}: ${m.content}`)
    b.addEventListener('click', () => openMemory(id))
    b.addEventListener('pointerenter', () => map.peek(id))
    b.addEventListener('pointerleave', () => map.peek(null))
    textEl.append(b)
    if (!askCited.has(id)) { askCited.add(id); map.ping(id) }
  }
  const feed = (delta, final = false) => {
    buf += delta
    for (;;) {
      const i = buf.indexOf('[')
      if (i === -1) { emitText(buf); buf = ''; break }
      if (i > 0) { emitText(buf.slice(0, i)); buf = buf.slice(i) }
      const m = /^\[#(\d{1,7})\]/.exec(buf)
      if (m) { emitCite(Number(m[1])); buf = buf.slice(m[0].length); continue }
      if (!final && /^\[(#\d{0,7})?$/.test(buf)) break
      emitText('['); buf = buf.slice(1)
    }
  }

  const err = await streamApi('/ask', { question, history: askHistory.slice(-4) }, (ev) => {
    if (ev.t === 'think' && typeof ev.v === 'string') {
      thought += ev.v
      thinkText.textContent = thought.length > 220 ? '…' + thought.slice(-220) : thought
    } else if (ev.t === 'text' && typeof ev.v === 'string') {
      if (!started) {
        started = true
        map.setBusy(false)
        think.classList.add('is-done')
        if (!thought) think.hidden = true
      }
      feed(ev.v)
      scrollAsk()
    } else if (ev.t === 'cut') {
      emitText(' …')
    }
  })
  feed('', true)
  map.setBusy(false)
  aEl.classList.remove('is-live')
  think.classList.add('is-done')
  if (!thought) think.hidden = true
  if (err) {
    const p = document.createElement('p')
    p.className = 'msg__error'
    p.textContent = claudeErrorText(err)
    aEl.append(p)
    askStatus.textContent = p.textContent
    if (err === 'daily_limit' && claudeInfo) claudeInfo.left = 0
  } else {
    askHistory.push({ q: question, a: answer.slice(0, 2000) })
    if (askHistory.length > 4) askHistory.shift()
    askStatus.textContent = answer.replace(/\[#(\d+)\]/g, ' (memory $1)')
    if (askCited.size && state.results === null && tab === 'ask') map.setMatches(new Map([...askCited].map((id) => [id, 0.95])))
    sound.play('answer')
  }
  askBusy = false
  renderClaudeState()
  scrollAsk()
  if (!matchMedia('(max-width: 860px)').matches) askInput.focus()
}

// ---------------------------------------------------------------------------------------------
// Tidy with Claude

let tidyBusy = false
const tidyStatus = $('tidy-status')

$('tidy-run').addEventListener('click', async () => {
  if (tidyBusy || !claudeInfo?.on) return
  tidyBusy = true
  renderClaudeState()
  $('tidy-run').textContent = 'Reading…'
  closeTidyAllConfirm({ focus: false })
  $('tidy-list').replaceChildren()
  tidyStatus.classList.add('is-busy')
  tidyStatus.textContent = `Claude is reading all ${state.memories.length} memories. This can take a minute.`
  map.setBusy(true)
  let found = null
  const err = await streamApi('/tidy', {}, (ev) => {
    if (ev.t === 'result' && Array.isArray(ev.suggestions)) found = ev.suggestions
  })
  map.setBusy(false)
  tidyBusy = false
  tidyStatus.classList.remove('is-busy')
  $('tidy-run').textContent = 'Look Again'
  renderClaudeState()
  if (err || !found) { tidyStatus.textContent = claudeErrorText(err ?? 'failed'); return }
  const usable = found.filter(validFix)
  $('tidy-intro').hidden = usable.length > 0
  tidyStatus.textContent = usable.length
    ? `${usable.length} ${usable.length === 1 ? 'suggestion' : 'suggestions'}. ${removesText(usable)}Nothing changes until you tap Apply.`
    : 'Your Brain is already tidy. Nothing to change.'
  $('tidy-list').replaceChildren(...usable.map(fixCard))
  if (autoTidy?.left?.length) api('/tidy/auto/seen', { method: 'POST' }).then(() => { if (autoTidy) autoTidy.left = [] }).catch(() => {})
  sound.play('answer')
})

/** "Applying all of them removes 3 memories. " for the suggestions that merge or forget. */
function removesText(list) {
  const n = list.reduce((sum, s) => sum + (s.kind === 'merge' ? s.ids.length - 1 : s.kind === 'forget' ? s.ids.length : 0), 0)
  if (!n) return ''
  return `Applying all of them removes ${n} ${n === 1 ? 'memory' : 'memories'} (merged into another or forgotten). `
}

/** A merge keeps the first note: if a note merged away was pinned, the kept one takes the pin. */
function carryPin(s, body) {
  if (s.kind === 'merge' && pinsOn() && !isPinned(state.byId.get(s.ids[0])) && s.ids.slice(1).some((id) => isPinned(state.byId.get(id)))) {
    body.pinned = true
  }
  return body
}

function validFix(s) {
  return s && ['merge', 'update', 'forget'].includes(s.kind) && Array.isArray(s.ids) && s.ids.length > 0 &&
    s.ids.every((id) => Number.isInteger(id) && state.byId.has(id)) && typeof s.reason === 'string' &&
    typeof s.content === 'string' && typeof s.category === 'string'
}

const KIND = { merge: 'Merge', update: 'Update', forget: 'Forget' }

function fixCard(s, i) {
  const li = document.createElement('li')
  li.className = 'fix'
  li.style.setProperty('--i', String(i))
  li.dataset.ids = s.ids.join(',')
  const kind = span(`fix__kind fix__kind--${s.kind}`, KIND[s.kind])
  const reason = document.createElement('p')
  reason.className = 'fix__reason'
  reason.textContent = s.reason
  li.append(kind, reason)
  for (const id of s.ids) {
    const m = state.byId.get(id)
    const old = document.createElement('p')
    old.className = 'fix__old'
    const tag = document.createElement('b')
    tag.textContent = `#${id}`
    old.append(tag, document.createTextNode(m.content))
    li.append(old)
  }
  if (s.kind !== 'forget') {
    const neu = document.createElement('p')
    neu.className = 'fix__new'
    neu.textContent = s.content
    const was = state.byId.get(s.ids[0]).category
    if (s.category && s.category !== was) {
      const t = span('fix__topic', `Topic: ${was} → ${s.category}`)
      neu.append(t)
    }
    li.append(neu)
  }
  const actions = document.createElement('div')
  actions.className = 'fix__actions'
  const apply = button(s.kind === 'forget' ? 'Forget' : 'Apply', s.kind === 'forget' ? 'btn btn--danger btn--small' : 'btn btn--primary btn--small', () => applyFix(s, li))
  const skip = button('Skip', 'btn btn--ghost btn--small', () => dropFix(li))
  actions.append(apply, skip)
  li.append(actions)
  li.addEventListener('pointerenter', () => map.peek(s.ids[0]))
  li.addEventListener('pointerleave', () => map.peek(null))
  return li
}

function dropFix(li) {
  li.classList.add('is-gone')
  setTimeout(() => {
    li.remove()
    if (!$('tidy-list').children.length) { tidyStatus.textContent = 'All done. Tap Look Again any time.'; $('tidy-intro').hidden = false }
  }, reducedMotion ? 0 : 420)
}

async function applyFix(s, li) {
  for (const b of li.querySelectorAll('button')) b.disabled = true
  if (!validFix(s)) { failFix(li, 'Those memories have changed since. Skip this one.'); return }
  const [keep, ...rest] = s.ids
  let ok = true
  if (s.kind === 'merge' || s.kind === 'update') {
    const body = { content: s.content }
    if (s.category) body.category = s.category
    carryPin(s, body)
    const r = await api(`/memories/${keep}`, { method: 'PATCH', body }).catch(() => null)
    ok = !!r?.ok
    if (ok && s.kind === 'update') map.ping(keep)
  }
  const gone = s.kind === 'merge' ? rest : s.kind === 'forget' ? s.ids : []
  if (ok) {
    for (const id of gone) {
      if (s.kind === 'merge') map.travel(id, keep)
      else map.vanish(id)
      const r = await api(`/memories/${id}`, { method: 'DELETE' }).catch(() => null)
      if (!r || (r.status !== 204 && r.status !== 404)) ok = false
    }
  }
  if (!ok) { failFix(li, 'Couldn’t apply that change. Check your connection and try again.'); return }
  await sleep(reducedMotion ? 0 : 850)
  await load({ quiet: true, flashId: s.kind === 'forget' ? null : keep })
  fillTopics()
  li.classList.add('is-done')
  li.querySelector('.fix__actions').replaceWith(Object.assign(document.createElement('p'), { className: 'fix__done', textContent: 'Done' }))
  // Other suggestions that touched a memory that's now gone no longer apply.
  for (const other of $('tidy-list').querySelectorAll('.fix:not(.is-done)')) {
    if (other.dataset.ids.split(',').some((id) => gone.includes(Number(id)))) failFix(other, 'This no longer applies.')
  }
  setTimeout(() => dropFix(li), reducedMotion ? 600 : 1400)
}

// ---------------------------------------------------------------------------------------------
// Auto Tidy: once a day the server merges and rewords by itself (see AutoTidy in serve.py)

let autoTidy = null   // status from /api/tidy/auto, or null when the server doesn't offer it
let autoTidyPoll = 0

async function loadAutoTidy() {
  const r = await api('/tidy/auto').catch(() => null)
  autoTidy = r?.ok ? r.data : null
  renderAutoTidy()
  return autoTidy
}

function autoTidyLastText(a) {
  if (a.running) return 'Tidying now. This can take a minute.'
  const parts = []
  if (a.last) {
    const when = new Date(a.last.when)
    const day = when.toDateString() === new Date().toDateString() ? 'Today' : when.toLocaleDateString([], { month: 'short', day: 'numeric' })
    const did = []
    if (a.last.merged) did.push(`merged ${a.last.merged}`)
    if (a.last.updated) did.push(`reworded ${a.last.updated}`)
    let text = `${day} at ${when.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}: `
    text += did.length ? `${did.join(', ')}, removed ${a.last.removed} ${a.last.removed === 1 ? 'memory' : 'memories'}.` : 'nothing needed changing.'
    if (a.left?.length) text += ` ${a.left.length} left for you in the Tidy tab.`
    if (a.last.undone) text += ' Undone.'
    parts.push(text)
  }
  if (a.checked && (!a.last || new Date(a.checked) - new Date(a.last.when) > 60000)) {
    const c = new Date(a.checked)
    parts.push(`Checked ${c.toDateString() === new Date().toDateString() ? 'today' : c.toLocaleDateString([], { month: 'short', day: 'numeric' })} at ${c.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}: nothing needed changing.`)
  }
  if (a.error) parts.push(`Couldn’t run at ${new Date(a.error.when).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' })}: ${claudeErrorText(a.error.error)} It tries again in an hour.`)
  return parts.join(' ')
}

function renderAutoTidy() {
  $('set-autotidy-sec').hidden = !autoTidy
  if (!autoTidy) return
  const sw = $('set-autotidy')
  sw.setAttribute('aria-checked', String(!!autoTidy.on))
  sw.disabled = !autoTidy.available
  const text = autoTidyLastText(autoTidy)
  $('set-autotidy-last-row').hidden = !text
  $('set-autotidy-last').textContent = text
  $('set-autotidy-undo').hidden = !(autoTidy.last?.canUndo && !autoTidy.running)
  $('set-autotidy-run').disabled = !autoTidy.available || autoTidy.running
  $('set-autotidy-run').textContent = autoTidy.running ? 'Running…' : 'Run Now'
}

/** Checks every few seconds while a run is going, then shows what it did. */
function watchAutoTidy() {
  clearTimeout(autoTidyPoll)
  autoTidyPoll = setTimeout(async () => {
    const a = await loadAutoTidy()
    if (a?.running) return watchAutoTidy()
    await load({ quiet: true })
    fillTopics()
    refreshClaude()
    if (a?.last && !a.error) toast(autoTidyLastText(a))
    else if (a?.error) toast(claudeErrorText(a.error.error), { error: true })
  }, 3000)
}

$('set-autotidy').addEventListener('click', async () => {
  if (!autoTidy?.available) return
  const on = $('set-autotidy').getAttribute('aria-checked') !== 'true'
  $('set-autotidy').setAttribute('aria-checked', String(on))
  const r = await api('/tidy/auto', { method: 'POST', body: { on } }).catch(() => null)
  if (r?.ok) { autoTidy = r.data; renderAutoTidy() }
  else { renderAutoTidy(); toast('Couldn’t change Auto Tidy. Check your connection and try again.', { error: true }) }
})

$('set-autotidy-run').addEventListener('click', async () => {
  $('set-autotidy-run').disabled = true
  const r = await api('/tidy/auto/run', { method: 'POST' }).catch(() => null)
  if (r?.status === 202) { autoTidy = r.data; renderAutoTidy(); watchAutoTidy(); return }
  renderAutoTidy()
  toast(claudeErrorText(r?.data?.error ?? 'unreachable'), { error: true })
})

$('set-autotidy-undo').addEventListener('click', async () => {
  $('set-autotidy-undo').disabled = true
  const r = await api('/tidy/auto/undo', { method: 'POST' }).catch(() => null)
  $('set-autotidy-undo').disabled = false
  if (!r?.ok) {
    if (r?.data?.status) { autoTidy = r.data.status; renderAutoTidy() }
    toast(r?.data?.error === 'busy' ? 'Auto Tidy is running. Try again when it finishes.' : 'Couldn’t undo. Check your connection and try again.', { error: true })
    return
  }
  autoTidy = r.data.status
  renderAutoTidy()
  await load({ quiet: true })
  fillTopics()
  const { restored, already, skipped, failed } = r.data
  let text = `Put back ${restored} ${restored === 1 ? 'memory' : 'memories'}.`
  if (already) text += ` ${already} ${already === 1 ? 'was' : 'were'} already in your Brain.`
  if (skipped) text += ` ${skipped} you’ve edited since ${skipped === 1 ? 'was' : 'were'} left as you wrote ${skipped === 1 ? 'it' : 'them'}.`
  if (failed) text += ` ${failed} couldn’t be put back. Try Undo again.`
  toast(text, { error: failed > 0 })
})

/** Puts the suggestions Auto Tidy left for you into the Tidy tab (once). */
function showAutoLeft() {
  if (tidyBusy || !autoTidy?.left?.length || $('tidy-list').children.length || !state.loaded) return
  const usable = autoTidy.left.filter(validFix)
  autoTidy.left = []
  api('/tidy/auto/seen', { method: 'POST' }).catch(() => {})
  if (!usable.length) return
  $('tidy-intro').hidden = true
  tidyStatus.textContent = `Auto Tidy left ${usable.length === 1 ? 'this' : 'these'} for you to decide. ${removesText(usable)}Nothing changes until you tap Apply.`
  $('tidy-list').replaceChildren(...usable.map(fixCard))
}

function failFix(li, text) {
  li.querySelector('.fix__err')?.remove()
  const p = document.createElement('p')
  p.className = 'msg__error fix__err'
  p.textContent = text
  li.append(p)
  for (const b of li.querySelectorAll('.fix__actions button')) b.disabled = b.textContent !== 'Skip'
}

// ---------------------------------------------------------------------------------------------
// Sound and the galaxy view

const soundBtn = $('sound-btn')
async function setSound(on) {
  soundBtn.setAttribute('aria-pressed', String(on))
  $('set-sound').setAttribute('aria-checked', String(on))
  await sound.set(on)
  try { localStorage.setItem('brain-sound', on ? '1' : '0') } catch { /* private mode */ }
}
soundBtn.addEventListener('click', () => setSound(!sound.on))
// Sound stays on between visits, but browsers only allow it to start after a tap or key press.
if ((() => { try { return localStorage.getItem('brain-sound') === '1' } catch { return false } })()) {
  soundBtn.setAttribute('aria-pressed', 'true')
  $('set-sound').setAttribute('aria-checked', 'true')
  const wake = () => { sound.set(true); removeEventListener('pointerdown', wake); removeEventListener('keydown', wake) }
  addEventListener('pointerdown', wake)
  addEventListener('keydown', wake)
}

const galaxyBtn = $('galaxy-btn')
const HINTS = {
  depth: 'Across and up are meaning; depth is time, newest in front. Drag to turn, scroll to zoom.',
  flat: 'Close memories are close in meaning. Scroll to zoom, drag to move, double-click to reset.',
}
function showDepth(on) {
  galaxyBtn.setAttribute('aria-pressed', String(on))
  $('maphint').textContent = on ? HINTS.depth : HINTS.flat
}
showDepth(in3d)
galaxyBtn.addEventListener('click', () => {
  const on = galaxyBtn.getAttribute('aria-pressed') !== 'true'
  map.setGalaxy(on)
  showDepth(on)
})
$('import-btn').addEventListener('click', () => {
  $('settings-btn').click()
  requestAnimationFrame(() => $('imp-copy').focus())
})

// ---------------------------------------------------------------------------------------------
// Settings, and importing from another AI

const settings = $('settings')
$('settings-btn').addEventListener('click', () => {
  $('imp-prompt').value = importPrompt()
  $('set-sound').setAttribute('aria-checked', String(sound.on))
  loadAutoTidy().then((a) => { if (a?.running) watchAutoTidy() })
  $('set-claude').textContent = claudeInfo?.on
    ? (claudeInfo.demo ? 'Demo stand-in (nothing is sent).' : `Connected · ${claudeInfo.left} ${claudeInfo.left === 1 ? 'request' : 'requests'} left today`)
    : 'Not connected. Add an API key on the server to use Ask and Tidy.'
  loadStart()
  settings.showModal()
})
$('settings-close').addEventListener('click', () => settings.close())
settings.addEventListener('click', (e) => { if (e.target === settings) settings.close() })   // the backdrop
$('set-sound').addEventListener('click', () => setSound(!sound.on))

// Start every chat with: Your Core or Everything. An older connector answers 404, and then it stays hidden.
const startRadios = [...document.querySelectorAll('input[name="set-start"]')]
let startSeq = 0

async function loadStart() {
  const seq = ++startSeq
  const r = await api('/settings').catch(() => null)
  if (seq !== startSeq) return   // a change was made meanwhile; its answer wins
  if (r?.status === 404) startWith = null
  else if (r?.ok && ['core', 'everything'].includes(r.data?.start)) startWith = r.data.start
  renderStart()
  renderCore()
}

function renderStart() {
  $('set-start-sec').hidden = startWith === null
  for (const input of startRadios) input.checked = input.value === startWith
}

for (const input of startRadios) {
  input.addEventListener('change', async () => {
    if (!input.checked || input.value === startWith) return
    const seq = ++startSeq
    const r = await api('/settings', { method: 'PATCH', body: { start: input.value } }).catch(() => null)
    if (seq !== startSeq) return
    if (r?.ok && ['core', 'everything'].includes(r.data?.start)) {
      startWith = r.data.start
      toast(startWith === 'everything' ? 'New chats start with everything in your Brain.' : 'New chats start with your Core.')
    } else if (r?.status === 404) {
      startWith = null
      toast('Your Brain doesn’t have this setting yet. Update your connector to use it.', { error: true })
    } else {
      toast('Couldn’t change how chats start. Check your connection and try again.', { error: true })
    }
    renderStart()
    renderCore()
  })
}

function importPrompt() {
  const base = ['identity', 'preference', 'person', 'family', 'project', 'goal', 'school', 'work', 'hobby', 'health']
  const topics = [...new Set([...topicCounts().map(([c]) => c), ...base])].slice(0, 16).join(', ')
  return `I'm moving what you know about me into my personal memory, called my Brain, which all of my AI assistants share.

Please list every lasting fact you know or remember about me, from your saved memories, my custom instructions and our past conversations. Include:
- who I am (name, age, where I live, school or work)
- the people in my life and how I know them
- my projects, goals, hobbies and interests
- how I like you to answer me (tone, length, format)
- anything else you'd want to know to help me well

Rules:
- One fact per item, written as one short sentence (under 300 characters) in the third person, starting with my name if you know it (for example: "Jordan plays bass in a band.").
- Only things that will stay true for months. Skip one-off details from single chats.
- Never include passwords, API keys, account or card numbers, or other secrets.
- Give each fact a short lowercase topic. Use these when they fit: ${topics}.

Reply with only a JSON code block in exactly this shape, and nothing else:
\`\`\`json
[
  {"topic": "identity", "memory": "Jordan is 17 and lives in Portland."},
  {"topic": "preference", "memory": "Jordan wants short, direct answers."}
]
\`\`\``
}

$('imp-copy').addEventListener('click', async () => {
  const box = $('imp-prompt')
  let ok = false
  try { await navigator.clipboard.writeText(box.value); ok = true } catch {
    box.focus(); box.select()
    try { ok = document.execCommand('copy') } catch { ok = false }
  }
  $('imp-copied').textContent = ok ? 'Copied. Paste it into ChatGPT, Gemini or any AI.' : 'Select the prompt and copy it.'
  const btn = $('imp-copy')
  btn.textContent = ok ? 'Copied ✓' : 'Copy Prompt'
  setTimeout(() => { btn.textContent = 'Copy Prompt' }, 2200)
})

const SECRET = /(sk-[a-z0-9]{8,}|api[_ -]?key|password|passcode|\bpin\b|-----begin|\b(?:\d[ -]?){13,19}\b|\b\d{3}-\d{2}-\d{4}\b)/i

/** Reads an AI's reply: the JSON block we asked for, or failing that, one fact per line. */
function parseImport(text) {
  const out = []
  const push = (memory, topic) => {
    memory = String(memory ?? '').replace(/\s+/g, ' ').trim()
    topic = String(topic ?? '').toLowerCase().replace(/[^\p{L}\p{N} _-]/gu, '').replace(/\s+/g, ' ').trim().slice(0, 40) || 'general'
    if (memory.length >= 4 && memory.length <= 2000) out.push({ memory, topic })
  }
  const fenced = text.match(/```(?:json)?\s*([\s\S]*?)```/i)?.[1] ?? text
  const a = fenced.indexOf('['), b = fenced.lastIndexOf(']')
  if (a >= 0 && b > a) {
    try {
      const arr = JSON.parse(fenced.slice(a, b + 1))
      if (Array.isArray(arr)) for (const o of arr) {
        if (typeof o === 'string') push(o, 'general')
        else if (o && typeof o === 'object') push(o.memory ?? o.fact ?? o.content ?? o.text, o.topic ?? o.category)
      }
    } catch { /* fall through to lines */ }
  }
  if (!out.length) {
    for (let line of text.split('\n')) {
      line = line.replace(/^\s*(?:[-*•]|\d+[.)])\s*/, '').trim()
      if (!line || /^```/.test(line)) continue
      let m = line.match(/^\[([^\]]{1,40})\]\s*(.+)$/) || line.match(/^\*{0,2}([A-Za-z][\w -]{0,39})\*{0,2}:\s+(.{6,})$/)
      if (m) push(m[2], m[1])
      else if (line.length >= 12 && line.length <= 400 && /[.!]$/.test(line)) push(line, 'general')
    }
  }
  const seen = new Set()
  const have = new Set(state.memories.map((m) => m.content.trim().toLowerCase()))
  return out.filter((x) => { const k = x.memory.toLowerCase(); if (seen.has(k)) return false; seen.add(k); return true })
    .filter((_, i, all) => { importCut = Math.max(0, all.length - IMPORT_MAX); return i < IMPORT_MAX })
    .map((x) => ({ ...x, secret: SECRET.test(x.memory), dupe: have.has(x.memory.toLowerCase()) }))
}

let importItems = []
let importing = false
const IMPORT_MAX = 500
let importCut = 0     // facts beyond IMPORT_MAX in the pasted reply

$('imp-preview').addEventListener('click', () => {
  const text = $('imp-paste').value
  $('imp-error').textContent = ''
  if (!text.trim()) { $('imp-error').textContent = 'Paste the reply from your other AI first.'; $('imp-paste').focus(); return }
  importItems = parseImport(text)
  if (!importItems.length) {
    $('imp-error').textContent = 'No memories found in that reply. Check you pasted the whole reply, including the code block.'
    $('imp-step3').hidden = true
    return
  }
  const list = $('imp-list')
  list.replaceChildren(...importItems.map((it, i) => {
    const li = document.createElement('li')
    const label = document.createElement('label')
    label.className = 'imp__item'
    label.style.setProperty('--c', colorOf(it.topic))
    label.style.setProperty('--i', String(i))
    const box = document.createElement('input')
    box.type = 'checkbox'
    box.checked = !it.secret && !it.dupe
    box.disabled = it.secret
    box.addEventListener('change', updateImportCount)
    const body = document.createElement('span')
    body.append(span('imp__topic', it.topic), span('imp__text', it.memory))
    if (it.secret) body.append(span('imp__note imp__note--warn', 'Looks like a secret, so it won’t be imported.'))
    else if (it.dupe) body.append(span('imp__note', 'Already in your Brain.'))
    label.append(box, body)
    li.append(label)
    it.el = label
    it.box = box
    return li
  }))
  $('imp-step3').hidden = false
  $('imp-progress').textContent = ''
  updateImportCount()
  $('imp-step3').scrollIntoView({ block: 'nearest', behavior: reducedMotion ? 'auto' : 'smooth' })
})

function updateImportCount() {
  const n = importItems.filter((it) => it.box.checked).length
  const usable = importItems.filter((it) => !it.secret).length
  $('imp-count').textContent = `Found ${importItems.length} ${importItems.length === 1 ? 'memory' : 'memories'}. Choose what to keep.` +
    (importCut ? ` ${importCut} more didn’t fit: import these, then paste the rest of the reply.` : '')
  $('imp-go').textContent = n ? `Import ${n} ${n === 1 ? 'Memory' : 'Memories'}` : 'Choose at least one'
  $('imp-go').disabled = !n || importing
  $('imp-toggle').textContent = n === usable ? 'Select None' : 'Select All'
}
$('imp-toggle').addEventListener('click', () => {
  const all = $('imp-toggle').textContent === 'Select All'
  for (const it of importItems) if (!it.secret) it.box.checked = all
  updateImportCount()
})

$('imp-go').addEventListener('click', async () => {
  const chosen = importItems.filter((it) => it.box.checked && !it.secret)
  if (!chosen.length || importing) return
  importing = true
  updateImportCount()
  for (const it of importItems) it.box.disabled = true
  const ids = []
  let dupes = 0, failed = 0, done = 0
  const progress = () => { $('imp-progress').textContent = `Importing ${done} of ${chosen.length}…` }
  progress()
  const queue = [...chosen]
  const worker = async () => {
    for (let it; (it = queue.shift());) {
      const r = await api('/memories', { method: 'POST', body: { content: it.memory, category: it.topic } }).catch(() => null)
      if (r?.status === 201 && Number.isInteger(r.data?.id)) { ids.push(r.data.id); it.el.classList.add('is-sent') }
      else if (r?.status === 409) dupes++
      else failed++
      done++
      progress()
    }
  }
  await Promise.all([worker(), worker(), worker()])
  importing = false
  if (!ids.length) {
    $('imp-progress').textContent = ''
    $('imp-error').textContent = failed
      ? 'Couldn’t import those memories. Check your connection and try again.'
      : 'Everything you chose is already in your Brain.'
    for (const it of importItems) it.box.disabled = it.secret
    updateImportCount()
    return
  }
  settings.close()
  if (state.results !== null) clearSearch({ render: false })
  if (state.topic !== null) setTopic(null, { render: false })
  showTab('memories')
  await load({ quiet: true })
  fillTopics()
  // The new memories arrive one after another on the map.
  ids.forEach((id, i) => setTimeout(() => map.burst(id), reducedMotion ? 0 : 200 + i * 110))
  const extra = [dupes && `${dupes} already there`, failed && `${failed} couldn’t be saved`].filter(Boolean).join(', ')
  toast(`Imported ${ids.length} ${ids.length === 1 ? 'memory' : 'memories'}${extra ? ` (${extra})` : ''}.`, { ms: 5000 })
  resetImport()
})

function resetImport() {
  importItems = []
  importing = false
  $('imp-paste').value = ''
  $('imp-list').replaceChildren()
  $('imp-step3').hidden = true
  $('imp-error').textContent = ''
  $('imp-progress').textContent = ''
  $('imp-copied').textContent = ''
}

// ---------------------------------------------------------------------------------------------
// Questions: Claude asks 5 questions about one part of your life; the answers go straight into
// the Brain. The round lives on the server (shared with the Mac app); answers stay on this page
// until the round is sent.

const qstage = $('qstage')
const qbody = $('qcard-body')
const quiz = { status: null, busy: false, answers: null, idx: 0, view: null }

async function refreshQuestions() {
  const r = await api('/questions').catch(() => null)
  if (r?.status === 404) {   // the public demo has no Questions
    document.documentElement.classList.add('no-quiz')
    $('tabbtn-questions').hidden = true
    $('tabbtn-mirror').hidden = true
    if (tab === 'questions' || tab === 'mirror') showTab('memories')
    return
  }
  if (r?.ok && r.data && typeof r.data === 'object') quiz.status = r.data
  renderQuizPanel()
}

function quizRound() {
  const rnd = quiz.status?.round
  return rnd && typeof rnd.id === 'string' && Array.isArray(rnd.questions) && rnd.questions.length ? rnd : null
}

function quizAnswers(rnd) {
  if (!quiz.answers || quiz.answers.round !== rnd.id) {
    quiz.answers = { round: rnd.id, list: rnd.questions.map(() => '') }
    quiz.idx = 0
  }
  return quiz.answers.list
}

function renderQuizPanel() {
  const st = quiz.status, rnd = quizRound(), on = !!claudeInfo?.on
  const has = st && (st.rounds > 0 || st.answered > 0)
  $('quiz-stats').hidden = !has
  if (st) {
    $('quiz-answered').textContent = String(st.answered ?? 0)
    $('quiz-learned').textContent = String(st.learned ?? 0)
    $('quiz-rounds').textContent = String(st.rounds ?? 0)
  }
  const done = rnd ? quizAnswers(rnd).filter((a) => a.trim()).length : 0
  $('quiz-start').textContent = rnd ? (done ? `Continue “${rnd.title}”` : `Answer “${rnd.title}”`) : has ? 'Next Round' : 'Start'
  $('quiz-start').disabled = !on || quiz.busy
  $('quiz-other').hidden = !rnd
  $('quiz-other').disabled = !on || quiz.busy
  const w = $('quiz-waiting')
  w.hidden = !rnd
  if (rnd) w.textContent = done ? `${done} of ${rnd.questions.length} answered so far.` : `${rnd.questions.length} questions are waiting.`
}

$('quiz-start').addEventListener('click', () => (quizRound() ? openStage() : newRound(false)))
$('quiz-other').addEventListener('click', () => newRound(true))
$('qstage-close').addEventListener('click', () => qstage.close())
qstage.addEventListener('close', () => { quiz.view = null; renderQuizPanel(); renderMirrorPanel() })
qstage.addEventListener('click', (e) => { if (e.target === qstage && quiz.view !== 'saving') qstage.close() })
qstage.addEventListener('cancel', (e) => { if (quiz.view === 'saving') e.preventDefault() })

function openStage() {
  if (!qstage.open) { qbody.replaceChildren(); qstage.showModal() }
  const rnd = quizRound()
  if (!rnd) return
  const list = quizAnswers(rnd)
  quiz.idx = Math.min(quiz.idx, list.length - 1)
  showQuestion()
}

/** Replaces the card's contents with a short move in depth: the old one sinks, the new one surfaces. */
function swapCard(build, { focus } = {}) {
  const put = () => {
    qbody.replaceChildren(...build())
    if (focus) qbody.querySelector(focus)?.focus()
  }
  if (reducedMotion || !qbody.animate || !qbody.childElementCount) { put(); return }
  const out = qbody.animate([{ opacity: 1, transform: 'none' }, { opacity: 0, transform: 'scale(0.96) translateY(-6px)' }],
    { duration: 150, easing: 'ease-in', fill: 'forwards' })
  out.finished.catch(() => {}).then(() => {
    out.cancel()
    put()
    qbody.animate([{ opacity: 0, transform: 'scale(1.035) translateY(10px)' }, { opacity: 1, transform: 'none' }],
      { duration: 340, easing: 'cubic-bezier(0.22, 1, 0.36, 1)' })
  })
}

const el = (tag, cls, text) => {
  const n = document.createElement(tag)
  if (cls) n.className = cls
  if (text !== undefined) n.textContent = text
  return n
}
function btn(text, cls, onClick) {
  const b = el('button', `btn ${cls}`, text)
  b.type = 'button'
  b.addEventListener('click', onClick)
  return b
}

function renderDots(n, at, done) {
  $('qstage-dock').hidden = !n
  $('qdots').replaceChildren(...Array.from({ length: n }, (_, i) => {
    const li = el('li', `qdot${i < at || done ? ' is-done' : ''}${i === at && !done ? ' is-now' : ''}`)
    li.append(el('span', 'sr-only', i < at || done ? `Question ${i + 1}, done` : i === at ? `Question ${i + 1}, current` : `Question ${i + 1}`))
    return li
  }))
}

function showQuestion() {
  const rnd = quizRound()
  if (!rnd) return
  const list = quizAnswers(rnd), i = quiz.idx, q = rnd.questions[i]
  quiz.view = 'ask'
  $('qstage-title').textContent = `${rnd.title} · ${i + 1} of ${rnd.questions.length}`
  renderDots(rnd.questions.length, i, false)
  swapCard(() => {
    const h = el('h2', 'qcard__q', q.text)
    h.id = 'qcard-q'
    const why = el('p', 'qcard__why', q.why ? `This fills in ${q.why.replace(/\.$/, '')}.` : '')
    const box = el('textarea', 'input qcard__input')
    box.rows = 3
    box.maxLength = 1000
    box.placeholder = 'Say as much or as little as you like…'
    box.setAttribute('aria-labelledby', 'qcard-q')
    box.setAttribute('enterkeyhint', i === list.length - 1 ? 'done' : 'next')
    box.value = list[i]
    box.addEventListener('input', () => { list[i] = box.value; next.textContent = nextLabel() })
    box.addEventListener('keydown', (e) => {
      if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) { e.preventDefault(); go(1) }
    })
    const last = i === list.length - 1
    const nextLabel = () => (last ? (list.some((a) => a.trim()) ? 'Save Answers' : 'Finish') : 'Next')
    const go = (d) => {
      list[i] = box.value
      if (d > 0 && last) { submitRound(); return }
      quiz.idx = Math.max(0, Math.min(list.length - 1, i + d))
      showQuestion()
    }
    const next = btn(nextLabel(), 'btn--primary', () => go(1))
    const skip = btn('Skip', 'btn--ghost', () => { list[i] = ''; box.value = ''; go(1) })
    const row = el('div', 'qcard__actions')
    if (i > 0) row.append(btn('Back', 'btn--ghost qcard__back', () => go(-1)))
    else if (!list.some((a) => a.trim())) row.append(btn('Different Topic', 'btn--ghost qcard__back', () => newRound(true)))
    row.append(skip, next)
    const hint = el('p', 'qcard__hint', 'Return for the next question. Shift-Return for a new line.')
    return [h, why, box, row, hint]
  }, { focus: '.qcard__input' })
}

function showWaiting(text) {
  quiz.view = 'saving'
  swapCard(() => {
    const w = el('div', 'qcard__wait')
    w.append(el('span', 'qcard__pulse'), el('p', 'qcard__waittext', text))
    return [w]
  })
}

function showProblem(code, retry) {
  quiz.view = 'error'
  $('qstage-dock').hidden = true
  swapCard(() => {
    const row = el('div', 'qcard__actions')
    if (retry) row.append(btn('Try Again', 'btn--primary', retry))
    row.append(btn('Close', 'btn--ghost', () => qstage.close()))
    return [el('h2', 'qcard__q qcard__q--small', claudeErrorText(code)), row]
  }, { focus: '.btn' })
}

async function newRound(skip) {
  if (quiz.busy || !claudeInfo?.on) return
  quiz.busy = true
  renderQuizPanel()
  if (!qstage.open) { qbody.replaceChildren(); qstage.showModal() }
  $('qstage-title').textContent = skip ? 'A different topic' : 'New round'
  renderDots(0)
  showWaiting('Reading your Brain for something worth asking…')
  let found = null
  const err = await streamApi('/questions/new', { skip }, (ev) => {
    if (ev.t === 'result' && ev.round) { found = ev.round; if (ev.status) quiz.status = ev.status }
  })
  quiz.busy = false
  if (err || !found) {
    renderQuizPanel()
    if (qstage.open) showProblem(err ?? 'failed', () => newRound(skip))
    return
  }
  quiz.status = { ...(quiz.status ?? {}), round: found }
  quiz.answers = null
  renderQuizPanel()
  if (qstage.open) showQuestion()
}

async function submitRound() {
  const rnd = quizRound()
  if (!rnd || quiz.busy) return
  const list = quizAnswers(rnd)
  const answers = rnd.questions.map((q, i) => ({ id: q.id, answer: list[i].trim() })).filter((a) => a.answer)
  quiz.busy = true
  renderDots(rnd.questions.length, rnd.questions.length, true)
  $('qstage-title').textContent = rnd.title
  showWaiting(answers.length ? 'Saving what you told me…' : 'Closing this round…')
  let saved = null
  const err = await streamApi('/questions/answer', { round: rnd.id, answers }, (ev) => {
    if (ev.t === 'result' && Array.isArray(ev.saved)) { saved = ev.saved; if (ev.status) quiz.status = ev.status }
  })
  quiz.busy = false
  if (err || !saved) {
    if (err === 'stale') { await refreshQuestions(); quiz.answers = null }
    renderQuizPanel()
    if (qstage.open) showProblem(err ?? 'failed', err === 'stale' ? () => newRound(false) : submitRound)
    return
  }
  quiz.answers = null
  quiz.idx = 0
  renderQuizPanel()
  if (saved.length) {
    quiz.reload = load({ quiet: true }).then(fillTopics).catch(() => {})
    sound.play('answer')
  }
  if (qstage.open) showSaved(rnd, saved, answers.length)
}

function showSaved(rnd, saved, answered) {
  quiz.view = 'done'
  $('qstage-title').textContent = rnd.title
  swapCard(() => {
    const items = saved.filter((s) => s && typeof s.content === 'string')
    const head = el('h2', 'qcard__q qcard__q--small', items.length
      ? `Your Brain learned ${items.length} ${items.length === 1 ? 'thing' : 'things'}.`
      : answered ? 'Nothing new to save from that round.' : 'Round skipped.')
    const ul = el('ul', 'qsaved')
    for (const s of items) {
      const li = el('li', 'qsaved__item')
      li.style.setProperty('--c', colorOf(typeof s.category === 'string' ? s.category : 'general'))
      const row = Number.isInteger(s.id) && s.id > 0 ? el('button', 'qsaved__open') : el('div', 'qsaved__open')
      row.append(el('span', `qsaved__kind${s.kind === 'updated' ? ' is-upd' : ''}`, s.kind === 'updated' ? 'Updated' : 'New'),
        el('span', 'qsaved__text', s.content))
      if (row.tagName === 'BUTTON') {
        row.type = 'button'
        row.title = 'Show this memory'
        row.addEventListener('click', async () => { qstage.close(); await quiz.reload; openMemory(s.id) })
      }
      li.append(row)
      ul.append(li)
    }
    const row = el('div', 'qcard__actions')
    row.append(btn('Done', 'btn--ghost', () => qstage.close()), btn('Next Round', 'btn--primary', () => newRound(false)))
    return items.length ? [head, ul, row] : [head, row]
  }, { focus: '.btn--primary' })
}

// ---------------------------------------------------------------------------------------------
// Tidy Everything: rounds of Tidy over the whole Brain, each applied straight away, then Undo.
// What it changed is kept in this page only (never saved), so Undo works until the page closes.

const TIDY_ROUNDS = 5
let tidyAll = null   // { changes } of the last run, for Undo

function closeTidyAllConfirm({ focus = true } = {}) {
  $('tidy-all-confirm').hidden = true
  $('tidy-all').hidden = false
  $('tidy-all').setAttribute('aria-expanded', 'false')
  if (focus) $('tidy-all').focus()
}

$('tidy-all').addEventListener('click', () => {
  if (tidyBusy) return
  $('tidy-all-confirm').hidden = false
  $('tidy-all').hidden = true
  $('tidy-all').setAttribute('aria-expanded', 'true')
  $('tidy-all-go').focus()
})
$('tidy-all-cancel').addEventListener('click', () => closeTidyAllConfirm())
$('tidy-all-confirm').addEventListener('keydown', (e) => { if (e.key === 'Escape') { e.stopPropagation(); closeTidyAllConfirm() } })
$('tidy-all-go').addEventListener('click', () => runTidyAll())
$('tidy-all-undo').addEventListener('click', () => undoTidyAll())

function tidyStart(text) {
  tidyBusy = true
  renderClaudeState()
  tidyStatus.classList.add('is-busy')
  tidyStatus.textContent = text
  map.setBusy(true)
}

function tidyEnd() {
  map.setBusy(false)
  tidyBusy = false
  tidyStatus.classList.remove('is-busy')
  renderClaudeState()
}

/** Applies one round's suggestions and records what each changed. A suggestion that touches a memory
 *  an earlier one in the round already changed is left for the next round, which sees the new text. */
async function applyTidyRound(found, changes) {
  const touched = new Set()
  let done = 0, failed = 0
  for (const s of found) {
    if (!validFix(s) || s.ids.some((id) => touched.has(id))) continue
    for (const id of s.ids) touched.add(id)
    const before = s.ids.map((id) => { const m = state.byId.get(id); return { id, content: m.content, category: m.category } })
    const [keep, ...rest] = s.ids
    const change = { kind: s.kind, reason: s.reason, before, after: null, deleted: [] }
    if (s.kind !== 'forget') {
      const after = { content: s.content, category: s.category || before[0].category }
      const r = await api(`/memories/${keep}`, { method: 'PATCH', body: carryPin(s, { ...after }) }).catch(() => null)
      if (!r?.ok) { failed++; continue }
      change.after = after
    }
    for (const id of s.kind === 'forget' ? s.ids : rest) {
      const r = await api(`/memories/${id}`, { method: 'DELETE' }).catch(() => null)
      if (r && (r.status === 204 || r.status === 404)) change.deleted.push(id)
      else failed++
    }
    if (change.after || change.deleted.length) { changes.push(change); done++ }
  }
  return { done, failed }
}

async function runTidyAll() {
  if (tidyBusy || !claudeInfo?.on) return
  closeTidyAllConfirm({ focus: false })
  $('tidy-list').replaceChildren()
  $('tidy-report').hidden = true
  const from = state.memories.length
  const changes = []
  let err = null, failed = 0
  tidyStart(`Round 1 of up to ${TIDY_ROUNDS}: Claude is reading all ${from} memories. This can take a few minutes.`)
  for (let round = 1; round <= TIDY_ROUNDS; round++) {
    if (round > 1) tidyStatus.textContent = `Round ${round} of up to ${TIDY_ROUNDS}: ${changes.length} ${changes.length === 1 ? 'change' : 'changes'} so far. Claude is checking for more.`
    let found = null
    err = await streamApi('/tidy', { all: true }, (ev) => {
      if (ev.t === 'result' && Array.isArray(ev.suggestions)) found = ev.suggestions
    })
    if (err || !found) { err = err ?? 'failed'; break }
    if (!found.length) break
    tidyStatus.textContent = `Round ${round}: making ${found.length} ${found.length === 1 ? 'change' : 'changes'}…`
    const r = await applyTidyRound(found, changes)
    failed += r.failed
    await load({ quiet: true })
    fillTopics()
    if (!r.done) break
  }
  tidyEnd()
  if (changes.length) tidyAll = { changes }
  showTidyAllReport(changes, from, err, failed)
  sound.play('answer')
}

function showTidyAllReport(changes, from, err, failed) {
  const n = (k) => changes.filter((c) => c.kind === k).length
  const parts = []
  if (n('merge')) parts.push(`merged ${n('merge')} ${n('merge') === 1 ? 'set' : 'sets'} of notes`)
  if (n('update')) parts.push(`reworded or moved ${n('update')}`)
  if (n('forget')) parts.push(`forgot ${changes.filter((c) => c.kind === 'forget').reduce((t, c) => t + c.deleted.length, 0)}`)
  const to = state.memories.length
  let text
  if (!changes.length) text = err ? claudeErrorText(err) : 'Your Brain is already tidy. Nothing to change.'
  else {
    text = `${err ? 'Stopped early. ' : 'Done. '}Claude ${parts.join(', ')}. You have ${to} ${to === 1 ? 'memory' : 'memories'} now (${from} before).`
    if (err) text += ` ${claudeErrorText(err)}`
  }
  if (failed) text += ` ${failed} ${failed === 1 ? 'change' : 'changes'} didn’t go through.`
  tidyStatus.textContent = text
  $('tidy-report').hidden = !tidyAll
  $('tidy-list').replaceChildren(...changes.map(doneCard))
}

/** A read-only card for a change Tidy Everything made. */
function doneCard(c, i) {
  const li = document.createElement('li')
  li.className = 'fix fix--done'
  li.style.setProperty('--i', String(Math.min(i, 12)))
  const reason = document.createElement('p')
  reason.className = 'fix__reason'
  reason.textContent = c.reason
  li.append(span(`fix__kind fix__kind--${c.kind}`, KIND[c.kind]), reason)
  for (const b of c.before) {
    const old = document.createElement('p')
    old.className = 'fix__old'
    old.textContent = b.content
    li.append(old)
  }
  if (c.after) {
    const neu = document.createElement('p')
    neu.className = 'fix__new'
    neu.textContent = c.after.content
    if (c.after.category !== c.before[0].category) neu.append(span('fix__topic', `Topic: ${c.before[0].category} → ${c.after.category}`))
    li.append(neu)
  }
  return li
}

/** Puts back what the last Tidy Everything changed, newest change first. A note you edited since is
 *  left as you wrote it. Forgotten and merged-away notes are saved again (with new ids). */
async function undoTidyAll() {
  const run = tidyAll
  if (!run || tidyBusy) return
  tidyStart('Putting your memories back the way they were…')
  await load({ quiet: true })
  const remap = new Map()   // old id -> id of the note saved again in its place
  const live = new Map([...state.byId].map(([id, m]) => [id, { content: m.content, category: m.category }]))
  let restored = 0, skipped = 0, failed = 0
  for (const c of [...run.changes].reverse()) {
    if (c.undone) continue   // put back by an earlier Undo that didn't finish
    const failedBefore = failed
    if (c.after) {
      const keep = c.before[0]
      const id = remap.get(keep.id) ?? keep.id
      const cur = live.get(id)
      const back = { content: keep.content, category: keep.category }
      if (cur && (cur.content !== c.after.content || cur.category !== c.after.category)) skipped++
      else if (cur) {
        const r = await api(`/memories/${id}`, { method: 'PATCH', body: back }).catch(() => null)
        if (r?.ok) { live.set(id, back); restored++ } else failed++
      } else {
        const r = await api('/memories', { method: 'POST', body: back }).catch(() => null)
        if (r?.ok && Number.isInteger(r.data?.id)) { remap.set(keep.id, r.data.id); live.set(r.data.id, back); restored++ }
        else if (r?.status === 409) restored++
        else failed++
      }
    }
    for (const b of c.before) {
      if (!c.deleted.includes(b.id)) continue
      const back = { content: b.content, category: b.category }
      const r = await api('/memories', { method: 'POST', body: back }).catch(() => null)
      if (r?.ok && Number.isInteger(r.data?.id)) { remap.set(b.id, r.data.id); live.set(r.data.id, back); restored++ }
      else if (r?.status === 409) restored++
      else failed++
    }
    if (failed === failedBefore) c.undone = true
  }
  await load({ quiet: true })
  fillTopics()
  tidyEnd()
  if (!failed) { tidyAll = null; $('tidy-report').hidden = true; $('tidy-list').replaceChildren() }
  let text = `Put back ${restored} ${restored === 1 ? 'note' : 'notes'}.`
  if (skipped) text += ` ${skipped} you edited since ${skipped === 1 ? 'was' : 'were'} left as you wrote ${skipped === 1 ? 'it' : 'them'}.`
  if (failed) text += ` ${failed} couldn’t be put back. Check your connection and tap Undo again.`
  tidyStatus.textContent = text
}

// ---------------------------------------------------------------------------------------------
// Mirror: Claude reads the whole Brain and says, bluntly, what it sees in you that you might not.
// That's Me saves an insight as a memory; Not Me makes later readings skip it. Shares the
// Questions stage (qstage) and its helpers.

const mirror = { status: null, busy: false, idx: 0, reload: null }

async function refreshMirror() {
  const r = await api('/mirror').catch(() => null)
  if (r?.status === 404) {
    $('tabbtn-mirror').hidden = true
    if (tab === 'mirror') showTab('memories')
    return
  }
  if (r?.ok && r.data && typeof r.data === 'object') mirror.status = r.data
  renderMirrorPanel()
  if (!quiz.status) await refreshQuestions().catch(() => {})
  renderYou()
  if (tab === 'mirror') maybePortrait()
}

function mirrorReading() {
  const r = mirror.status?.reading
  return r && typeof r.id === 'string' && Array.isArray(r.insights) && r.insights.length ? r : null
}

function renderMirrorPanel() {
  const st = mirror.status, r = mirrorReading(), on = !!claudeInfo?.on
  $('mirror-stats').hidden = !(st?.readings > 0)
  if (st) {
    $('mirror-readings').textContent = String(st.readings ?? 0)
    $('mirror-kept').textContent = String(st.kept ?? 0)
    $('mirror-rejected').textContent = String(st.rejected ?? 0)
  }
  const open = r ? r.insights.filter((i) => !i.status).length : 0
  $('mirror-start').textContent = mirror.busy ? 'Reading You…' : r ? 'New Reading' : 'Read Me'
  $('mirror-start').disabled = !on || mirror.busy
  $('mirror-last').hidden = !r
  $('mirror-last').textContent = open ? `Open Last Reading (${open} waiting)` : 'Open Last Reading'
  const w = $('mirror-waiting')
  w.hidden = !r
  if (r) w.textContent = `Last reading ${timeAgo(r.when)}.`
}

function timeAgo(iso) {
  const t = Date.parse(iso)
  if (!Number.isFinite(t)) return 'earlier'
  const m = Math.round((Date.now() - t) / 60000)
  if (m < 2) return 'just now'
  if (m < 60) return `${m} minutes ago`
  const h = Math.round(m / 60)
  if (h < 24) return `${h} ${h === 1 ? 'hour' : 'hours'} ago`
  const d = Math.round(h / 24)
  return `${d} ${d === 1 ? 'day' : 'days'} ago`
}

$('mirror-start').addEventListener('click', () => newReading())
$('mirror-last').addEventListener('click', () => {
  const r = mirrorReading()
  if (!r) return
  if (!qstage.open) { qbody.replaceChildren(); qstage.showModal() }
  const first = r.insights.findIndex((i) => !i.status)
  mirror.idx = first >= 0 ? first : 0
  showInsight()
})

async function newReading() {
  if (mirror.busy || !claudeInfo?.on) return
  mirror.busy = true
  renderMirrorPanel()
  if (!qstage.open) { qbody.replaceChildren(); qstage.showModal() }
  $('qstage-title').textContent = 'Mirror'
  renderDots(0)
  showWaiting('Reading you. Claude is going through everything in your Brain…')
  quiz.view = 'mirror-wait'   // Esc and the backdrop may close it; the reading still arrives
  let found = null
  const err = await streamApi('/mirror/new', {}, (ev) => {
    if (ev.t === 'result' && ev.reading) { found = ev.reading; if (ev.status) mirror.status = ev.status }
  })
  mirror.busy = false
  if (err || !found) {
    renderMirrorPanel()
    if (qstage.open) showProblem(err ?? 'failed', () => newReading())
    return
  }
  mirror.status = { ...(mirror.status ?? {}), reading: found }
  mirror.idx = 0
  renderMirrorPanel()
  sound.play('answer')
  if (qstage.open) showInsight()
}

function showInsight() {
  const r = mirrorReading()
  if (!r) return
  const n = r.insights.length, i = Math.min(mirror.idx, n - 1), it = r.insights[i]
  quiz.view = 'mirror'
  $('qstage-title').textContent = `Mirror · ${i + 1} of ${n}`
  renderDots(n, i, false)
  swapCard(() => {
    const h = el('h2', 'qcard__q mcard__head', it.headline)
    const detail = el('p', 'mcard__detail', it.detail)
    const change = el('div', 'mcard__change')
    change.append(el('span', 'mcard__label', 'What to change'), el('p', 'mcard__do', it.change))
    const out = [h, detail, change]
    const notes = (it.ids || []).map((id) => state.byId.get(id)).filter(Boolean)
    if (notes.length) {
      const ev = el('details', 'mcard__ev')
      ev.append(el('summary', '', `Based on ${notes.length} ${notes.length === 1 ? 'note' : 'notes'}`))
      const ul = el('ul', 'mcard__notes')
      for (const m of notes) {
        const li = el('li')
        const b = el('button', 'mcard__note', m.content)
        b.type = 'button'
        b.title = 'Show this memory'
        b.addEventListener('click', () => { qstage.close(); openMemory(m.id) })
        li.append(b)
        ul.append(li)
      }
      ev.append(ul)
      out.push(ev)
    }
    const row = el('div', 'qcard__actions')
    if (i > 0) row.append(btn('Back', 'btn--ghost qcard__back', () => { mirror.idx = i - 1; showInsight() }))
    if (it.status) {
      row.append(el('p', `mcard__state${it.status === 'kept' ? ' is-kept' : ''}`, it.status === 'kept' ? 'Saved to your Brain' : 'Marked as not you'))
      row.append(btn(i === n - 1 ? 'Finish' : 'Next', 'btn--primary', () => nextInsight(i)))
    } else {
      row.append(btn('Not Me', 'btn--ghost', () => judge(i, 'reject')), btn('That’s Me', 'btn--primary', () => judge(i, 'keep')))
    }
    out.push(row)
    return out
  }, { focus: '.qcard__actions .btn--primary' })
}

function nextInsight(i) {
  const r = mirrorReading()
  if (!r) return
  if (i >= r.insights.length - 1) { showMirrorDone(); return }
  mirror.idx = i + 1
  showInsight()
}

async function judge(i, what) {
  const r = mirrorReading()
  if (!r || mirror.busy) return
  for (const b of qbody.querySelectorAll('.qcard__actions button')) b.disabled = true
  const res = await api(`/mirror/${what}`, { method: 'POST', body: { reading: r.id, index: i } }).catch(() => null)
  if (res?.status === 409) {
    await refreshMirror()
    if (qstage.open) showProblem('mirror_stale')
    return
  }
  if (!res?.ok || typeof res.data?.status !== 'string') {
    for (const b of qbody.querySelectorAll('.qcard__actions button')) b.disabled = false
    toast('Couldn’t save that. Check your connection and try again.', { error: true })
    return
  }
  r.insights[i].status = res.data.status
  r.insights[i].memoryId = res.data.memoryId ?? 0
  if (mirror.status) mirror.status[res.data.status === 'kept' ? 'kept' : 'rejected'] = (mirror.status[res.data.status === 'kept' ? 'kept' : 'rejected'] ?? 0) + 1
  if (res.data.status === 'kept') {
    mirror.reload = load({ quiet: true }).then(fillTopics).catch(() => {})
    sound.play('answer')
  }
  renderMirrorPanel()
  nextInsight(i)
}

function showMirrorDone() {
  const r = mirrorReading()
  if (!r) return
  quiz.view = 'done'
  const kept = r.insights.filter((i) => i.status === 'kept')
  const open = r.insights.filter((i) => !i.status).length
  $('qstage-title').textContent = 'Mirror'
  renderDots(r.insights.length, r.insights.length, true)
  swapCard(() => {
    const head = el('h2', 'qcard__q qcard__q--small', kept.length
      ? `You owned ${kept.length} of ${r.insights.length}. ${kept.length === 1 ? 'It’s' : 'They’re'} in your Brain now.`
      : 'You didn’t keep any of this reading.')
    const out = [head]
    if (open) out.push(el('p', 'mcard__detail', `${open} ${open === 1 ? 'insight is' : 'insights are'} still waiting. Open Last Reading to come back to ${open === 1 ? 'it' : 'them'}.`))
    if (kept.length) {
      const ul = el('ul', 'qsaved')
      for (const k of kept) {
        const li = el('li', 'qsaved__item')
        li.style.setProperty('--c', colorOf('insight'))
        const row = k.memoryId > 0 ? el('button', 'qsaved__open') : el('div', 'qsaved__open')
        row.append(el('span', 'qsaved__kind', 'Kept'), el('span', 'qsaved__text', k.memory))
        if (row.tagName === 'BUTTON') {
          row.type = 'button'
          row.title = 'Show this memory'
          row.addEventListener('click', async () => { qstage.close(); await mirror.reload; openMemory(k.memoryId) })
        }
        li.append(row)
        ul.append(li)
      }
      out.push(ul)
    }
    const row = el('div', 'qcard__actions')
    row.append(btn('Done', 'btn--primary', () => qstage.close()))
    out.push(row)
    return out
  }, { focus: '.btn--primary' })
}

// ---------------------------------------------------------------------------------------------
// You: an overview of the whole Brain at the top of the Mirror tab. The portrait is Claude's short
// summary of the user; it writes itself when the tab opens if there's none yet, or if the Brain has
// changed and the last one is at least 12 hours old (never when fewer than 10 requests are left today).

const PORTRAIT_AGE_MS = 12 * 3600 * 1000
const PORTRAIT_MIN_LEFT = 10
const PART_TITLES = { who: 'Who you are', now: 'What you’re working on', changed: 'What’s changed lately' }
const you = { busy: false, error: null, tried: false }

function brainFingerprint() {
  let newest = ''
  for (const m of state.memories) {
    const t = String(m.updated_at || m.created_at || '')
    if (t > newest) newest = t
  }
  return `${state.memories.length}|${newest}`
}

function portraitStale(p) {
  if (!p) return true
  const age = Date.now() - Date.parse(p.when)
  return p.fingerprint !== brainFingerprint() && !(age < PORTRAIT_AGE_MS)
}

/** Writes a portrait by itself when it's due. Once per page view, so a failure doesn't repeat. */
function maybePortrait() {
  if (you.tried || you.busy || !state.loaded || !mirror.status || !claudeInfo?.on) return
  if (!portraitStale(mirror.status.portrait)) return
  if (!(claudeInfo.left >= PORTRAIT_MIN_LEFT)) return
  you.tried = true
  writePortrait()
}

async function writePortrait() {
  if (you.busy || !claudeInfo?.on) return
  you.busy = true
  you.error = null
  renderPortrait()
  let found = null
  const err = await streamApi('/mirror/portrait', {}, (ev) => { if (ev.t === 'result' && ev.portrait) found = ev.portrait })
  you.busy = false
  if (found) mirror.status = { ...(mirror.status ?? {}), portrait: found }
  else you.error = err ?? 'failed'
  renderPortrait()
}

function noteList(ids) {
  const notes = (ids || []).map((id) => state.byId.get(id)).filter(Boolean)
  if (!notes.length) return null
  const ev = el('details', 'mcard__ev you__ev')
  ev.append(el('summary', '', `Based on ${notes.length} ${notes.length === 1 ? 'note' : 'notes'}`))
  const ul = el('ul', 'mcard__notes')
  for (const m of notes) {
    const li = el('li')
    const b = el('button', 'mcard__note', m.content)
    b.type = 'button'
    b.title = 'Show this memory'
    b.addEventListener('click', () => openMemory(m.id))
    li.append(b)
    ul.append(li)
  }
  ev.append(ul)
  return ev
}

function renderPortrait() {
  const p = mirror.status?.portrait, on = !!claudeInfo?.on
  const box = $('you-portrait'), head = $('you-headline'), parts = $('you-parts'), when = $('you-when'), refresh = $('you-refresh')
  box.setAttribute('aria-busy', String(you.busy))
  box.classList.toggle('is-writing', you.busy)
  parts.replaceChildren()
  if (p && Array.isArray(p.parts)) {
    head.textContent = p.headline
    for (const part of p.parts) {
      const d = el('div', 'you__part')
      d.append(el('h5', 'you__parth', PART_TITLES[part.title] ?? ''), el('p', 'you__text', part.text))
      const ev = noteList(part.ids)
      if (ev) d.append(ev)
      parts.append(d)
    }
  } else {
    head.textContent = you.busy ? 'Writing your portrait…'
      : on ? 'Your portrait isn’t written yet.' : 'Turn on Claude to get a portrait of you.'
    if (you.busy) parts.append(el('p', 'you__text you__text--dim', 'Claude is reading everything in your Brain. The rest of this page is ready below.'))
  }
  if (you.error && !you.busy) parts.append(el('p', 'you__error', claudeErrorText(you.error)))
  const bits = []
  if (p && you.busy) bits.push('Writing a new one…')
  else if (p) bits.push(`Written ${timeAgo(p.when)}.`)
  when.textContent = bits.join(' ')
  refresh.hidden = !on || (you.busy && !p)
  refresh.disabled = you.busy
  refresh.textContent = p ? 'Refresh' : 'Write It Now'
  refresh.title = 'Claude writes it again. 1 Claude request.'
}

const SOURCE_NAMES = { claude: 'Claude', 'claude-code': 'Claude Code', chatgpt: 'ChatGPT', dashboard: 'you', gemini: 'Gemini', perplexity: 'Perplexity', import: 'imports' }
function listWords(items) {
  return items.length < 2 ? items.join('') : `${items.slice(0, -1).join(', ')} and ${items[items.length - 1]}`
}

function renderYou() {
  renderPortrait()
  const total = state.memories.length, counts = topicCounts()
  $('you-count').textContent = state.loaded
    ? `${total} ${total === 1 ? 'memory' : 'memories'} in ${counts.length} ${counts.length === 1 ? 'topic' : 'topics'}.${weekLine()}`
    : 'Loading…'
  const bar = $('you-bar'), legend = $('you-legend')
  bar.replaceChildren()
  legend.replaceChildren()
  const top = counts.slice(0, 7), rest = counts.slice(7).reduce((n, [, c]) => n + c, 0)
  for (const [cat, n] of top) {
    const seg = el('span', 'you__seg')
    seg.style.flexGrow = String(n)
    seg.style.background = colorOf(cat)
    seg.style.color = colorOf(cat)
    bar.append(seg)
    const li = el('li', 'you__chip')
    const b = el('button', 'you__chipbtn')
    b.type = 'button'
    b.title = `Show ${cat} memories`
    b.style.setProperty('--c', colorOf(cat))
    b.append(el('span', 'you__dot'), el('span', '', `${cat} ${n}`))
    b.addEventListener('click', () => { setTopic(cat); showTab('memories') })
    li.append(b)
    legend.append(li)
  }
  if (rest) {
    const seg = el('span', 'you__seg you__seg--rest')
    seg.style.flexGrow = String(rest)
    bar.append(seg)
    legend.append(el('li', 'you__chip you__chip--plain', `${counts.length - 7} more ${counts.length - 7 === 1 ? 'topic' : 'topics'} (${rest})`))
  }
  bar.setAttribute('aria-label', top.map(([c, n]) => `${c} ${n}`).join(', '))
  bar.hidden = !total

  const by = new Map()
  for (const m of state.memories) by.set(m.source, (by.get(m.source) ?? 0) + 1)
  const src = [...by].sort((a, b) => b[1] - a[1]).slice(0, 5).map(([s, n]) => `${SOURCE_NAMES[s] ?? s} (${n})`)
  $('you-sources').textContent = src.length ? `Saved by ${listWords(src)}.` : ''

  const q = quiz.status
  const qt = $('you-quiz-topics')
  qt.replaceChildren()
  if (q && q.rounds > 0) {
    $('you-questions').textContent = `${q.rounds} ${q.rounds === 1 ? 'round' : 'rounds'} so far. Your Brain learned ${q.learned ?? 0} ${q.learned === 1 ? 'fact' : 'facts'} from your answers.`
    for (const t of (Array.isArray(q.topics) ? q.topics : []).slice(0, 8)) {
      const li = el('li', 'you__chip you__chip--plain')
      li.style.setProperty('--c', colorOf(String(t)))
      li.append(el('span', 'you__dot'), el('span', '', String(t)))
      qt.append(li)
    }
  } else {
    $('you-questions').textContent = 'No rounds yet. Answer five questions and your Brain fills in what it doesn’t know.'
  }
  qt.hidden = !qt.childElementCount
  $('you-quiz').textContent = q?.round ? 'Continue Questions' : 'Answer Questions'

  const owned = state.memories.filter((m) => m.category === 'insight')
    .sort((a, b) => String(b.created_at).localeCompare(String(a.created_at))).slice(0, 6)
  const ul = $('you-owned')
  ul.replaceChildren()
  for (const m of owned) {
    const li = el('li')
    const b = el('button', 'mcard__note', m.content)
    b.type = 'button'
    b.title = 'Show this memory'
    b.addEventListener('click', () => openMemory(m.id))
    li.append(b)
    ul.append(li)
  }
  ul.hidden = !owned.length
}

function weekLine() {
  const since = Date.now() - 7 * 86400000
  const n = state.memories.filter((m) => Date.parse(m.created_at) >= since).length
  return n ? ` ${n} added this week.` : ''
}

$('you-refresh').addEventListener('click', () => writePortrait())
$('you-quiz').addEventListener('click', () => showTab('questions', { focus: true }))
