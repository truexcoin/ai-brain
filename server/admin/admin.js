// Brain Server's admin dashboard. Passkey sign-in (Touch ID), then people: add, new password,
// pause, sign out everywhere, remove. It never asks for or shows anyone's memories.
// Every name from the server is set with textContent, never as HTML.
'use strict'

const $ = (id) => document.getElementById(id)
const WebAuthn = window.SimpleWebAuthnBrowser

async function api(path, { method = 'GET', body } = {}) {
  const res = await fetch('/admin/api/' + path, {
    method,
    credentials: 'same-origin',
    headers: { 'X-Brain-Admin': '1', ...(body !== undefined ? { 'Content-Type': 'application/json' } : {}) },
    body: body !== undefined ? JSON.stringify(body) : undefined,
  })
  let data = null
  try { data = await res.json() } catch { /* empty */ }
  if (res.status === 401 && path !== 'login/verify') {
    showGate()
    throw new Error('signed_out')
  }
  if (!res.ok) {
    const err = new Error(data?.message || "That didn't work. Check your connection and try again.")
    err.code = data?.error
    throw err
  }
  return data
}

// ---------------------------------------------------------------------------------------------
// Sign-in and passkey setup

let setupToken = null

function showGate(text, button) {
  $('app').hidden = true
  $('gate').hidden = false
  if (text) $('gate-text').textContent = text
  if (button) $('gate-button').textContent = button
}

function gateError(msg) {
  $('gate-error').textContent = msg
  $('gate-error').hidden = !msg
}

function passkeyMessage(err) {
  if (err?.name === 'NotAllowedError' || err?.name === 'AbortError') return 'Touch ID was cancelled. Try again when you’re ready.'
  if (err?.code === 'locked') return err.message
  return err?.message || 'That didn’t work. Try again.'
}

async function signIn() {
  gateError('')
  $('gate-button').disabled = true
  try {
    const optionsJSON = await api('login/options', { method: 'POST', body: {} })
    const response = await WebAuthn.startAuthentication({ optionsJSON })
    await api('login/verify', { method: 'POST', body: response })
    await openDashboard()
  } catch (err) {
    gateError(passkeyMessage(err))
  } finally {
    $('gate-button').disabled = false
  }
}

async function setUpPasskey() {
  gateError('')
  $('gate-button').disabled = true
  try {
    const optionsJSON = await api('setup/options', { method: 'POST', body: { token: setupToken } })
    const response = await WebAuthn.startRegistration({ optionsJSON })
    await api('setup/verify', { method: 'POST', body: { token: setupToken, response } })
    setupToken = null
    history.replaceState(null, '', '/admin/')
    await openDashboard()
  } catch (err) {
    gateError(err?.name === 'InvalidStateError' ? 'This Mac already has a passkey for this server. Sign in with it instead.' : passkeyMessage(err))
  } finally {
    $('gate-button').disabled = false
  }
}

$('gate-button').addEventListener('click', () => (setupToken ? setUpPasskey() : signIn()))

// ---------------------------------------------------------------------------------------------
// Dashboard

let state = null

function ago(iso) {
  if (!iso) return 'never'
  const s = Math.max(0, (Date.now() - Date.parse(iso)) / 1000)
  if (s < 60) return 'just now'
  const units = [['year', 31536000], ['month', 2592000], ['week', 604800], ['day', 86400], ['hour', 3600], ['minute', 60]]
  for (const [name, size] of units) {
    const n = Math.floor(s / size)
    if (n >= 1) return `${n} ${name}${n === 1 ? '' : 's'} ago`
  }
  return 'just now'
}

const plural = (n, one, many = one + 's') => `${n} ${n === 1 ? one : many}`

function bytes(n) {
  if (n < 1024 * 1024) return `${Math.max(1, Math.round(n / 1024))} KB`
  if (n < 1024 ** 3) return `${(n / 1024 / 1024).toFixed(1)} MB`
  return `${(n / 1024 ** 3).toFixed(2)} GB`
}

function flash(msg) {
  const el = $('error')
  el.textContent = msg
  el.hidden = false
  clearTimeout(flash.t)
  flash.t = setTimeout(() => { el.hidden = true }, 6000)
}

function reveal(name, password) {
  $('reveal-title').textContent = `Send these to ${name}`
  $('reveal-text').textContent =
    `Brain server: ${state.server}\nName: ${name}\nPassword: ${password}\n\n` +
    'In the Brain app, choose Use a Brain Server and type these in.'
  $('reveal').hidden = false
  $('reveal-copy').textContent = 'Copy Sign-In Details'
  $('reveal').scrollIntoView({ behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth', block: 'center' })
  $('reveal-copy').focus({ preventScroll: true })
}

$('reveal-copy').addEventListener('click', async () => {
  try {
    await navigator.clipboard.writeText($('reveal-text').textContent)
    $('reveal-copy').textContent = 'Copied'
  } catch {
    flash('Copying didn’t work. Select the text and copy it yourself.')
  }
})
$('reveal-done').addEventListener('click', () => {
  $('reveal').hidden = true
  $('reveal-text').textContent = ''
})

/** A button that needs a second press within 4 seconds. */
function armed(btn, label) {
  if (btn.dataset.armed) return true
  const old = btn.textContent
  btn.dataset.armed = '1'
  btn.textContent = label
  btn.classList.add('btn--armed')
  setTimeout(() => {
    delete btn.dataset.armed
    btn.textContent = old
    btn.classList.remove('btn--armed')
  }, 4000)
  return false
}

function renderPeople() {
  const list = $('people')
  list.replaceChildren()
  $('people-empty').hidden = state.people.length > 0
  for (const p of state.people) {
    const li = $('person-tpl').content.firstElementChild.cloneNode(true)
    const paused = p.status === 'paused'
    li.classList.toggle('person--paused', paused)
    li.querySelector('.person__name').textContent = p.name
    li.querySelector('.chip').hidden = !paused
    const macs = Math.ceil(p.keys / 4)
    li.querySelector('.person__meta').textContent =
      `${plural(p.memories, 'memory', 'memories')}, ${plural(p.tasks, 'to-do')}. ` +
      (p.keys ? `Signed in on ${plural(macs, 'Mac')}, last used ${ago(p.last_used || p.last_signin)}.` : 'Not signed in anywhere yet.') +
      ` Added ${ago(p.created_at)}.`
    li.querySelector('[data-act="pause"]').textContent = paused ? 'Resume' : 'Pause'
    li.querySelector('[data-act="signout"]').disabled = p.keys === 0
    const form = li.querySelector('.confirm')
    form.querySelector('label').textContent = `Type ${p.name} to remove them. Their Brain is deleted for good.`
    form.querySelector('input').setAttribute('aria-label', `Type ${p.name} to confirm`)

    li.addEventListener('click', async (e) => {
      const btn = e.target.closest('button[data-act]')
      if (!btn) return
      const act = btn.dataset.act
      try {
        if (act === 'password') {
          const r = await api(`people/${p.id}/password`, { method: 'POST' })
          reveal(p.name, r.password)
          return
        }
        if (act === 'pause') {
          await api(`people/${p.id}/${paused ? 'resume' : 'pause'}`, { method: 'POST' })
        } else if (act === 'signout') {
          if (!armed(btn, 'Confirm Sign Out')) return
          await api(`people/${p.id}/signout`, { method: 'POST' })
        } else if (act === 'remove') {
          form.hidden = false
          form.querySelector('input').focus()
          return
        } else if (act === 'cancel') {
          form.hidden = true
          return
        }
        await load()
      } catch (err) {
        if (err.message !== 'signed_out') flash(err.message)
      }
    })
    form.addEventListener('submit', async (e) => {
      e.preventDefault()
      try {
        await api(`people/${p.id}`, { method: 'DELETE', body: { confirm: form.querySelector('input').value } })
        await load()
      } catch (err) {
        if (err.message !== 'signed_out') flash(err.message)
      }
    })
    list.append(li)
  }
}

function renderLog() {
  const list = $('log')
  list.replaceChildren()
  $('log-empty').hidden = state.signins.length > 0
  for (const s of state.signins.slice(0, 20)) {
    const li = document.createElement('li')
    const what = document.createElement('span')
    what.textContent = s.kind === 'admin'
      ? (s.ok ? 'You signed in with your passkey' : 'Failed sign-in to this dashboard')
      : (s.ok ? `${s.who} signed in` : `Failed sign-in as “${s.who}”`)
    if (!s.ok) what.className = 'bad'
    const when = document.createElement('time')
    when.dateTime = s.at
    when.textContent = ago(s.at)
    li.append(what, when)
    list.append(li)
  }
}

function renderFacts() {
  const facts = [
    ['People', String(state.people.length)],
    ['Storage used', bytes(state.diskBytes)],
    ['Last backup', state.lastBackup ? ago(state.lastBackup) : 'none yet'],
    ['Admin passkeys', state.passkeys.map((k) => `added ${ago(k.createdAt)}`).join('; ') || 'none'],
  ]
  const dl = $('facts')
  dl.replaceChildren()
  for (const [k, v] of facts) {
    const dt = document.createElement('dt')
    const dd = document.createElement('dd')
    dt.textContent = k
    dd.textContent = v
    dl.append(dt, dd)
  }
}

async function load() {
  state = await api('state')
  $('server').textContent = state.server.replace(/^https?:\/\//, '')
  renderPeople()
  renderLog()
  renderFacts()
}

async function openDashboard() {
  await load()
  $('gate').hidden = true
  $('app').hidden = false
}

$('add').addEventListener('submit', async (e) => {
  e.preventDefault()
  const input = $('add-name')
  $('add-error').hidden = true
  try {
    const r = await api('people', { method: 'POST', body: { name: input.value } })
    input.value = ''
    await load()
    reveal(r.person.name, r.password)
  } catch (err) {
    if (err.message === 'signed_out') return
    $('add-error').textContent = err.message
    $('add-error').hidden = false
  }
})

$('signout').addEventListener('click', async () => {
  try { await api('logout', { method: 'POST' }) } catch { /* signed out either way */ }
  state = null
  showGate('Signed out. Sign in with your passkey to manage who can use this server.', 'Sign In with Passkey')
})

// ---------------------------------------------------------------------------------------------
// Start

async function start() {
  const m = location.hash.match(/^#setup=([A-Za-z0-9_-]{43})$/)
  if (!WebAuthn || !window.PublicKeyCredential) {
    showGate('This browser can’t use passkeys. Open this page in Safari or Chrome on your Mac.')
    $('gate-button').hidden = true
    return
  }
  if (m) {
    setupToken = m[1]
    try {
      await api('setup/check', { method: 'POST', body: { token: setupToken } })
      showGate('Set up Touch ID sign-in for this dashboard. Your Mac saves a passkey for this server; nothing else is needed.', 'Set Up Passkey')
    } catch (err) {
      setupToken = null
      history.replaceState(null, '', '/admin/')
      showGate(err.message, 'Sign In with Passkey')
    }
    return
  }
  try {
    const s = await api('session')
    if (s.signedIn) return openDashboard()
    if (!s.hasPasskey) {
      showGate('No passkey is set up yet. Ask Claude to make a setup link for this server, or run admin-setup-link on it.')
      $('gate-button').hidden = true
      return
    }
    showGate()
  } catch (err) {
    showGate()
    gateError(err.message)
  }
}

start()
