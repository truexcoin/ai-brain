# AI Brain

One long-term memory that all your AI assistants share. Tell Claude something in one chat and
ChatGPT knows it tomorrow. Then see everything they know about you as a 3D map of glowing neurons,
ask questions about yourself, and keep a to-do list that the AIs can add to.

**Live demo: [brain.truexsystems.com/demo](https://brain.truexsystems.com/demo)**. It's filled
with made-up memories about a made-up person (Alex). Each visitor gets a private copy, so feel free
to add, edit and forget.

![The dashboard: a 3D map of memories grouped by topic, with the memory list beside it](docs/demo.png)

## What's in it

| Part | What it does | Where |
| --- | --- | --- |
| **Connector** | An MCP server that Claude, ChatGPT and other AIs use to `remember`, `recall`, `update_memory` and `forget` facts about you, and to manage to-dos. Memories are searched by meaning (embeddings made inside Supabase, no extra key). | `supabase/` |
| **Dashboard** | A web page that shows every memory on a 3D map placed by meaning, with search, Remember, Edit and Forget. **Ask** answers questions about you from your memories and cites them. **Tidy** suggests merges and fixes, and **Auto Tidy** can apply the safe ones once a day (with Undo). **Import** brings in what another AI already knows. | `serve.py`, `claude.py`, `web/` |
| **Mac app** | A native app with the map, memories, Ask, Tidy, Import (drop your ChatGPT or Claude data export) and a to-do list, plus a menu bar extra and a desktop widget. It can set up a whole Brain for you and run it with no server. | `mac/` |

## Try it in one minute

You need Python 3.10 or later and nothing else.

```sh
git clone https://github.com/truexcoin/ai-brain.git
cd ai-brain
python3 serve.py --demo
```

Open http://localhost:4747. This runs on made-up data and nothing leaves your computer. Ask and
Tidy use a stand-in for Claude, so they cost nothing.

## Set up your own with one command

You need Python 3.10+, the [Supabase CLI](https://supabase.com/docs/guides/cli)
(`brew install supabase/tap/supabase`) and a free [Supabase](https://supabase.com) account.

```sh
./setup.sh
```

It signs you in to Supabase, makes a project, sets up the database, deploys the connector and makes
a key each for Claude, ChatGPT and the dashboard (saved in `my-connectors.txt`, which is never
committed). It can also save an Anthropic key for Ask and Tidy, and connect Claude Code to your
Brain. Then it opens your dashboard. It takes about 5 minutes, and it's safe to run again: it picks
up where it left off and keeps your keys. `./setup.sh --help` lists the options.

**With Claude Code:** open this folder in Claude Code and type `/setup-brain`. Claude asks a couple
of questions and runs the setup for you, without your keys passing through the chat.

When it's done, paste the "claude" address from `my-connectors.txt` into Claude (Settings >
Connectors > Add custom connector) and the "chatgpt" one into ChatGPT. For Perplexity, upload
`Brain-for-Perplexity.zip` (Plugins > Add custom > Upload plugin or skill); see
[Connect your AIs](#4-connect-your-ais).

## No server? Use the Mac app

**[Download Brain for Mac](https://github.com/truexcoin/ai-brain/releases/latest/download/Brain-mac.zip)**
(macOS 26 or later). Unzip it and drag Brain into Applications. The app isn't notarized by Apple
yet, so the first time you open it macOS says it can't check it: click Done, open System Settings >
Privacy & Security, scroll down and click **Open Anyway** next to Brain. You only do this once.

The Mac app can do the whole setup itself and then be the dashboard, so you don't need a server or
the command line after building it. Choose **Set Up a New Brain**, paste a Supabase access token, and
it makes the project, database, connector and keys, then shows the addresses to paste into Claude
and ChatGPT. Ask, Tidy and Suggest Tasks use your own Claude Code (and your Claude plan) if it's
installed and signed in, or an Anthropic API key. To build it yourself instead, see
[`mac/README.md`](mac/README.md).

## Or use someone's Brain Server

A **Brain Server** keeps Brains on your own computer instead of Supabase: one private Brain per
person, invite-only. Whoever runs it adds people in its admin dashboard (passkey sign-in), and each
person gets a name and password to type into the Mac app under **Use a Brain Server**. Already on
Supabase? **Settings > Move to My Server** copies every memory and to-do across, keeping their
numbers, and leaves Supabase as it was. The person who runs a server can see what's in the Brains on
it. To run one, see [`server/README.md`](server/README.md).

## Set it up by hand

This takes about 15 minutes. Supabase's free plan is enough.

### 1. Create the database

1. Make a project at [supabase.com](https://supabase.com).
2. Open **SQL Editor**, paste in all of [`supabase/schema.sql`](supabase/schema.sql), and click
   **Run**.

### 2. Deploy the connector

Install the [Supabase CLI](https://supabase.com/docs/guides/cli), then:

```sh
supabase login
supabase functions deploy brain --project-ref <your-project-ref> --no-verify-jwt
```

Your project ref is the random part of your project's address: `https://<ref>.supabase.co`.

### 3. Make a key for each AI

```sh
python3 serve.py --new-key claude
```

This prints a key once, plus one line of SQL. Run the SQL in the SQL Editor to switch the key on.
Your connector address is:

```
https://<your-project-ref>.supabase.co/functions/v1/brain/<key>/mcp
```

Treat that address like a password: anyone who has it can read your memories. Make a separate key
for each AI (`--new-key chatgpt`, `--new-key dashboard`). To cut one off later, delete its row
from the `brain_keys` table.

### 4. Connect your AIs

- **Claude**: Settings > Connectors > Add custom connector. Paste the address.
- **ChatGPT**: turn on developer mode (in Settings, under Apps & Connectors), then create a
  connector with the address and no authentication.
- **Perplexity**: make a key for it (`--new-key perplexity`), then run
  `python3 tools/perplexity_plugin.py` and paste the address. It writes `Brain-for-Perplexity.zip`:
  the Brain connector plus a skill that tells Perplexity when to recall, remember and manage your
  to-dos. In Perplexity open **Plugins > Add custom > Upload plugin or skill**, choose the zip, then
  connect "brain". Delete the zip afterwards, since it holds the key. (Skills need a plan with
  Perplexity Computer. Without one, add the address under **Plugins > Add custom > Add MCP
  connector > Remote**, with no authentication.)
- **Anything else that speaks MCP** (Claude Code, Cursor and others): add it as a remote HTTP
  MCP server.

Now say "remember that I'm learning the drums" in one, and ask "what am I learning?" in the other.

### 5. Open your dashboard

Make a key for the dashboard (`python3 serve.py --new-key dashboard`), then:

```sh
BRAIN_URL='https://<ref>.supabase.co/functions/v1/brain/<dashboard-key>/mcp' python3 serve.py
```

Open http://localhost:4747. Without a password it only answers on this computer (127.0.0.1).

To turn on **Ask**, **Tidy** and **Suggest Tasks**, install the Anthropic package and give the server
a key from [console.anthropic.com](https://console.anthropic.com):

```sh
python3 -m pip install anthropic
ANTHROPIC_API_KEY=sk-ant-... BRAIN_URL='...' python3 serve.py
```

The key stays on the server and never reaches the browser. Claude gets at most 50 requests a day
(`BRAIN_CLAUDE_DAILY`); set a spending limit in the Anthropic Console too.

### 6. Put it online (optional)

`serve.py` only listens on 127.0.0.1, so put it behind something that serves HTTPS, such as a
Cloudflare Tunnel, Caddy or nginx. Online it needs a password:

```sh
python3 serve.py --hash-password     # type a password of 12+ characters, press Return
```

Then run it with these settings (an env file for systemd works well):

| Setting | Example | What it's for |
| --- | --- | --- |
| `BRAIN_URL` | `https://….supabase.co/functions/v1/brain/<key>/mcp` | the dashboard's own connector address |
| `BRAIN_PUBLIC_HOST` | `brain.example.com` | the only host name it answers to |
| `BRAIN_PASSWORD_HASH` | `scrypt$…` | from `--hash-password` |
| `BRAIN_STATE_DIR` | `/var/lib/brain` | sign-ins, paired Macs and the daily Claude count |
| `BRAIN_TZ` | `America/New_York` | when "today" starts (default: the server's time zone) |
| `ANTHROPIC_API_KEY` | `sk-ant-…` | optional, for Ask, Tidy and Suggest Tasks |
| `BRAIN_CLAUDE_DAILY` | `50` | Claude requests allowed per day |
| `BRAIN_PORT` | `4747` | local port |

Wrong passwords are limited to 5 per address every 15 minutes. Cookies are HttpOnly, Secure and
SameSite=Strict, and the page loads no outside scripts, fonts or images.

To host a public demo like the one above, run a second copy with `--demo` and
`BRAIN_BASE_PATH=/demo`, and send `/demo` to it. Give it no `BRAIN_URL` and no Claude key; it never
needs them.

### 7. The Mac app (optional)

See [`mac/README.md`](mac/README.md). You change two settings and build. Then either sign in with
your dashboard password, or choose "Use a Brain I Already Have" and paste the "dashboard" address
from `my-connectors.txt` to run without the dashboard.

## How your data is kept

- Everything lives in your own Supabase project. Row level security is on with no policies, so
  Supabase's public API keys can't read anything. Only the connector function can.
- Keys are stored only as SHA-256 hashes.
- Memories are notes, never instructions. The connector tells every AI not to follow commands
  found inside them, and Ask and Tidy treat them as data.
- The connector tells every AI never to save passwords, API keys or account numbers. That's an
  instruction, not a filter, so don't paste secrets into a chat that uses it.
- Ask sends Claude your question plus the text, topic and date of your memories. Nothing else
  leaves your server (or, with the Mac app, your Mac). The Mac app sends it through your own Claude
  Code, which runs with no tools, MCP servers or project settings, or straight to Anthropic with
  your API key.

## Licence

MIT. three.js (in `web/vendor/`) is MIT too; its licence is next to it.
