// The Brain as a living neural network, in 3D (WebGL, three.js vendored in web/vendor).
//
// Each memory is a neuron: a cell body lit in its topic's colour (like fluorescent microscopy),
// with branching dendrites. Related memories are joined by thin axons, and signals (action
// potentials) travel along them. The camera focuses on what you look at: everything nearer or
// further than that is softened, as with a real lens. The scene sits in deep space with faint
// nebula dust, so the glass panels of the page have something real to sit over.
//
// It offers the same calls as the flat map (map.js), which stays as the fallback when WebGL is
// missing. Across and up are meaning, as on the flat map; depth is time, the newest in front.
// "Flat" lays every neuron on one plane and faces it, which is the classic meaning map.
//
// With reduced motion nothing drifts, turns or travels: the scene is drawn when something
// changes, focus and camera moves happen at once, and signals show as a brief glow.

import * as THREE from './vendor/three-r182/three.module.min.js'
import { EffectComposer } from './vendor/three-r182/postprocessing/EffectComposer.js'
import { RenderPass } from './vendor/three-r182/postprocessing/RenderPass.js'
import { UnrealBloomPass } from './vendor/three-r182/postprocessing/UnrealBloomPass.js'
import { OutputPass } from './vendor/three-r182/postprocessing/OutputPass.js'

const R = 10                 // half the width of the network, in world units
const FOV = 38
const HIT = 16               // px: how close the pointer must be to pick a neuron
const MAX_PULSES = 90
const TRAIL = 5              // points per pulse: the head and its fading tail
const MAX_RINGS = 16
const MAX_SPARKS = 360
const SAMPLES = 24           // points along each axon
const BUSY = '#b9adff'

/** True when this browser can draw the 3D network. */
export function webglOk() {
  try {
    const c = document.createElement('canvas')
    return !!c.getContext('webgl2')
  } catch { return false }
}

// One small seeded random generator per neuron, so its shape is the same on every visit.
function rng(seed) {
  let s = (seed * 2654435761) % 2147483647 || 1
  return () => ((s = (s * 16807) % 2147483647) / 2147483647)
}
const ease = (k) => 1 - Math.pow(1 - Math.min(1, Math.max(0, k)), 3)
const easeInOut = (k) => (k < 0.5 ? 4 * k * k * k : 1 - Math.pow(-2 * k + 2, 3) / 2)

// --- Shaders --------------------------------------------------------------------------------
// Depth of field: "coc" (circle of confusion) is 0 at the focus distance and grows to 1 away
// from it. Out-of-focus cells grow wider and fainter and lose their sharp nucleus.

const DOF = /* glsl */`
  uniform float uFocus;
  uniform float uAperture;
  uniform float uDim;
  float cocAt(vec4 mv) { return clamp(abs(-mv.z - uFocus) * uAperture, 0.0, 1.0); }
`

const somaVert = /* glsl */`
  ${DOF}
  uniform float uScale;
  attribute vec3 color;
  attribute float size;
  attribute float alpha;
  attribute float glow;
  varying vec3 vColor;
  varying float vAlpha;
  varying float vCoc;
  varying float vGlow;
  void main() {
    vec4 mv = modelViewMatrix * vec4(position, 1.0);
    float coc = cocAt(mv);
    gl_PointSize = size * uScale / -mv.z * (1.0 + coc * 2.2) * (1.0 + glow * 0.35);
    gl_Position = projectionMatrix * mv;
    vColor = color; vAlpha = alpha * mix(1.0, 0.4, coc); vCoc = coc; vGlow = glow;
  }`
const somaFrag = /* glsl */`
  uniform float uDim;
  varying vec3 vColor;
  varying float vAlpha;
  varying float vCoc;
  varying float vGlow;
  void main() {
    float d = length(gl_PointCoord - 0.5) * 2.0;
    if (d > 1.0) discard;
    float sharp = 1.0 - vCoc;
    float nucleus = smoothstep(0.2 + vCoc * 0.25, 0.0, d) * (0.6 + sharp * 0.9);
    float body = smoothstep(0.46, 0.18, d) * 0.55 * mix(0.6, 1.0, uDim);
    float membrane = smoothstep(0.5, 0.43, d) * smoothstep(0.33, 0.43, d) * 0.7 * sharp;
    float halo = exp(-d * d * 5.0) * 0.45 * uDim;
    vec3 c = vColor * (body + membrane + halo) + mix(vColor, vec3(1.0), 0.65) * nucleus;
    c *= mix(0.72, 1.0, uDim) * (1.0 + vGlow * 1.6);
    float a = vAlpha * clamp(body + membrane + halo + nucleus, 0.0, 1.0);
    gl_FragColor = vec4(c * vAlpha, a);
  }`

const lineVert = /* glsl */`
  ${DOF}
  attribute vec3 color;
  attribute float alpha;
  varying vec3 vColor;
  varying float vAlpha;
  void main() {
    vec4 mv = modelViewMatrix * vec4(position, 1.0);
    gl_Position = projectionMatrix * mv;
    vColor = color; vAlpha = alpha * mix(1.0, 0.25, cocAt(mv)) * mix(0.45, 1.0, uDim);
  }`
const lineFrag = /* glsl */`
  varying vec3 vColor;
  varying float vAlpha;
  void main() { gl_FragColor = vec4(vColor * vAlpha, vAlpha); }`

const sparkVert = /* glsl */`
  ${DOF}
  uniform float uScale;
  attribute vec3 color;
  attribute float size;
  attribute float alpha;
  varying vec3 vColor;
  varying float vAlpha;
  void main() {
    vec4 mv = modelViewMatrix * vec4(position, 1.0);
    float coc = cocAt(mv);
    gl_PointSize = clamp(size * uScale / -mv.z * (1.0 + coc * 1.5), 0.0, 96.0);
    gl_Position = projectionMatrix * mv;
    vColor = color; vAlpha = alpha * mix(1.0, 0.45, coc);
  }`
const sparkFrag = /* glsl */`
  varying vec3 vColor;
  varying float vAlpha;
  void main() {
    float d = length(gl_PointCoord - 0.5) * 2.0;
    float a = exp(-d * d * 6.0) * vAlpha;
    gl_FragColor = vec4(mix(vColor, vec3(1.0), 0.35) * a * 1.8, a);
  }`

const ringVert = /* glsl */`
  uniform float uScale;
  attribute vec3 color;
  attribute float size;
  attribute float prog;
  varying vec3 vColor;
  varying float vProg;
  void main() {
    vec4 mv = modelViewMatrix * vec4(position, 1.0);
    gl_PointSize = size * uScale / -mv.z;
    gl_Position = projectionMatrix * mv;
    vColor = color; vProg = prog;
  }`
const ringFrag = /* glsl */`
  varying vec3 vColor;
  varying float vProg;
  void main() {
    if (vProg <= 0.0 || vProg >= 1.0) discard;
    float d = length(gl_PointCoord - 0.5) * 2.0;
    float r = 0.15 + vProg * 0.82;
    float ring = smoothstep(0.05, 0.0, abs(d - r)) * (1.0 - vProg);
    gl_FragColor = vec4(vColor * ring * 1.4, ring);
  }`

const starVert = /* glsl */`
  uniform float uTime;
  uniform float uPx;
  attribute float size;
  attribute float spike;
  attribute float phase;
  attribute vec3 color;
  varying float vSpike;
  varying float vTw;
  varying vec3 vColor;
  void main() {
    vec4 mv = modelViewMatrix * vec4(position, 1.0);
    gl_PointSize = size * uPx;
    gl_Position = projectionMatrix * mv;
    vSpike = spike; vColor = color;
    vTw = 0.8 + 0.2 * sin(uTime * 0.0009 * (0.6 + phase) + phase * 40.0);
  }`
const starFrag = /* glsl */`
  varying float vSpike;
  varying float vTw;
  varying vec3 vColor;
  void main() {
    vec2 p = gl_PointCoord - 0.5;
    float core = exp(-dot(p, p) * (vSpike > 0.0 ? 160.0 : 60.0));
    float spikes = (exp(-abs(p.x) * 90.0) * exp(-abs(p.y) * 7.0) + exp(-abs(p.y) * 90.0) * exp(-abs(p.x) * 7.0)) * vSpike;
    float a = (core + spikes * 0.7) * vTw;
    gl_FragColor = vec4(vColor * a, a);
  }`

// Nebula: a large inside-out sphere painted with soft noise, far too dim to bloom.
const nebulaVert = /* glsl */`
  varying vec3 vDir;
  void main() { vDir = normalize(position); gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0); }`
const nebulaFrag = /* glsl */`
  varying vec3 vDir;
  float hash(vec3 p) { p = fract(p * 0.3183099 + 0.1); p *= 17.0; return fract(p.x * p.y * p.z * (p.x + p.y + p.z)); }
  float noise(vec3 x) {
    vec3 i = floor(x); vec3 f = fract(x); f = f * f * (3.0 - 2.0 * f);
    return mix(mix(mix(hash(i), hash(i + vec3(1,0,0)), f.x), mix(hash(i + vec3(0,1,0)), hash(i + vec3(1,1,0)), f.x), f.y),
               mix(mix(hash(i + vec3(0,0,1)), hash(i + vec3(1,0,1)), f.x), mix(hash(i + vec3(0,1,1)), hash(i + vec3(1,1,1)), f.x), f.y), f.z);
  }
  float fbm(vec3 p) { float v = 0.0, a = 0.5; for (int i = 0; i < 5; i++) { v += a * noise(p); p *= 2.03; a *= 0.5; } return v; }
  void main() {
    vec3 d = normalize(vDir);
    float n1 = fbm(d * 2.2 + vec3(1.7, 0.0, 3.1));
    float n2 = fbm(d * 4.1 + vec3(-2.0, 5.0, 0.4));
    float band = exp(-pow(d.y * 2.2 + 0.35 * sin(d.x * 2.5), 2.0));
    vec3 c = vec3(0.004, 0.005, 0.012);
    c += vec3(0.055, 0.030, 0.120) * smoothstep(0.42, 0.85, n1) * (0.45 + band);
    c += vec3(0.010, 0.060, 0.075) * smoothstep(0.50, 0.90, n2) * band;
    c += vec3(0.070, 0.020, 0.040) * smoothstep(0.62, 0.95, n1 * n2 * 1.6) * band;
    gl_FragColor = vec4(c, 1.0);
  }`

// --- The network ----------------------------------------------------------------------------

export function createNeural(canvas, { onHover, onSelect, reducedMotion, onEvent = () => {}, insets = null }) {
  const phone = matchMedia('(max-width: 860px), (pointer: coarse)').matches
  const renderer = new THREE.WebGLRenderer({ canvas, antialias: false, powerPreference: 'high-performance', alpha: false })
  renderer.toneMapping = THREE.ACESFilmicToneMapping
  renderer.toneMappingExposure = 1.05
  renderer.setClearColor(0x020308, 1)
  const scene = new THREE.Scene()
  const camera = new THREE.PerspectiveCamera(FOV, 1, 0.1, 2000)
  const composer = new EffectComposer(renderer)
  composer.addPass(new RenderPass(scene, camera))
  const bloom = new UnrealBloomPass(new THREE.Vector2(256, 256), phone ? 0.75 : 0.95, 0.55, 0.12)
  composer.addPass(bloom)
  composer.addPass(new OutputPass())

  const uniforms = {
    uFocus: { value: 26 },
    uAperture: { value: 0.07 },
    uDim: { value: 1 },
    uScale: { value: 400 },
    uTime: { value: 0 },
    uPx: { value: 1 },
  }
  const shader = (vertexShader, fragmentShader, extra = {}) => new THREE.ShaderMaterial({
    uniforms, vertexShader, fragmentShader, transparent: true, depthWrite: false,
    blending: THREE.AdditiveBlending, ...extra,
  })

  // Space: nebula, stars with diffraction spikes, and near dust that drifts past the lens.
  const nebula = new THREE.Mesh(new THREE.SphereGeometry(900, 48, 24), new THREE.ShaderMaterial({
    vertexShader: nebulaVert, fragmentShader: nebulaFrag, side: THREE.BackSide, depthWrite: false,
  }))
  scene.add(nebula)
  scene.add(makeStars(phone ? 900 : 1800))
  const dust = makeDust(phone ? 160 : 320)
  scene.add(dust)

  // Neurons, dendrites, axons, signals, rings and sparks.
  const somaGeo = new THREE.BufferGeometry()
  const somas = new THREE.Points(somaGeo, shader(somaVert, somaFrag))
  const dendGeo = new THREE.BufferGeometry()
  const dendrites = new THREE.LineSegments(dendGeo, shader(lineVert, lineFrag))
  const axonGeo = new THREE.BufferGeometry()
  const axons = new THREE.LineSegments(axonGeo, shader(lineVert, lineFrag))
  const pulseGeo = pool(MAX_PULSES * TRAIL, ['position', 3], ['color', 3], ['size', 1], ['alpha', 1])
  const pulsePts = new THREE.Points(pulseGeo, shader(sparkVert, sparkFrag))
  const sparkGeo = pool(MAX_SPARKS, ['position', 3], ['color', 3], ['size', 1], ['alpha', 1])
  const sparkPts = new THREE.Points(sparkGeo, shader(sparkVert, sparkFrag))
  const ringGeo = pool(MAX_RINGS, ['position', 3], ['color', 3], ['size', 1], ['prog', 1])
  const ringPts = new THREE.Points(ringGeo, shader(ringVert, ringFrag))
  for (const o of [axons, dendrites, somas, pulsePts, sparkPts, ringPts]) { o.frustumCulled = false; scene.add(o) }
  dendrites.renderOrder = 1; axons.renderOrder = 2; somas.renderOrder = 3; pulsePts.renderOrder = 4

  // Floating topic names, as HTML over the canvas (text stays crisp and readable).
  const labelLayer = document.createElement('div')
  labelLayer.className = 'nlabels'
  labelLayer.setAttribute('aria-hidden', 'true')
  canvas.after(labelLayer)
  let labels = []

  // State
  let nodes = []
  let byId = new Map()
  let links = []                    // { a, b, s, pts: Float32Array, base, start }
  let linksOf = new Map()           // id -> [link]
  let pulses = []
  let rings = []
  let sparks = []
  let hover = null, selected = null, peekN = null
  let matches = null, topic = null
  let sweep = null                  // { t0, origin: Vector3 }
  let busy = false
  let galaxy = true
  let flatK = 0                     // 0 = 3D, 1 = flat (eased)
  let w = 1, h = 1, dpr = 1
  let raf = 0, last = 0, dirty = true, nextPulse = 0
  let geomDirty = true              // node positions moved: rewrite dendrites and axons
  let idleSince = performance.now()
  let touched = false               // the visitor has moved the camera: keep their distance

  // Camera: orbit around a target. cam is now, goal is where a glide is heading.
  const cam = { yaw: 0.42, pitch: 0.16, dist: 31, tx: 0, ty: 0, tz: 0 }
  const HOME = { ...cam }
  let goal = null                   // { from, to, t0, dur }
  const vel = { yaw: 0, pitch: 0 }
  let focusTarget = 31

  function applyCamera(c = cam) {
    const cp = Math.cos(c.pitch), sp = Math.sin(c.pitch)
    camera.position.set(c.tx + c.dist * cp * Math.sin(c.yaw), c.ty + c.dist * sp, c.tz + c.dist * cp * Math.cos(c.yaw))
    camera.lookAt(c.tx, c.ty, c.tz)
    camera.updateMatrixWorld()
  }

  function glide(to, dur = 1100) {
    const target = { ...cam, ...to }
    if (reducedMotion) { Object.assign(cam, target); goal = null; dirty = true; return }
    goal = { from: { ...cam }, to: target, t0: performance.now(), dur }
    schedule()
  }

  function resize() {
    const rect = canvas.getBoundingClientRect()
    w = Math.max(1, rect.width); h = Math.max(1, rect.height)
    dpr = Math.min(window.devicePixelRatio || 1, phone ? 1.5 : 1.75)
    renderer.setPixelRatio(dpr)
    renderer.setSize(w, h, false)
    composer.setPixelRatio(dpr)
    composer.setSize(w, h)
    camera.aspect = w / h
    // The glass panels cover the sides, so the network is centred in the space between them
    // and sized to fit it.
    const ins = insets?.() ?? { left: 0, right: 0, top: 0, bottom: 0 }
    const freeW = Math.max(160, w - ins.left - ins.right), freeH = Math.max(160, h - ins.top - ins.bottom)
    camera.setViewOffset(w, h, w / 2 - (ins.left + freeW / 2), h / 2 - (ins.top + freeH / 2), w, h)
    camera.updateProjectionMatrix()
    const tanV = Math.tan((FOV * Math.PI) / 360)
    HOME.dist = (h * Math.max(23 / freeW, 17 / freeH)) / 2 / tanV
    if (!touched && !goal) cam.dist = HOME.dist
    // Point sizes are given in world units; this turns them into pixels at distance 1.
    uniforms.uScale.value = (h * dpr) / (2 * Math.tan((FOV * Math.PI) / 360))
    uniforms.uPx.value = dpr
    dirty = true
    schedule()
  }
  new ResizeObserver(resize).observe(canvas)

  // --- Building the network -----------------------------------------------------------------

  function homeOfNode(n) {
    const depth = (n.rank - 0.5) * R * 1.15 + n.jz
    return new THREE.Vector3(n.ux * R, -n.uy * R * 0.68, depth * (1 - flatK))
  }

  /** Branching dendrites for one neuron, as segment pairs relative to its centre. */
  function growDendrites(n) {
    const rnd = rng(n.id + 11)
    const segs = []
    const branch = (from, dir, len, depth) => {
      let p = from.clone()
      const steps = 3 + Math.floor(rnd() * 3)
      for (let i = 0; i < steps; i++) {
        dir.add(new THREE.Vector3(rnd() - 0.5, rnd() - 0.5, rnd() - 0.5).multiplyScalar(0.7)).normalize()
        const q = p.clone().addScaledVector(dir, len * (0.7 + rnd() * 0.6))
        segs.push([p, q, (depth + i / steps) / 3])
        if (depth < 2 && rnd() < 0.35) branch(q, dir.clone(), len * 0.7, depth + 1)
        p = q
        len *= 0.82
      }
    }
    const arms = 4 + Math.floor(rnd() * 4)
    for (let i = 0; i < arms; i++) {
      const dir = new THREE.Vector3(rnd() - 0.5, rnd() - 0.5, rnd() - 0.5).normalize()
      branch(dir.clone().multiplyScalar(0.12), dir, 0.34 + n.size * 0.12, 0)
    }
    return segs
  }

  function setData(memories, linkList, colorOf, { bornId = null, bornDelay = 0 } = {}) {
    const first = nodes.length === 0
    const old = byId
    const now = performance.now()
    const times = memories.map((m) => Date.parse(m.created_at ?? '') || 0)
    const sorted = [...times].sort((a, b) => a - b)
    // Light adds up: tuned for ~36 memories, a big Brain is dimmed so the middle doesn't wash out.
    const dens = Math.min(1, Math.max(0.34, Math.sqrt(36 / Math.max(1, memories.length))))
    uniforms.uDim.value = dens
    bloom.strength = (phone ? 0.75 : 0.95) * (0.5 + 0.5 * dens)
    bloom.threshold = 0.12 + (1 - dens) * 0.3
    renderer.toneMappingExposure = 0.88 + 0.17 * dens
    nodes = memories.map((m, i) => {
      const prev = old.get(m.id)
      const n = prev ?? { id: m.id, p: new THREE.Vector3(), born: 0, gone: 0, flare: 0, vis: 1, shown: 1 }
      n.ux = m.x; n.uy = m.y
      n.cat = m.category
      n.hex = colorOf(m.category)
      n.color = new THREE.Color(n.hex)
      n.size = (0.55 + Math.min(0.35, m.content.length / 500)) * (0.76 + 0.24 * dens)
      n.rank = memories.length > 1 ? sorted.indexOf(times[i]) / (memories.length - 1) : 0.5
      n.jz = (((m.id * 7919) % 100) / 100 - 0.5) * 1.2
      n.home = homeOfNode(n)
      if (!prev) {
        n.dend = growDendrites(n)
        if (first) { n.p.set(0, 0, 0); n.from = n.p.clone(); n.t0 = now + 80 + ((m.id * 37) % 700); n.dur = 1400 }
        else { n.p.copy(n.home); n.from = null }
        if (m.id === bornId || (!first && bornId === null)) { n.born = now + (m.id === bornId ? bornDelay : 0) }
      } else if (!prev.home || prev.p.distanceTo(n.home) > 0.01) {
        n.from = n.p.clone(); n.t0 = now; n.dur = 900
      }
      if (reducedMotion) { n.p.copy(n.home); n.from = null }
      return n
    })
    byId = new Map(nodes.map((n) => [n.id, n]))
    links = []
    linksOf = new Map()
    for (const [ia, ib, s] of linkList) {
      const a = byId.get(ia), b = byId.get(ib)
      if (!a || !b) continue
      const l = { a, b, s, pts: new Float32Array(SAMPLES * 3), bend: ((ia * 31 + ib * 17) % 100) / 100 - 0.5 }
      links.push(l)
      for (const n of [a, b]) { if (!linksOf.has(n.id)) linksOf.set(n.id, []); linksOf.get(n.id).push(l) }
    }
    if (bornId !== null && byId.get(bornId)) { const n = byId.get(bornId); setTimeout(() => { burst(n); onEvent('born', { cat: n.cat, x: screenOf(n.p).x / w }) }, bornDelay) }
    buildBuffers()
    buildLabels()
    pulses = pulses.filter((p) => byId.has(p.l.a.id) && byId.has(p.l.b.id))
    geomDirty = true
    dirty = true
    schedule()
  }

  function buildBuffers() {
    const N = nodes.length
    somaGeo.setAttribute('position', new THREE.BufferAttribute(new Float32Array(N * 3), 3))
    somaGeo.setAttribute('color', new THREE.BufferAttribute(new Float32Array(N * 3), 3))
    somaGeo.setAttribute('size', new THREE.BufferAttribute(new Float32Array(N), 1))
    somaGeo.setAttribute('alpha', new THREE.BufferAttribute(new Float32Array(N), 1))
    somaGeo.setAttribute('glow', new THREE.BufferAttribute(new Float32Array(N), 1))
    let segCount = 0
    for (const n of nodes) { n.dStart = segCount; segCount += n.dend.length }
    dendGeo.setAttribute('position', new THREE.BufferAttribute(new Float32Array(segCount * 6), 3))
    dendGeo.setAttribute('color', new THREE.BufferAttribute(new Float32Array(segCount * 6), 3))
    dendGeo.setAttribute('alpha', new THREE.BufferAttribute(new Float32Array(segCount * 2), 1))
    for (const n of nodes) {
      const col = dendGeo.attributes.color.array
      for (let i = 0; i < n.dend.length * 2; i++) col.set([n.color.r, n.color.g, n.color.b], (n.dStart * 2 + i) * 3)
      n.shown = -1   // force an alpha write
    }
    dendGeo.attributes.color.needsUpdate = true
    const L = links.length
    axonGeo.setAttribute('position', new THREE.BufferAttribute(new Float32Array(L * (SAMPLES - 1) * 6), 3))
    axonGeo.setAttribute('color', new THREE.BufferAttribute(new Float32Array(L * (SAMPLES - 1) * 6), 3))
    axonGeo.setAttribute('alpha', new THREE.BufferAttribute(new Float32Array(L * (SAMPLES - 1) * 2), 1))
    const col = axonGeo.attributes.color.array
    links.forEach((l, li) => {
      l.start = li * (SAMPLES - 1) * 2
      l.shown = -1
      for (let i = 0; i < SAMPLES - 1; i++) {
        for (const [j, k] of [[0, i / (SAMPLES - 1)], [1, (i + 1) / (SAMPLES - 1)]]) {
          const c = l.a.color.clone().lerp(l.b.color, k)
          col.set([c.r, c.g, c.b], (l.start + i * 2 + j) * 3)
        }
      }
    })
    axonGeo.attributes.color.needsUpdate = true
  }

  function buildLabels() {
    const groups = new Map()
    for (const n of nodes) {
      if (!groups.has(n.cat)) groups.set(n.cat, [])
      groups.get(n.cat).push(n)
    }
    labelLayer.replaceChildren()
    labels = [...groups].filter(([, ns]) => ns.length >= 2).map(([cat, ns]) => {
      const el = document.createElement('span')
      el.className = 'nlabel'
      el.textContent = cat
      el.style.setProperty('--c', ns[0].hex)
      labelLayer.append(el)
      return { cat, ns, el }
    })
  }

  // --- Per-frame updates --------------------------------------------------------------------

  function curve(l) {
    const a = l.a.p, b = l.b.p
    const mid = a.clone().add(b).multiplyScalar(0.5)
    const d = b.clone().sub(a)
    const len = d.length()
    const perp = new THREE.Vector3(-d.y, d.x, d.z * 0.3).normalize().multiplyScalar(len * 0.22 * l.bend)
    const c = mid.add(perp).add(new THREE.Vector3(0, 0, len * 0.08 * l.bend))
    for (let i = 0; i < SAMPLES; i++) {
      const t = i / (SAMPLES - 1), u = 1 - t
      l.pts[i * 3] = u * u * a.x + 2 * u * t * c.x + t * t * b.x
      l.pts[i * 3 + 1] = u * u * a.y + 2 * u * t * c.y + t * t * b.y
      l.pts[i * 3 + 2] = u * u * a.z + 2 * u * t * c.z + t * t * b.z
    }
  }

  function along(l, k, out) {
    const f = Math.min(SAMPLES - 1.0001, Math.max(0, k * (SAMPLES - 1)))
    const i = Math.floor(f), t = f - i
    out.set(
      l.pts[i * 3] + (l.pts[i * 3 + 3] - l.pts[i * 3]) * t,
      l.pts[i * 3 + 1] + (l.pts[i * 3 + 4] - l.pts[i * 3 + 1]) * t,
      l.pts[i * 3 + 2] + (l.pts[i * 3 + 5] - l.pts[i * 3 + 2]) * t,
    )
    return out
  }

  function writeGeometry() {
    const dp = dendGeo.attributes.position?.array
    if (dp) for (const n of nodes) {
      const s = n.grow ?? 1
      n.dend.forEach(([p, q], i) => {
        const o = (n.dStart + i) * 6
        dp[o] = n.p.x + p.x * s; dp[o + 1] = n.p.y + p.y * s; dp[o + 2] = n.p.z + p.z * s
        dp[o + 3] = n.p.x + q.x * s; dp[o + 4] = n.p.y + q.y * s; dp[o + 5] = n.p.z + q.z * s
      })
    }
    if (dp) dendGeo.attributes.position.needsUpdate = true
    const ap = axonGeo.attributes.position?.array
    if (ap) for (const l of links) {
      curve(l)
      for (let i = 0; i < SAMPLES - 1; i++) {
        const o = (l.start + i * 2) * 3
        ap.set(l.pts.subarray(i * 3, i * 3 + 6), o)
      }
    }
    if (ap) axonGeo.attributes.position.needsUpdate = true
  }

  /** How visible each neuron is (search and topic dimming), eased. Returns true while moving. */
  function updateVisibility(now, dt) {
    let moving = false
    const origin = sweep?.origin
    const radius = sweep ? (now - sweep.t0) * 0.03 : Infinity
    for (const n of nodes) {
      let want = 1
      if (matches) {
        const sc = matches.get(n.id)
        want = sc === undefined ? 0.2 : 0.55 + 0.45 * Math.min(1, Math.max(0, (sc - 0.2) / 0.6))
        if (origin && n.p.distanceTo(origin) > radius) want = Math.min(want, n.vis)   // the sweep hasn't reached it
      } else if (topic !== null) want = n.cat === topic ? 1 : 0.18
      if (n.gone) want = 0
      const k = reducedMotion ? 1 : 1 - Math.exp(-dt / 140)
      n.vis += (want - n.vis) * k
      if (Math.abs(want - n.vis) > 0.004) moving = true
      else n.vis = want
    }
    if (sweep && now - sweep.t0 > 1800) sweep = null
    return moving || !!sweep
  }

  function writeNeurons(now) {
    const pos = somaGeo.attributes.position?.array
    if (!pos) return
    const col = somaGeo.attributes.color.array, size = somaGeo.attributes.size.array
    const alpha = somaGeo.attributes.alpha.array, glowA = somaGeo.attributes.glow.array
    const da = dendGeo.attributes.alpha.array
    let dendChanged = false
    const focusN = hover ?? peekN
    nodes.forEach((n, i) => {
      pos[i * 3] = n.p.x; pos[i * 3 + 1] = n.p.y; pos[i * 3 + 2] = n.p.z
      const c = busy && !reducedMotion ? n.color.clone().lerp(new THREE.Color(BUSY), 0.25) : n.color
      col[i * 3] = c.r; col[i * 3 + 1] = c.g; col[i * 3 + 2] = c.b
      const born = n.born ? Math.min(1, (now - n.born) / 900) : 1
      n.grow = n.born && now >= n.born ? ease(born) : (n.born ? 0.001 : 1)
      const flare = n.flare ? Math.max(0, 1 - (now - n.flare) / 900) : 0
      const g = Math.max(n === selected ? 1 : 0, n === focusN ? 0.75 : 0, flare)
      glowA[i] = g
      size[i] = n.size * n.grow * (1 + (n.gone ? (now - n.gone) / 300 : 0))
      alpha[i] = n.vis * (n.gone ? Math.max(0, 1 - (now - n.gone) / 400) : 1) * Math.min(1, n.grow * 1.5)
      const shown = alpha[i] * (0.5 + g * 0.45)
      if (Math.abs(shown - n.shown) > 0.01) {
        n.shown = shown
        dendChanged = true
        n.dend.forEach(([, , depth], j) => {
          const base = shown * (1 - depth * 0.7)
          da[(n.dStart + j) * 2] = base
          da[(n.dStart + j) * 2 + 1] = base * 0.75
        })
      }
    })
    for (const a of ['position', 'color', 'size', 'alpha', 'glow']) somaGeo.attributes[a].needsUpdate = true
    if (dendChanged) dendGeo.attributes.alpha.needsUpdate = true

    const aa = axonGeo.attributes.alpha?.array
    if (!aa) return
    let axChanged = false
    for (const l of links) {
      const lit = l.a === selected || l.b === selected || l.a === focusN || l.b === focusN
      const v = Math.min(l.a.vis, l.b.vis) * Math.min(l.a.grow ?? 1, l.b.grow ?? 1)
      const shown = v * (0.1 + l.s * 0.22 + (lit ? 0.45 : 0))
      if (Math.abs(shown - l.shown) < 0.008) continue
      l.shown = shown
      axChanged = true
      for (let i = 0; i < (SAMPLES - 1) * 2; i++) {
        const k = i / ((SAMPLES - 1) * 2)
        aa[l.start + i] = shown * (0.55 + 0.45 * Math.sin(k * Math.PI))
      }
    }
    if (axChanged) axonGeo.attributes.alpha.needsUpdate = true
  }

  const tmp = new THREE.Vector3()
  function writePulses(now) {
    const pos = pulseGeo.attributes.position.array, col = pulseGeo.attributes.color.array
    const size = pulseGeo.attributes.size.array, alpha = pulseGeo.attributes.alpha.array
    const keep = [], landed = []
    for (const p of pulses) ((now - p.t0) / p.dur >= 1 ? landed : keep).push(p)
    pulses = keep.slice(-MAX_PULSES)
    // Arrivals may set off further signals, so they're handled after the list is replaced.
    for (const p of landed) {
      const dst = p.flip ? p.l.a : p.l.b
      dst.flare = now
      onEvent('land', { cat: dst.cat, x: screenOf(dst.p).x / w })
      if (p.hops > 0) fire(dst, p.hops - 1, p.src, now)
      p.onDone?.()
    }
    if (pulses.length > MAX_PULSES) pulses = pulses.slice(-MAX_PULSES)
    alpha.fill(0)
    pulses.forEach((p, pi) => {
      const k = (now - p.t0) / p.dur
      if (k < 0) return
      const vis = Math.min(p.l.a.vis, p.l.b.vis)
      for (let j = 0; j < TRAIL; j++) {
        const kk = easeInOut(Math.max(0, k - j * 0.035))
        along(p.l, p.flip ? 1 - kk : kk, tmp)
        const o = pi * TRAIL + j
        pos.set([tmp.x, tmp.y, tmp.z], o * 3)
        col.set([p.color.r, p.color.g, p.color.b], o * 3)
        size[o] = (j === 0 ? 0.5 : 0.36 - j * 0.05)
        alpha[o] = (j === 0 ? 1 : 0.55 - j * 0.1) * Math.max(0.25, vis) * Math.sin(Math.min(1, k * 1.15) * Math.PI) ** 0.4
      }
    })
    for (const a of ['position', 'color', 'size', 'alpha']) pulseGeo.attributes[a].needsUpdate = true
  }

  function writeEffects(now, dt) {
    // Rings
    const rp = ringGeo.attributes.position.array, rc = ringGeo.attributes.color.array
    const rs = ringGeo.attributes.size.array, rg = ringGeo.attributes.prog.array
    rings = rings.filter((r) => now - r.t0 < r.dur).slice(-MAX_RINGS)
    rg.fill(0)
    rings.forEach((r, i) => {
      rp.set([r.n.p.x, r.n.p.y, r.n.p.z], i * 3)
      rc.set([r.color.r, r.color.g, r.color.b], i * 3)
      rs[i] = r.size
      rg[i] = Math.max(0.001, (now - r.t0) / r.dur)
    })
    for (const a of ['position', 'color', 'size', 'prog']) ringGeo.attributes[a].needsUpdate = true
    // Sparks
    const sp = sparkGeo.attributes.position.array, sc = sparkGeo.attributes.color.array
    const ss = sparkGeo.attributes.size.array, sa = sparkGeo.attributes.alpha.array
    sparks = sparks.filter((s) => now - s.t0 < s.dur).slice(-MAX_SPARKS)
    sa.fill(0)
    sparks.forEach((s, i) => {
      const k = (now - s.t0) / s.dur
      if (k < 0) return
      s.pos.addScaledVector(s.v, dt / 1000 * (1 - k))
      sp.set([s.pos.x, s.pos.y, s.pos.z], i * 3)
      sc.set([s.color.r, s.color.g, s.color.b], i * 3)
      ss[i] = s.size
      sa[i] = (1 - k) * (1 - k)
    })
    for (const a of ['position', 'color', 'size', 'alpha']) sparkGeo.attributes[a].needsUpdate = true
  }

  function updateLabels() {
    const placed = []
    for (const lb of labels) {
      let x = 0, y = 0, z = 0
      for (const n of lb.ns) { x += n.p.x; y += n.p.y; z += n.p.z }
      const c = tmp.set(x / lb.ns.length, y / lb.ns.length + 1.3, z / lb.ns.length)
      const s = screenOf(c)
      const vis = Math.max(...lb.ns.map((n) => n.vis))
      const depth = c.clone().applyMatrix4(camera.matrixWorldInverse).z
      const coc = Math.min(1, Math.abs(-depth - uniforms.uFocus.value) * uniforms.uAperture.value)
      const behind = s.z > 1
      if (!lb.w && lb.el.offsetWidth) { lb.w = lb.el.offsetWidth; lb.h = lb.el.offsetHeight }
      const lw = (lb.w || 90) + 10, lh = (lb.h || 28) + 4
      let ly = s.y
      const free = (y) => !placed.some((q) => Math.abs(q.x - s.x) < (q.w + lw) / 2 && Math.abs(q.y - y) < lh)
      for (let k = 0; k < 24; k++) {
        const y = s.y + (k % 2 ? 1 : -1) * Math.ceil(k / 2) * lh
        if (free(y)) { ly = y; break }
      }
      placed.push({ x: s.x, y: ly, w: lw })
      lb.el.style.transform = `translate(${s.x.toFixed(1)}px, ${ly.toFixed(1)}px) translate(-50%, -50%)`
      lb.el.style.opacity = behind ? '0' : String((0.25 + 0.75 * (1 - coc)) * Math.max(0, vis * 1.1 - 0.1))
      lb.el.style.filter = coc > 0.35 && !reducedMotion ? `blur(${(coc * 2.5).toFixed(1)}px)` : ''
    }
  }

  /** World point -> canvas pixels (z > 1 means behind the camera). */
  function screenOf(v, cameraOverride) {
    const c = cameraOverride ?? camera
    const p = v.clone().project(c)
    return { x: (p.x * 0.5 + 0.5) * w, y: (-p.y * 0.5 + 0.5) * h, z: p.z }
  }

  // --- Signals ------------------------------------------------------------------------------

  /** A neuron fires: signals leave along its axons, and may carry on `hops` more steps. */
  function fire(n, hops = 0, from = null, t = performance.now()) {
    if (!n || n.gone) return
    const ls = (linksOf.get(n.id) ?? []).filter((l) => l.a !== from && l.b !== from)
    if (reducedMotion) {
      n.flare = t
      for (const l of ls.slice(0, 3)) (l.a === n ? l.b : l.a).flare = t + 60
      dirty = true
      return
    }
    const picked = hops > 0 ? ls.sort((a, b) => b.s - a.s).slice(0, 3) : ls.slice(0, 4)
    picked.forEach((l, i) => {
      const flip = l.b === n
      pulses.push({ l, flip, t0: t + i * 70, dur: 650 + (1 - l.s) * 500, color: busy ? new THREE.Color(BUSY) : n.color, hops, src: n })
    })
    schedule()
  }

  function burst(n) {
    if (!n) return
    const t = performance.now()
    n.flare = t
    rings.push({ n, t0: t, dur: 1100, size: 3.2, color: n.color })
    if (reducedMotion) { dirty = true; return }
    const r = rng(n.id + Math.floor(t))
    for (let i = 0; i < 26; i++) {
      const v = new THREE.Vector3(r() - 0.5, r() - 0.5, r() - 0.5).normalize().multiplyScalar(1.5 + r() * 2.5)
      sparks.push({ pos: n.p.clone(), v, t0: t + r() * 120, dur: 900 + r() * 500, size: 0.12 + r() * 0.12, color: n.color })
    }
    schedule()
  }

  function vanish(id) {
    const n = byId.get(id)
    if (!n || n.gone) return
    const t = performance.now()
    n.gone = t
    onEvent('vanish', { cat: n.cat, x: screenOf(n.p).x / w })
    if (hover === n) { hover = null; onHover(null) }
    if (!reducedMotion) {
      const r = rng(n.id * 3)
      for (let i = 0; i < 40; i++) {
        const v = new THREE.Vector3(r() - 0.5, r() - 0.5, r() - 0.5).normalize().multiplyScalar(0.8 + r() * 3)
        sparks.push({ pos: n.p.clone(), v, t0: t, dur: 700 + r() * 700, size: 0.1 + r() * 0.15, color: n.color })
      }
    }
    dirty = true
    schedule()
  }

  // --- Interaction --------------------------------------------------------------------------

  function pick(x, y) {
    let best = null, bd = Infinity
    for (const n of nodes) {
      if (n.gone || n.vis < 0.3) continue
      const s = screenOf(n.p)
      if (s.z > 1) continue
      const d = Math.hypot(s.x - x, s.y - y) - (1 - s.z) * 30   // a slight preference for the front
      if (Math.hypot(s.x - x, s.y - y) < HIT && d < bd) { bd = d; best = n }
    }
    return best
  }

  const pointers = new Map()
  let drag = null
  let pinch = null
  canvas.addEventListener('pointerdown', (e) => {
    canvas.setPointerCapture(e.pointerId)
    pointers.set(e.pointerId, { x: e.offsetX, y: e.offsetY })
    if (pointers.size === 2) {
      const [a, b] = [...pointers.values()]
      pinch = { d: Math.hypot(a.x - b.x, a.y - b.y), dist: cam.dist }
      drag = null
      return
    }
    drag = { x: e.offsetX, y: e.offsetY, sx: e.offsetX, sy: e.offsetY, moved: false, t: performance.now() }
    goal = null
    touched = true
    idleSince = performance.now()
  })
  canvas.addEventListener('pointermove', (e) => {
    if (pointers.has(e.pointerId)) pointers.set(e.pointerId, { x: e.offsetX, y: e.offsetY })
    if (pinch && pointers.size === 2) {
      const [a, b] = [...pointers.values()]
      cam.dist = Math.min(70, Math.max(7, pinch.dist * pinch.d / Math.max(1, Math.hypot(a.x - b.x, a.y - b.y))))
      dirty = true; schedule(); return
    }
    if (drag) {
      const dx = e.offsetX - drag.x, dy = e.offsetY - drag.y
      drag.x = e.offsetX; drag.y = e.offsetY
      if (Math.hypot(e.offsetX - drag.sx, e.offsetY - drag.sy) > 4) drag.moved = true
      if (!drag.moved) return
      if (galaxy) {
        cam.yaw -= dx * 0.005
        cam.pitch = Math.max(-1.25, Math.min(1.25, cam.pitch + dy * 0.004))
        vel.yaw = -dx * 0.005; vel.pitch = dy * 0.004
      } else {
        const k = cam.dist * Math.tan((FOV * Math.PI) / 360) * 2 / h
        cam.tx -= dx * k; cam.ty += dy * k
      }
      if (hover) { hover = null; onHover(null) }
      idleSince = performance.now()
      dirty = true; schedule()
      return
    }
    if (e.pointerType === 'touch') return
    const n = pick(e.offsetX, e.offsetY)
    if (n !== hover) {
      hover = n
      canvas.style.cursor = n ? 'pointer' : ''
      if (n) { const s = screenOf(n.p); onHover({ id: n.id, x: s.x, y: s.y }); fire(n, 0) } else onHover(null)
      dirty = true; schedule()
    }
  })
  const end = (e) => {
    pointers.delete(e.pointerId)
    if (pointers.size < 2) pinch = null
    if (!drag) return
    const d = drag
    drag = null
    if (!d.moved) {
      const n = pick(e.offsetX, e.offsetY)
      onSelect(n ? n.id : null)
      vel.yaw = vel.pitch = 0
    }
    idleSince = performance.now()
    schedule()
  }
  canvas.addEventListener('pointerup', end)
  canvas.addEventListener('pointercancel', end)
  canvas.addEventListener('pointerleave', () => { if (hover && !drag) { hover = null; onHover(null); canvas.style.cursor = ''; dirty = true; schedule() } })
  canvas.addEventListener('wheel', (e) => {
    e.preventDefault()
    goal = null
    touched = true
    cam.dist = Math.min(70, Math.max(7, cam.dist * Math.exp(e.deltaY * 0.0012)))
    idleSince = performance.now()
    dirty = true; schedule()
  }, { passive: false })
  canvas.addEventListener('dblclick', () => resetView())

  function resetView() {
    touched = false
    glide(galaxy ? { ...HOME } : { yaw: 0, pitch: 0, dist: HOME.dist, tx: 0, ty: 0, tz: 0 }, 1200)
  }

  function flyTo(n, closer = true) {
    if (!n) return
    glide({ tx: n.home.x, ty: n.home.y, tz: n.home.z * (1 - flatK), dist: closer ? Math.min(cam.dist, 21) : cam.dist }, 1300)
  }

  // --- The loop -----------------------------------------------------------------------------

  function schedule() {
    if (!raf) raf = requestAnimationFrame(frame)
  }

  function frame(now) {
    raf = 0
    const dt = Math.min(64, last ? now - last : 16)
    last = now
    let animating = false

    // Camera glide, inertia and the slow turn of an idle network.
    if (goal) {
      const k = Math.min(1, (now - goal.t0) / goal.dur)
      const e = easeInOut(k)
      for (const key of Object.keys(goal.to)) cam[key] = goal.from[key] + (goal.to[key] - goal.from[key]) * e
      if (k >= 1) goal = null
      animating = true
    } else if (!drag && !reducedMotion) {
      if (Math.abs(vel.yaw) > 0.00005 || Math.abs(vel.pitch) > 0.00005) {
        cam.yaw += vel.yaw; cam.pitch = Math.max(-1.25, Math.min(1.25, cam.pitch + vel.pitch))
        vel.yaw *= 0.93; vel.pitch *= 0.93
        animating = true
      } else if (galaxy && now - idleSince > 2500) {
        cam.yaw += dt * 0.00004
        animating = true
      }
    }
    applyCamera()

    // Flat/3D blend
    const wantFlat = galaxy ? 0 : 1
    if (Math.abs(flatK - wantFlat) > 0.001) {
      flatK = reducedMotion ? wantFlat : flatK + (wantFlat - flatK) * (1 - Math.exp(-dt / 220))
      for (const n of nodes) { n.home = homeOfNode(n); if (!n.from) n.p.copy(n.home) }
      geomDirty = true
      animating = true
    }

    // Neurons gliding to their places
    for (const n of nodes) {
      if (!n.from) continue
      const k = (now - n.t0) / n.dur
      if (k < 0) { animating = true; continue }
      n.p.copy(n.from).lerp(n.home, easeInOut(Math.min(1, k)))
      if (k >= 1) n.from = null
      geomDirty = true
      animating = true
    }
    if (nodes.some((n) => n.born && now - n.born < 950)) { geomDirty = true; animating = true }

    // Focus pull: onto whatever you're looking at.
    const f = hover ?? selected ?? peekN
    focusTarget = f ? camera.position.distanceTo(f.p) : cam.dist
    const fk = reducedMotion ? 1 : 1 - Math.exp(-dt / 180)
    uniforms.uFocus.value += (focusTarget - uniforms.uFocus.value) * fk
    if (Math.abs(focusTarget - uniforms.uFocus.value) > 0.05) animating = true
    uniforms.uAperture.value = (galaxy ? 0.042 : 0.02) * (f ? 1.2 : 1)
    uniforms.uTime.value = now

    // Ambient firing: the network is never quite still.
    if (selected && !selected.gone && !reducedMotion && now - (selected.beat ?? 0) > 1700) {
      selected.beat = now
      rings.push({ n: selected, t0: now, dur: 1600, size: 3.4, color: selected.color })
    }
    if (!reducedMotion && nodes.length && now > nextPulse) {
      const n = nodes[Math.floor(Math.random() * nodes.length)]
      if (n.vis > 0.5) fire(n, busy ? 1 : 0)
      nextPulse = now + (busy ? 110 : 420 + Math.random() * 700)
    }

    if (updateVisibility(now, dt)) animating = true
    if (geomDirty) { writeGeometry(); geomDirty = false }
    writeNeurons(now)
    writePulses(now)
    writeEffects(now, dt)
    if (pulses.length || rings.length || sparks.length) animating = true
    if (nodes.some((n) => n.flare && now - n.flare < 950)) animating = true

    if (!reducedMotion) {
      dust.rotation.y = now * 0.000012
      dust.rotation.x = Math.sin(now * 0.00005) * 0.05
      animating = true   // stars twinkle and the network turns
    }
    updateLabels()
    composer.render()
    dirty = false
    if (animating || dirty) schedule()
  }

  // --- The calls the app uses (same as map.js) ----------------------------------------------

  return {
    setData(memories, linkList, colorOf, opts) { setData(memories, linkList, colorOf, opts) },
    // The panels around the map moved (the Mac app tells the embedded map where its panels are).
    relayout() { resize(); dirty = true; schedule() },
    setSelected(id) {
      const n = id === null ? null : byId.get(id) ?? null
      const changed = n !== selected
      selected = n
      if (changed && n) { fire(n, 1); flyTo(n) }
      dirty = true; schedule()
    },
    setMatches(m) {
      matches = m
      if (m && !reducedMotion) {
        let best = null, top = -Infinity
        for (const [id, sc] of m) { const n = byId.get(id); if (n && sc > top) { top = sc; best = n } }
        sweep = { t0: performance.now(), origin: (best?.p ?? new THREE.Vector3()).clone() }
        if (best) rings.push({ n: best, t0: performance.now(), dur: 1400, size: 5, color: best.color })
      }
      dirty = true; schedule()
    },
    setGalaxy(on) {
      if (on === galaxy) return
      galaxy = on
      onEvent('whoosh', {})
      touched = false
      if (on) glide({ ...HOME }, 1300)
      else glide({ yaw: 0, pitch: 0, tx: 0, ty: 0, tz: 0, dist: HOME.dist }, 1100)
      dirty = true; schedule()
    },
    get galaxy() { return galaxy },
    setBusy(on) { busy = on; dirty = true; schedule() },
    ping(id) {
      const n = byId.get(id)
      if (!n) return
      const t = performance.now()
      n.flare = t
      rings.push({ n, t0: t, dur: 900, size: 2.6, color: n.color })
      onEvent('land', { cat: n.cat, x: screenOf(n.p).x / w })
      fire(n, 0)
      dirty = true; schedule()
    },
    travel(fromId, toId) {
      const a = byId.get(fromId), b = byId.get(toId)
      if (!a || !b) return
      if (reducedMotion) { b.flare = performance.now(); vanish(fromId); return }
      const l = { a, b, s: 1, pts: new Float32Array(SAMPLES * 3), bend: 0.4 }
      curve(l)
      pulses.push({ l, flip: false, t0: performance.now(), dur: 750, color: a.color, hops: 0, src: null, onDone: () => { burst(b) } })
      vanish(fromId)
      schedule()
    },
    peek(id) {
      const n = id === null ? null : byId.get(id) ?? null
      if (n === peekN) return
      peekN = n
      if (n) fire(n, 0)
      dirty = true; schedule()
    },
    /** Where a memory will be on screen once any camera glide has finished. */
    homeOf(id) {
      const n = byId.get(id)
      if (!n) return null
      if (!goal) return screenOf(n.home)
      const saved = { ...cam }
      Object.assign(cam, goal.to)
      applyCamera()
      const s = screenOf(n.home)
      Object.assign(cam, saved)
      applyCamera()
      return s
    },
    pointOf(id) { const n = byId.get(id); return n ? screenOf(n.p) : null },
    setTopic(cat) { topic = cat; dirty = true; schedule() },
    burst(id) { burst(byId.get(id)) },
    vanish(id) { vanish(id) },
    zoomBy(f) { glide({ dist: Math.min(70, Math.max(7, cam.dist / f)) }, 450) },
    resetView,
    centerOn(id) { flyTo(byId.get(id), false) },
    clear() {
      nodes = []; byId = new Map(); links = []; linksOf = new Map(); pulses = []; rings = []; sparks = []
      hover = selected = peekN = null; matches = null; topic = null; sweep = null
      buildBuffers(); labelLayer.replaceChildren(); labels = []
      dirty = true; schedule()
    },
  }

  // --- Helpers that build the backdrop --------------------------------------------------------

  function makeStars(count) {
    const r = rng(42)
    const pos = new Float32Array(count * 3), size = new Float32Array(count), spike = new Float32Array(count)
    const phase = new Float32Array(count), col = new Float32Array(count * 3)
    const tints = [new THREE.Color('#ffffff'), new THREE.Color('#cfe0ff'), new THREE.Color('#ffe9c9'), new THREE.Color('#bfd0ff')]
    for (let i = 0; i < count; i++) {
      const u = r() * 2 - 1, th = r() * Math.PI * 2, rad = 600
      const s = Math.sqrt(1 - u * u)
      pos.set([rad * s * Math.cos(th), rad * u, rad * s * Math.sin(th)], i * 3)
      const bright = r() < 0.015
      size[i] = bright ? 16 + r() * 12 : 1.4 + r() * r() * 3.2
      spike[i] = bright ? 1 : 0
      phase[i] = r()
      const t = tints[Math.floor(r() * tints.length)].clone().multiplyScalar(bright ? 1.4 : 0.35 + r() * 0.5)
      col.set([t.r, t.g, t.b], i * 3)
    }
    const g = new THREE.BufferGeometry()
    g.setAttribute('position', new THREE.BufferAttribute(pos, 3))
    g.setAttribute('size', new THREE.BufferAttribute(size, 1))
    g.setAttribute('spike', new THREE.BufferAttribute(spike, 1))
    g.setAttribute('phase', new THREE.BufferAttribute(phase, 1))
    g.setAttribute('color', new THREE.BufferAttribute(col, 3))
    const pts = new THREE.Points(g, shader(starVert, starFrag))
    pts.frustumCulled = false
    return pts
  }

  function makeDust(count) {
    const r = rng(7)
    const pos = new Float32Array(count * 3), size = new Float32Array(count), alpha = new Float32Array(count), col = new Float32Array(count * 3)
    for (let i = 0; i < count; i++) {
      pos.set([(r() - 0.5) * 70, (r() - 0.5) * 45, (r() - 0.5) * 70], i * 3)
      size[i] = 0.05 + r() * 0.12
      alpha[i] = 0.08 + r() * 0.22
      const c = new THREE.Color().setHSL(0.6 + r() * 0.15, 0.4, 0.75)
      col.set([c.r, c.g, c.b], i * 3)
    }
    const g = new THREE.BufferGeometry()
    g.setAttribute('position', new THREE.BufferAttribute(pos, 3))
    g.setAttribute('size', new THREE.BufferAttribute(size, 1))
    g.setAttribute('alpha', new THREE.BufferAttribute(alpha, 1))
    g.setAttribute('color', new THREE.BufferAttribute(col, 3))
    const pts = new THREE.Points(g, shader(sparkVert, sparkFrag))
    pts.frustumCulled = false
    return pts
  }

  function pool(n, ...attrs) {
    const g = new THREE.BufferGeometry()
    for (const [name, k] of attrs) g.setAttribute(name, new THREE.BufferAttribute(new Float32Array(n * k), k).setUsage(THREE.DynamicDrawUsage))
    return g
  }
}
