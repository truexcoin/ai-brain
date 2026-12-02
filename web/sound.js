// Ambient sound: soft chimes made on the fly with Web Audio (no sound files). Off until turned on.
//
// Each topic has its own note in a pentatonic scale, so signals landing on related memories
// sound like they belong together. Sounds are panned to where they happen on the map.

const SCALE = [0, 2, 4, 7, 9, 12, 14, 16, 19, 21]   // major pentatonic, two octaves
const ROOT = 392                                     // G4

export function createSound() {
  let ctx = null, master = null, wet = null
  let on = false
  let last = 0
  let voices = 0

  function setup() {
    if (ctx) return
    ctx = new AudioContext()
    master = ctx.createGain()
    master.gain.value = 0.22
    master.connect(ctx.destination)
    // A small echo for a sense of space: two taps fed back through a low-pass.
    wet = ctx.createGain()
    wet.gain.value = 0.32
    const delay = ctx.createDelay(1)
    delay.delayTime.value = 0.23
    const fb = ctx.createGain()
    fb.gain.value = 0.38
    const lp = ctx.createBiquadFilter()
    lp.type = 'lowpass'
    lp.frequency.value = 2400
    wet.connect(delay); delay.connect(lp); lp.connect(fb); fb.connect(delay); lp.connect(master)
  }

  function noteOf(cat) {
    let h = 0
    for (const ch of String(cat)) h = (h * 31 + ch.charCodeAt(0)) >>> 0
    return ROOT * Math.pow(2, SCALE[h % SCALE.length] / 12)
  }

  /** One soft bell: a sine with a quiet overtone, quick attack, slow fade. */
  function bell(freq, { when = 0, gain = 0.5, dur = 1.4, pan = 0 } = {}) {
    if (voices > 10) return
    const t = ctx.currentTime + when
    const out = ctx.createGain()
    out.gain.setValueAtTime(0, t)
    out.gain.linearRampToValueAtTime(gain, t + 0.012)
    out.gain.exponentialRampToValueAtTime(0.0001, t + dur)
    const panner = ctx.createStereoPanner()
    panner.pan.value = Math.max(-0.9, Math.min(0.9, pan))
    out.connect(panner); panner.connect(master); panner.connect(wet)
    for (const [mult, level] of [[1, 1], [2.01, 0.18], [3, 0.06]]) {
      const o = ctx.createOscillator()
      const g = ctx.createGain()
      o.type = 'sine'
      o.frequency.value = freq * mult
      g.gain.value = level
      o.connect(g); g.connect(out)
      o.start(t); o.stop(t + dur + 0.05)
    }
    voices++
    setTimeout(() => { voices-- }, (when + dur) * 1000 + 100)
  }

  /** A breathy rise: filtered noise sweeping up, for the sonar and the galaxy turning on. */
  function swell({ from = 200, to = 2200, dur = 1.1, gain = 0.16, pan = 0 } = {}) {
    const t = ctx.currentTime
    const len = Math.floor(ctx.sampleRate * dur)
    const buf = ctx.createBuffer(1, len, ctx.sampleRate)
    const data = buf.getChannelData(0)
    for (let i = 0; i < len; i++) data[i] = Math.random() * 2 - 1
    const src = ctx.createBufferSource()
    src.buffer = buf
    const bp = ctx.createBiquadFilter()
    bp.type = 'bandpass'
    bp.Q.value = 3
    bp.frequency.setValueAtTime(from, t)
    bp.frequency.exponentialRampToValueAtTime(to, t + dur)
    const g = ctx.createGain()
    g.gain.setValueAtTime(0, t)
    g.gain.linearRampToValueAtTime(gain, t + dur * 0.35)
    g.gain.exponentialRampToValueAtTime(0.0001, t + dur)
    const panner = ctx.createStereoPanner()
    panner.pan.value = pan
    src.connect(bp); bp.connect(g); g.connect(panner); panner.connect(master); panner.connect(wet)
    src.start(t); src.stop(t + dur)
  }

  const pan = (x) => (Number.isFinite(x) ? x * 2 - 1 : 0) * 0.8

  function play(type, info = {}) {
    if (!on || !ctx || ctx.state !== 'running') return
    const now = performance.now()
    if (type === 'land') {
      if (now - last < 70) return       // never a clatter
      last = now
      bell(noteOf(info.cat), { gain: 0.28, dur: 1.2, pan: pan(info.x) })
    } else if (type === 'born') {
      const f = noteOf(info.cat)
      ;[1, 1.25, 1.5, 2].forEach((m, i) => bell(f * m, { when: i * 0.09, gain: 0.4 - i * 0.06, dur: 1.8, pan: pan(info.x) }))
    } else if (type === 'vanish') {
      const f = noteOf(info.cat)
      ;[2, 1.5, 1].forEach((m, i) => bell(f * m, { when: i * 0.08, gain: 0.25, dur: 0.9, pan: pan(info.x) }))
    } else if (type === 'sweep') {
      swell({ from: 180, to: 1400, dur: 1.2, gain: 0.12 })
    } else if (type === 'whoosh') {
      swell({ from: 120, to: 3200, dur: 1.4, gain: 0.14 })
    } else if (type === 'answer') {
      bell(ROOT * 2, { gain: 0.3, dur: 1.6 })
      bell(ROOT * 3, { when: 0.12, gain: 0.22, dur: 1.8 })
    }
  }

  return {
    get on() { return on },
    /** Must be called from a click or key press (browsers only start audio after a gesture). */
    async set(value) {
      on = value
      if (on) {
        setup()
        if (ctx.state !== 'running') await ctx.resume().catch(() => {})
        bell(ROOT, { gain: 0.3 }); bell(ROOT * 1.5, { when: 0.1, gain: 0.22 })
      } else if (ctx) {
        await ctx.suspend().catch(() => {})
      }
    },
    play,
  }
}
