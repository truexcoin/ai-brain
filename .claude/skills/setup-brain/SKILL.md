---
name: setup-brain
description: Set up the user's own AI Brain from this repo, end to end - Supabase project, database, connector, keys, Claude Code connection and the dashboard. Use when the user asks to set up, install, deploy or get started with the Brain.
---

# Set up the AI Brain

`./setup.sh` does all the work and is safe to run again. Your job is to get the user past the parts
that need them, run it, and hand over the result. Keep the user's keys out of this conversation.

1. **Tools.** Run `python3 --version` (needs 3.10+) and `supabase --version`. If the Supabase CLI is
   missing, offer to install it (`brew install supabase/tap/supabase` on a Mac with Homebrew;
   otherwise point to https://supabase.com/docs/guides/cli) and wait for a yes.
2. **Sign-in.** Run `supabase projects list --output-format json`. If it fails because they're signed
   out, ask the user to type `! supabase login` (it opens their browser), then check again.
3. **Project.** From that list, ask the user with AskUserQuestion: a new project (recommended; the
   free plan allows two active projects) or one of theirs by name. For a new one, also ask which
   region is closest (`us-east-1`, `us-west-1`, `eu-west-2`, `eu-central-1`, `ap-southeast-1`, …).
   Ask whether to connect Claude Code to the Brain too (recommended).
4. **Run it** (a new project takes about 5 minutes; use a 10-minute timeout):
   - new project: `./setup.sh --yes --no-start --new-project --region <region> [--claude-code]`
   - existing: `./setup.sh --yes --no-start --project <ref> [--claude-code]`
   If a step fails, the script says why and what to do. Fix that and run it again; it picks up where
   it left off and keeps the keys it made.
5. **Never print, read aloud or `cat` `my-connectors.txt`, `connector-url.txt` or `brain.env`.** They
   hold the connector keys and the Anthropic key. Tell the user to open `my-connectors.txt` themselves
   and paste the "claude" address into Claude (Settings > Connectors > Add custom connector) and the
   "chatgpt" address into ChatGPT (developer mode, Apps & Connectors, no authentication). For
   Perplexity, setup writes `Brain-for-Perplexity.zip` (it holds the "perplexity" key, so don't open
   or print it either): they upload it in Perplexity under Plugins > Add custom > Upload plugin or
   skill, connect "brain", then delete the zip.
6. **Claude for Ask and Tidy (optional).** Don't ask for the Anthropic key in chat. Tell the user to
   run `./setup.sh --claude-key` in their own terminal window and paste the key when it asks.
7. **Dashboard.** Start it with `./dashboard.sh` in the background and tell them it's at
   http://localhost:4747. If you connected Claude Code, tell them to restart Claude Code, then try
   "remember that I'm learning the drums" here and ask another AI what they're learning.
8. **Mac app (only if they want it).** Follow `mac/README.md`: three settings at the top of
   `mac/project.yml` (their Apple team ID, a bundle ID, and their dashboard's https address, which
   means putting the dashboard online first; see "Put it online" in README.md).
