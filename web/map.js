// The living map: one glowing node per memory, placed by meaning, with faint lines to its
// closest neighbours and signals travelling along them. Canvas 2D, ~100 nodes, no libraries.
//
// Motion: nodes ease to their places (an opening bloom from the centre, and a glide when the
// map is recomputed), drift gently, and fire signals along links. With reduced motion none of
// that runs: the map is drawn still, only when something changes.

const TAU = Math.PI * 2
const HIT_RADIUS = 16
const MIN_GAP = 15

export function createMap(canvas, { onHover, onSelect, reducedMotion, onEvent = () => {} }) {
  const ctx = canvas.getContext('2d')
  let w = 0, h = 0, dpr = 1
  let nodes = []
  let byId = new Map()
  let links = []
  let pulses = []
  let rings = []
  let hover = null
  let selected = null
  let matches = null        // Map id -> score while a search is showing, else null
  let topic = null          // category filter, else null
  let raf = 0
  let nextPulse = 0
  let dirty = true
  const sprites = new Map()
  const view = { k: 1, x: 0, y: 0 }  // zoom and pan: screen = map * k + (x, y)
  let labels = true
  let peek = null           // a memory pointed at in the list, lit like a hover
  let sweep = null          // the sonar ring of a search: { t0, ox, oy }
  let sparks = []           // pieces of a forgotten memory
  let camera = null         // a glide in progress: { from, to, t0, dur }
  const SWEEP_SPEED = 1.5   // px per ms
  // Galaxy view: the map as a 3D cloud. Across and up are meaning, as on the flat map; depth is
  // time (the newest memories at the front). It turns slowly; dragging spins it.
  let galaxy = false
  let galaxyAt = 0
  let yaw = 0, pitch = 0.38, spin = 0
  let lastFrame = 0
  let busy = false          // Claude is thinking: the map fires faster, in the accent colour

  // A faint starfield in three depths. It shifts less than the map when you pan, which gives
  // the map some depth. Fixed seed, so the sky is the same on every visit.
  const stars = (() => {
    let s = 7
    const rnd = () => ((s = (s * 16807) % 2147483647) / 2147483647)
    return Array.from({ length: 150 }, () => {
      const z = [0.12, 0.25, 0.45][Math.floor(rnd() * 3)]
      return { x: rnd(), y: rnd(), z, r: 0.4 + z * 1.4, ph: rnd() * TAU, sp: 0.4 + rnd() * 1.2 }
    })
  })()

  // A soft glow, drawn once per colour and stamped with drawImage (much cheaper than shadowBlur).
  function sprite(color) {
    let s = sprites.get(color)
    if (s) return s
    s = document.createElement('canvas')
    s.width = s.height = 64
    const g = s.getContext('2d')
    const grad = g.createRadialGradient(32, 32, 0, 32, 32, 32)
    grad.addColorStop(0, color)
    grad.addColorStop(0.25, withAlpha(color, 0.45))
    grad.addColorStop(1, withAlpha(color, 0))
    g.fillStyle = grad
    g.fillRect(0, 0, 64, 64)
    sprites.set(color, s)
    return s
  }

  function resize() {
    const rect = canvas.getBoundingClientRect()
    dpr = Math.min(window.devicePixelRatio || 1, 2)
    w = Math.max(1, rect.width)
    h = Math.max(1, rect.height)
    canvas.width = Math.round(w * dpr)
    canvas.height = Math.round(h * dpr)
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
    place()
    if (reducedMotion) for (const n of nodes) { n.x = n.hx; n.y = n.hy }
    dirty = true
  }

  /** Turns -1..1 map positions into pixels, then nudges apart nodes that would overlap. */
  function place() {
    const padX = Math.max(36, w * 0.08)
    const padY = Math.max(36, h * 0.1)
    for (const n of nodes) {
      n.hx = w / 2 + n.ux * (w / 2 - padX)
      n.hy = h / 2 + n.uy * (h / 2 - padY)
    }
    for (let iter = 0; iter < 40; iter++) {
      let moved = false
      for (let i = 0; i < nodes.length; i++) {
        for (let j = i + 1; j < nodes.length; j++) {
          const a = nodes[i], b = nodes[j]
          let dx = b.hx - a.hx, dy = b.hy - a.hy
          let d = Math.hypot(dx, dy)
          if (d >= MIN_GAP) continue
          if (d < 0.01) { dx = Math.cos(i + j); dy = Math.sin(i + j); d = 1 }
          const push = (MIN_GAP - d) / 2
          a.hx -= (dx / d) * push; a.hy -= (dy / d) * push
          b.hx += (dx / d) * push; b.hy += (dy / d) * push
          moved = true
        }
      }
      if (!moved) break
    }
    for (const n of nodes) {
      n.hx = Math.min(w - 14, Math.max(14, n.hx))
      n.hy = Math.min(h - 14, Math.max(14, n.hy))
    }
  }

  /**
   * memories: [{id, x, y, category, content}], links: [[a, b, similarity]].
   * Nodes already on the map glide to their new places; new ones are born where they land.
   */
  function setData(memories, linkList, colorOf, { bornId = null, bornDelay = 0 } = {}) {
    const first = nodes.length === 0
    const old = byId
    nodes = memories.map((m, i) => {
      const prev = old.get(m.id)
      const n = prev ?? {
        id: m.id,
        phase: (m.id * 2.399963) % TAU,
        speed: 0.35 + ((m.id * 7) % 10) / 40,
        x: w / 2, y: h / 2,
        born: 0,
        vis: 1,
      }
      n.ux = m.x
      n.uy = m.y
      n.time = Date.parse(m.created_at ?? '') || 0
      n.cat = m.category
      n.color = colorOf(m.category)
      n.r = 3.8 + Math.min(3, m.content.length / 80)
      n.order = i
      if (first) n.delay = 40 + ((m.id * 37) % 600)   // the opening bloom, staggered
      return n
    })
    byId = new Map(nodes.map((n) => [n.id, n]))
    const byTime = [...nodes].sort((a, b) => a.time - b.time || a.id - b.id)
    byTime.forEach((n, i) => { n.uz = nodes.length > 1 ? 0.85 - (1.7 * i) / (nodes.length - 1) : 0; n.depth ??= 1 })
    links = linkList
      .map(([a, b, s]) => ({ a: byId.get(a), b: byId.get(b), s }))
      .filter((l) => l.a && l.b)
    pulses = pulses.filter((p) => byId.has(p.l.a.id) && byId.has(p.l.b.id))
    if (hover && !byId.has(hover.id)) hover = null
    if (selected !== null && !byId.has(selected)) selected = null
    place()
    const now = performance.now()
    if (first) for (const n of nodes) n.start = now + n.delay
    if (bornId !== null && byId.has(bornId)) {
      const n = byId.get(bornId)
      const delay = reducedMotion ? 0 : bornDelay
      if (!old.has(bornId)) {
        n.x = n.hx; n.y = n.hy
        if (delay) n.start = now + delay   // stays hidden until whatever flies it in arrives
      }
      burst(n, delay)
    }
    if (reducedMotion) for (const n of nodes) { n.x = n.hx; n.y = n.hy; n.start = 0 }
    dirty = true
  }

  function burst(n, delay = 0) {
    const t = performance.now() + delay
    setTimeout(() => onEvent('born', { cat: n.cat, x: (n.px ?? n.hx) / w }), delay)
    rings.push({ n, t0: t, dur: 1100, color: n.color }, { n, t0: t + 180, dur: 1300, color: n.color })
    if (!reducedMotion && delay) {
      // A spray of light on arrival.
      for (let i = 0; i < 14; i++) {
        const ang = (i / 14) * TAU + Math.random() * 0.3, sp = 0.05 + Math.random() * 0.08
        sparks.push({ n, x: 0, y: 0, vx: Math.cos(ang) * sp, vy: Math.sin(ang) * sp, t0: t, dur: 700 + Math.random() * 400, color: n.color, size: 9 })
      }
    }
    dirty = true
  }

  /** A forgotten memory breaks into sparks that drift apart and fade, and leaves a closing echo. */
  function vanish(id) {
    const n = byId.get(id)
    if (!n) return
    const t = performance.now()
    const ghost = { ...n }
    rings.push({ n: ghost, t0: t, dur: 700, color: n.color, inward: true })
    onEvent('vanish', { cat: n.cat, x: (n.px ?? n.hx) / w })
    if (!reducedMotion) {
      for (let i = 0; i < 18; i++) {
        const ang = Math.random() * TAU, sp = 0.02 + Math.random() * 0.09
        sparks.push({ n: ghost, x: 0, y: 0, vx: Math.cos(ang) * sp, vy: Math.sin(ang) * sp - 0.015, t0: t, dur: 800 + Math.random() * 700, color: n.color, size: 6 + Math.random() * 6 })
      }
    }
    dirty = true
  }

  /**
   * Coloured signals that leave a memory along each of its links. With hops > 0, each signal
   * passes the thought on again when it arrives, so it spreads through the neighbourhood.
   */
  function fire(n, hops, from = null, t = performance.now()) {
    if (reducedMotion || !n) return
    for (const l of links) {
      if (l.a !== n && l.b !== n) continue
      const other = l.a === n ? l.b : l.a
      if (other === from) continue
      pulses.push({ l, t0: t, dur: 560 + (1 - l.s) * 900, flip: l.b === n, color: n.color, hops, src: n, dst: other })
    }
    dirty = true
  }

  /** How far the search ring has to travel to reach a node, in ms after it starts. */
  function sweepAt(n) {
    return Math.hypot(n.px - sweep.ox, n.py - sweep.oy) / SWEEP_SPEED
  }

  /** Eases the view to another zoom and pan. */
  function glide(to, dur = 560) {
    if (reducedMotion) { Object.assign(view, to); dirty = true; schedule(); return }
    camera = { from: { ...view }, to, t0: performance.now(), dur }
    schedule()
  }

  /** Where a node sits in the galaxy view, and how near it is (1 = the middle depth). */
  function project(n) {
    const cy = Math.cos(yaw), sy = Math.sin(yaw), cp = Math.cos(pitch), sp = Math.sin(pitch)
    const x = n.ux * cy + n.uz * sy
    const z0 = -n.ux * sy + n.uz * cy
    const y = n.uy * cp - z0 * sp
    const z = n.uy * sp + z0 * cp
    const f = 2.6 / (2.6 + z)
    const rx = (w / 2 - Math.max(36, w * 0.08)) * 0.82, ry = (h / 2 - Math.max(36, h * 0.1)) * 0.82
    return { x: w / 2 + x * f * rx, y: h / 2 + y * f * ry, f }
  }

  function visible(n) {
    if (topic !== null && n.cat !== topic) return 0.14
    if (matches !== null) return matches.has(n.id) ? 1 : 0.1
    return 1
  }

  function draw(t) {
    ctx.clearRect(0, 0, w, h)
    const focus = hover ?? peek ?? (selected !== null ? byId.get(selected) : null)

    // Camera glide (centring on a memory, resetting the view).
    if (camera) {
      const k = Math.min(1, Math.max(0, t - camera.t0) / camera.dur), e = 1 - Math.pow(1 - k, 3)
      view.k = camera.from.k + (camera.to.k - camera.from.k) * e
      view.x = camera.from.x + (camera.to.x - camera.from.x) * e
      view.y = camera.from.y + (camera.to.y - camera.from.y) * e
      if (k >= 1) camera = null
    }

    const dt = Math.min(50, Math.max(0, t - (lastFrame || t)))
    lastFrame = t
    if (galaxy) {
      if (!reducedMotion && !spinning) yaw += dt * 0.00011
      if (!spinning) { yaw += spin; spin *= 0.94; if (Math.abs(spin) < 1e-5) spin = 0 }
    }

    // Stars: wrap around the edges, move with a fraction of the pan (and the galaxy's turn), twinkle slowly.
    for (const s of stars) {
      const sx = (((s.x * w + view.x * s.z + yaw * w * 0.3 * s.z) % w) + w) % w
      const sy = (((s.y * h + view.y * s.z + (pitch - 0.38) * h * 0.3 * s.z) % h) + h) % h
      const tw = reducedMotion ? 0.6 : 0.55 + Math.sin(t / 1000 * s.sp + s.ph) * 0.45
      ctx.fillStyle = `rgba(200, 205, 255, ${(0.1 + s.z * 0.55) * tw})`
      ctx.fillRect(sx, sy, s.r, s.r)
    }
    if (sweep && t - sweep.t0 > Math.hypot(w, h) / SWEEP_SPEED + 200) sweep = null

    // Positions: ease toward home (flat or galaxy), plus a gentle drift.
    const settled = t - galaxyAt > 1100
    for (const n of nodes) {
      let tx = n.hx, ty = n.hy, tf = 1
      if (galaxy) { const g = project(n); tx = g.x; ty = g.y; tf = g.f }
      n.depth += (tf - n.depth) * (reducedMotion ? 1 : 0.1)
      if (reducedMotion) { n.x = tx; n.y = ty }
      if (!reducedMotion) {
        const started = t >= (n.start ?? 0)
        if (started) {
          const k = galaxy && settled ? 0.4 : 0.075
          n.x += (tx - n.x) * k
          n.y += (ty - n.y) * k
        }
        const drift = started ? 2.2 : 0
        n.dx = Math.cos(t / 1000 * n.speed + n.phase) * drift
        n.dy = Math.sin(t / 1000 * n.speed * 1.3 + n.phase) * drift
      } else {
        n.dx = n.dy = 0
      }
      n.px = (n.x + n.dx) * view.k + view.x
      n.py = (n.y + n.dy) * view.k + view.y
      // Fade toward what the filters say; during a search, only once the sonar ring has passed.
      const target = visible(n)
      if (reducedMotion) n.vis = target
      else if (!sweep || t - sweep.t0 >= sweepAt(n)) n.vis += (target - n.vis) * 0.14
      n.a = n.vis * (reducedMotion || t >= (n.start ?? 0) ? 1 : 0)
      n.a *= Math.min(1, Math.max(0.28, 0.35 + (n.depth - 0.6) * 1.7))
      n.a = Math.min(n.a, reducedMotion ? 1 : Math.max(0, Math.min(1, (t - (n.start ?? 0)) / 400)))
    }

    // Links.
    ctx.lineWidth = 1
    for (const l of links) {
      const touch = focus && (l.a === focus || l.b === focus)
      const base = 0.06 + (l.s - 0.85) * 1.6
      const a = Math.min(l.a.a, l.b.a) * (touch ? 0.75 : Math.max(0.05, base))
      if (a < 0.01) continue
      const g = ctx.createLinearGradient(l.a.px, l.a.py, l.b.px, l.b.py)
      g.addColorStop(0, withAlpha(l.a.color, a))
      g.addColorStop(1, withAlpha(l.b.color, a))
      ctx.strokeStyle = g
      ctx.lineWidth = touch ? 1.4 : 1
      ctx.beginPath()
      ctx.moveTo(l.a.px, l.a.py)
      ctx.lineTo(l.b.px, l.b.py)
      ctx.stroke()
    }

    // Signals travelling along links.
    if (!reducedMotion && links.length && t > nextPulse && !document.hidden) {
      const live = links.filter((l) => Math.min(l.a.a, l.b.a) > 0.5)
      if (live.length) {
        const l = live[Math.floor(Math.random() * live.length)]
        pulses.push({ l, t0: t, dur: (busy ? 500 : 900) + Math.random() * 900, flip: Math.random() < 0.5, color: busy ? '#b9adff' : undefined })
      }
      nextPulse = t + (busy ? 35 + Math.random() * 60 : 140 + Math.random() * 260)
    }
    const arrived = pulses.filter((p) => p.dst && t - p.t0 >= p.dur)
    pulses = pulses.filter((p) => t - p.t0 < p.dur)
    for (const p of arrived) {
      // The signal lands: a small flash, and it passes the thought on if it has hops left.
      rings.push({ n: p.dst, t0: t, dur: 600, color: p.color, small: true })
      p.dst.flare = t
      onEvent('land', { cat: p.dst.cat, x: p.dst.px / w })
      if (p.hops > 0) fire(p.dst, p.hops - 1, p.src, t)
    }
    for (const p of pulses) {
      const k = easeInOut(Math.min(1, Math.max(0, t - p.t0) / p.dur))
      const [from, to] = p.flip ? [p.l.b, p.l.a] : [p.l.a, p.l.b]
      const x = from.px + (to.px - from.px) * k
      const y = from.py + (to.py - from.py) * k
      const tail = Math.max(0, k - (p.dst ? 0.22 : 0.12))
      const tx = from.px + (to.px - from.px) * tail
      const ty = from.py + (to.py - from.py) * tail
      const alpha = (p.dst ? 0.35 + 0.65 * Math.sin(Math.PI * k) : Math.sin(Math.PI * k)) * Math.max(0.3, Math.min(from.a, to.a))
      const strong = p.dst ? 1 : 0.5
      ctx.strokeStyle = withAlpha(p.color ?? '#ffffff', strong * alpha)
      ctx.lineWidth = p.dst ? 2.2 : 1.6
      ctx.beginPath()
      ctx.moveTo(tx, ty)
      ctx.lineTo(x, y)
      ctx.stroke()
      ctx.globalAlpha = alpha
      const size = p.dst ? 26 : 18
      ctx.drawImage(sprite(p.color ?? to.color), x - size / 2, y - size / 2, size, size)
      ctx.globalAlpha = 1
    }

    // Nodes (far to near in the galaxy view).
    const order = galaxy || t - galaxyAt < 1500 ? [...nodes].sort((a, b) => a.depth - b.depth) : nodes
    for (const n of order) {
      if (n.a <= 0.005) continue
      const isFocus = n === focus
      const isMatch = matches?.has(n.id)
      const breathe = reducedMotion ? 1 : 1 + Math.sin(t / 900 + n.phase) * 0.08
      let flare = 0
      if (!reducedMotion) {
        if (n.flare && t - n.flare < 500) flare = Math.pow(1 - (t - n.flare) / 500, 2) * 0.9
        if (sweep && isMatch) {
          const since = t - sweep.t0 - sweepAt(n)
          if (since >= 0 && n.rung !== sweep.t0) { n.rung = sweep.t0; onEvent('land', { cat: n.cat, x: n.px / w }) }
          if (since >= 0 && since < 700) flare = Math.max(flare, Math.pow(1 - since / 700, 2) * 1.6)
        }
      }
      const glow = n.r * (isFocus ? 9 : isMatch ? 8 : 6) * breathe * (1 + flare) * n.depth
      ctx.globalAlpha = n.a * (isFocus ? 1 : 0.85)
      ctx.drawImage(sprite(n.color), n.px - glow / 2, n.py - glow / 2, glow, glow)
      ctx.globalAlpha = n.a
      ctx.fillStyle = isFocus ? '#ffffff' : n.color
      ctx.beginPath()
      ctx.arc(n.px, n.py, (isFocus ? n.r + 1.2 : n.r) * n.depth, 0, TAU)
      ctx.fill()
      ctx.globalAlpha = 1
    }

    // Topic names over their clusters (topics with three or more memories).
    if (labels) {
      const groups = new Map()
      for (const n of nodes) {
        if (n.a < 0.05) continue
        const g = groups.get(n.cat) ?? { x: 0, y: 0, top: Infinity, count: 0, color: n.color, a: 0 }
        g.x += n.px; g.y += n.py; g.top = Math.min(g.top, n.py); g.count++; g.a = Math.max(g.a, n.a)
        groups.set(n.cat, g)
      }
      ctx.font = '700 10.5px ui-rounded, system-ui, -apple-system, sans-serif'
      ctx.textAlign = 'center'
      ctx.textBaseline = 'bottom'
      for (const [cat, g] of groups) {
        if (g.count < 3) continue
        const cx = g.x / g.count
        const cy = Math.max(14, g.y / g.count - Math.min(60, (g.y / g.count - g.top) + 16))
        const text = cat.toUpperCase().split('').join(' ')
        ctx.globalAlpha = Math.min(1, g.a) * (topic === null || topic === cat ? 0.75 : 0.2) * (matches ? 0.5 : 1)
        ctx.fillStyle = 'rgba(6, 7, 12, 0.7)'
        const tw = ctx.measureText(text).width
        ctx.beginPath()
        ctx.roundRect(cx - tw / 2 - 7, cy - 15, tw + 14, 18, 9)
        ctx.fill()
        ctx.fillStyle = g.color
        ctx.fillText(text, cx, cy)
        ctx.globalAlpha = 1
      }
    }

    // Search matches: a ring whose size follows the score.
    if (matches !== null) {
      for (const [id, score] of matches) {
        const n = byId.get(id)
        if (!n || n.a < 0.5) continue
        const pulse = reducedMotion ? 0 : (Math.sin(t / 420 + n.phase) + 1) * 1.5
        ctx.strokeStyle = withAlpha(n.color, 0.55)
        ctx.lineWidth = 1.2
        ctx.beginPath()
        ctx.arc(n.px, n.py, n.r + 5 + (score - 0.8) * 30 + pulse, 0, TAU)
        ctx.stroke()
      }
    }

    // Selected: a slowly turning dashed ring.
    const sel = selected !== null ? byId.get(selected) : null
    if (sel && sel.a > 0.1) {
      ctx.save()
      ctx.translate(sel.px, sel.py)
      ctx.rotate(reducedMotion ? 0 : t / 2400)
      ctx.setLineDash([4, 5])
      ctx.strokeStyle = withAlpha(sel.color, 0.95)
      ctx.lineWidth = 1.6
      ctx.beginPath()
      ctx.arc(0, 0, sel.r + 9, 0, TAU)
      ctx.stroke()
      ctx.restore()
    }

    // The search's sonar ring.
    if (sweep && !reducedMotion) {
      const rad = Math.max(0, t - sweep.t0) * SWEEP_SPEED
      const fade = Math.max(0, 1 - rad / Math.hypot(w, h))
      if (fade > 0) {
        const g = ctx.createRadialGradient(sweep.ox, sweep.oy, Math.max(0, rad - 46), sweep.ox, sweep.oy, rad)
        g.addColorStop(0, 'rgba(139, 123, 255, 0)')
        g.addColorStop(1, `rgba(139, 123, 255, ${0.14 * fade})`)
        ctx.fillStyle = g
        ctx.beginPath()
        ctx.arc(sweep.ox, sweep.oy, rad, 0, TAU)
        ctx.fill()
        ctx.strokeStyle = `rgba(170, 160, 255, ${0.55 * fade})`
        ctx.lineWidth = 1.5
        ctx.stroke()
      }
    }

    // Sparks.
    sparks = sparks.filter((s) => t - s.t0 < s.dur)
    for (const s of sparks) {
      const age = t - s.t0
      if (age < 0) continue
      const k = age / s.dur
      const drag = (1 - Math.exp(-age / 420)) * 420   // decelerating travel
      const x = (s.n.px ?? s.n.hx) + s.vx * drag
      const y = (s.n.py ?? s.n.hy) + s.vy * drag + 0.00002 * age * age
      const size = s.size * (1 - k * 0.6)
      ctx.globalAlpha = Math.pow(1 - k, 1.5)
      ctx.drawImage(sprite(s.color), x - size / 2, y - size / 2, size, size)
    }
    ctx.globalAlpha = 1

    // Birth and vanishing rings.
    rings = rings.filter((r) => t - r.t0 < r.dur)
    for (const r of rings) {
      if (t < r.t0) continue
      const k = (t - r.t0) / r.dur
      const e = 1 - Math.pow(1 - k, 3)
      const radius = r.inward ? 30 * (1 - e) + 2 : r.small ? 4 + e * 14 : 6 + e * 46
      ctx.strokeStyle = withAlpha(r.color, (1 - k) * (r.small ? 0.6 : 0.9))
      ctx.lineWidth = r.inward ? 1.5 : 2 * (1 - k) + 0.5
      ctx.beginPath()
      ctx.arc(r.n.px ?? r.n.hx, r.n.py ?? r.n.hy, radius, 0, TAU)
      ctx.stroke()
    }
  }

  function frame(t) {
    raf = 0
    if (reducedMotion) {
      if (dirty || rings.length) draw(t)
      dirty = rings.length > 0 || camera !== null || (galaxy && spin !== 0)
      if (dirty) schedule()
      return
    }
    draw(t)
    schedule()
  }

  function schedule() {
    if (!raf && !document.hidden) raf = requestAnimationFrame(frame)
  }

  function nodeAt(clientX, clientY) {
    const rect = canvas.getBoundingClientRect()
    const x = clientX - rect.left, y = clientY - rect.top
    let best = null, bestD = HIT_RADIUS
    for (const n of nodes) {
      if (n.a < 0.3) continue
      const d = Math.hypot((n.px ?? n.x) - x, (n.py ?? n.y) - y)
      if (d < bestD) { best = n; bestD = d }
    }
    return best
  }

  // Zoom and pan: wheel or pinch to zoom, drag (two fingers on touch) to pan.
  const MIN_K = 0.6, MAX_K = 5
  function zoomAt(f, sx, sy) {
    camera = null
    const k = Math.min(MAX_K, Math.max(MIN_K, view.k * f))
    f = k / view.k
    view.x = sx - (sx - view.x) * f
    view.y = sy - (sy - view.y) * f
    view.k = k
    dirty = true
    schedule()
  }
  function local(e) {
    const r = canvas.getBoundingClientRect()
    return [e.clientX - r.left, e.clientY - r.top]
  }
  canvas.addEventListener('wheel', (e) => {
    e.preventDefault()
    const [sx, sy] = local(e)
    zoomAt(Math.exp(-e.deltaY * (e.ctrlKey ? 0.01 : 0.0022)), sx, sy)
  }, { passive: false })

  const down = new Map()   // pointerId -> [x, y]
  let dragged = false
  let spinning = false
  let pinch = null
  canvas.addEventListener('pointerdown', (e) => {
    down.set(e.pointerId, local(e))
    dragged = false
    if (down.size === 2) {
      const [a, b] = [...down.values()]
      pinch = { d: Math.hypot(a[0] - b[0], a[1] - b[1]), mx: (a[0] + b[0]) / 2, my: (a[1] + b[1]) / 2 }
    }
    if (e.pointerType === 'mouse' || down.size === 2) canvas.setPointerCapture?.(e.pointerId)
  })
  const lift = (e) => { down.delete(e.pointerId); if (down.size < 2) pinch = null; if (!down.size) spinning = false }
  canvas.addEventListener('pointerup', lift)
  canvas.addEventListener('pointercancel', lift)
  canvas.addEventListener('pointermove', (e) => {
    const prev = down.get(e.pointerId)
    if (!prev) return
    const p = local(e)
    down.set(e.pointerId, p)
    if (pinch && down.size === 2) {
      const [a, b] = [...down.values()]
      const d = Math.hypot(a[0] - b[0], a[1] - b[1])
      const mx = (a[0] + b[0]) / 2, my = (a[1] + b[1]) / 2
      view.x += mx - pinch.mx
      view.y += my - pinch.my
      zoomAt(d / (pinch.d || d), mx, my)
      pinch = { d, mx, my }
      dragged = true
    } else if (galaxy && down.size === 1) {
      const dx = p[0] - prev[0], dy = p[1] - prev[1]
      if (dragged || Math.abs(dx) + Math.abs(dy) > 3) {
        dragged = true
        spinning = true
        yaw += dx * 0.0075
        spin = dx * 0.0075 * 0.6
        if (e.pointerType === 'mouse') pitch = Math.max(-1.1, Math.min(1.1, pitch + dy * 0.005))
        canvas.classList.add('is-panning')
        schedule()
      }
    } else if (e.pointerType === 'mouse' && down.size === 1) {
      const dx = p[0] - prev[0], dy = p[1] - prev[1]
      if (dragged || Math.abs(dx) + Math.abs(dy) > 3) {
        dragged = true
        camera = null
        view.x += dx
        view.y += dy
        canvas.classList.add('is-panning')
        dirty = true
        schedule()
      }
    }
  })
  canvas.addEventListener('pointerup', () => canvas.classList.remove('is-panning'))
  canvas.addEventListener('dblclick', (e) => { e.preventDefault(); resetView() })

  function resetView() { glide({ k: 1, x: 0, y: 0 }, 460) }

  canvas.addEventListener('pointermove', (e) => {
    if (e.pointerType === 'touch' || down.size) return
    const n = nodeAt(e.clientX, e.clientY)
    if (n !== hover) {
      hover = n
      if (n) fire(n, 0)
      canvas.classList.toggle('is-pointing', !!n)
      onHover(n ? { id: n.id, x: n.px, y: n.py } : null)
      dirty = true
      schedule()
    }
  })
  canvas.addEventListener('pointerleave', () => {
    if (hover) { hover = null; onHover(null); dirty = true; schedule() }
  })
  canvas.addEventListener('click', (e) => {
    if (dragged) { dragged = false; return }
    const n = nodeAt(e.clientX, e.clientY)
    onSelect(n ? n.id : null)
  })

  new ResizeObserver(() => { resize(); schedule() }).observe(canvas)
  document.addEventListener('visibilitychange', () => { if (!document.hidden) { dirty = true; schedule() } })
  resize()
  schedule()

  return {
    setData(memories, linkList, colorOf, opts) { setData(memories, linkList, colorOf, opts); schedule() },
    setSelected(id) {
      const changed = id !== selected
      selected = id
      if (changed && id !== null) fire(byId.get(id), 1)   // the thought spreads two steps out
      dirty = true
      schedule()
    },
    setMatches(m) {
      matches = m
      if (!reducedMotion && nodes.length) {
        // The sonar starts at the best match (or the centre when the search is cleared).
        let best = null, top = -Infinity
        if (m) for (const [id, sc] of m) { const n = byId.get(id); if (n && sc > top) { top = sc; best = n } }
        sweep = { t0: performance.now(), ox: best?.px ?? w / 2, oy: best?.py ?? h / 2 }
      }
      dirty = true
      schedule()
    },
    /** Turns the galaxy view on or off. */
    setGalaxy(on) {
      if (on === galaxy) return
      galaxy = on
      galaxyAt = performance.now()
      if (!on) spin = 0
      onEvent('whoosh', {})
      dirty = true
      schedule()
    },
    /** While Claude thinks, the map fires faster in the accent colour. */
    setBusy(on) { busy = on; dirty = true; schedule() },
    /** A memory being used right now: it flashes and signals its neighbours. */
    ping(id) {
      const n = byId.get(id)
      if (!n) return
      const t = performance.now()
      n.flare = t
      rings.push({ n, t0: t, dur: 900, color: n.color })
      onEvent('land', { cat: n.cat, x: (n.px ?? n.hx) / w })
      fire(n, 0)
      dirty = true
      schedule()
    },
    /** A light travels from one memory into another (a merge), then the first one breaks up. */
    travel(fromId, toId) {
      const a = byId.get(fromId), b = byId.get(toId)
      if (!a || !b) return
      if (!reducedMotion) {
        const ghost = { ...a }
        pulses.push({ l: { a: ghost, b, s: 0.95 }, t0: performance.now(), dur: 750, flip: false, color: a.color, hops: 0, src: null, dst: b })
      }
      vanish(fromId)
      schedule()
    },
    /** Lights a memory as if pointed at (from the list); null to stop. */
    peek(id) {
      const n = id === null ? null : byId.get(id) ?? null
      if (n === peek) return
      peek = n
      if (n) fire(n, 0)
      dirty = true
      schedule()
    },
    /** Where a memory will sit on screen once any glide has finished (canvas pixels). */
    homeOf(id) {
      const n = byId.get(id)
      if (!n) return null
      if (galaxy) { const g = project(n); return { x: g.x * view.k + view.x, y: g.y * view.k + view.y } }
      const v = camera?.to ?? view
      return { x: n.hx * v.k + v.x, y: n.hy * v.k + v.y }
    },
    setTopic(cat) { topic = cat; dirty = true; schedule() },
    burst(id) { const n = byId.get(id); if (n) { burst(n); schedule() } },
    vanish(id) { vanish(id); schedule() },
    zoomBy(f) { zoomAt(f, w / 2, h / 2) },
    resetView,
    /** Pans (and zooms in a little) so a memory is in view. */
    centerOn(id) {
      const n = byId.get(id)
      if (!n || galaxy) return
      const v = camera?.to ?? view
      const sx = n.hx * v.k + v.x, sy = n.hy * v.k + v.y
      if (sx > 40 && sx < w - 40 && sy > 40 && sy < h - 40) return
      glide({ k: v.k, x: v.x + w / 2 - sx, y: v.y + h / 2 - sy })
    },
    clear() { nodes = []; byId = new Map(); links = []; pulses = []; rings = []; sparks = []; sweep = null; camera = null; selected = null; hover = null; peek = null; dirty = true; schedule() },
    pointOf(id) { const n = byId.get(id); return n ? { x: n.px ?? n.hx, y: n.py ?? n.hy } : null },
  }
}

function easeInOut(k) {
  return k < 0.5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2
}

/** '#rrggbb' + alpha -> 'rgba(...)'. */
function withAlpha(hex, a) {
  const v = parseInt(hex.slice(1), 16)
  return `rgba(${(v >> 16) & 255}, ${(v >> 8) & 255}, ${v & 255}, ${Math.max(0, Math.min(1, a)).toFixed(3)})`
}
