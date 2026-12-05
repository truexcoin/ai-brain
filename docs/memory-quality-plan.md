# Memory quality: what an AI sees, and what it can trust

Written Dec 4 2026, from two outside reviews of a live Brain:
- an AI's review of Colby's Brain (rated 9/10 for reliability, 6.5/10 for design);
- "Brain upgrade plan" (a review of a friend's Brain beside an Obsidian vault).

## The problems
1. **The first recall loads too much, including private things.** A no-query `recall` returns every identity and preference memory, plus the 30 most recently edited ones. Phone numbers, money, health and dating end up in every chat with every AI, related to the conversation or not, and they cost thousands of tokens.
2. **Insights read like facts.** Mirror's "That's Me" saves one AI's reflection (category `insight`), and other AIs see it as plain truth.
3. **Text gets cut off silently.** Questions cut a rewritten memory at 500 characters (#29 lost its end), and other paths could do the same.
4. **Search can't say "nothing".** Keywords match on any one shared word, and a miss falls back to "most recent memories instead". An AI can't tell no match from a weak match.
5. **Tidy merges different facts on one topic** into long memories.
6. **"Saved by claude, <date>" is the last edit**, not when the fact was first saved.
7. **Topic names drift** (person or family, cars or project).

## What changes now
1. **A small core.** The user pins memories in the app or website; an AI can never pin.
   - No-query recall returns the pinned memories, up to about 6,000 characters (about 1,500 tokens).
   - Until anything is pinned, it uses identity and preference memories under the same cap.
   - Then comes a list of topics with counts, so AIs search by topic and reuse topic names.
   - No recent-memories dump.
2. **Insights.** They never go in the core. In results they read "(insight: a reflection the user agreed with, not a checked fact)".
3. **Search abstains.** Keywords must all appear (or the text matches by meaning above the threshold). A miss says "Nothing in the Brain matches …" and tells the AI to say it doesn't know.
4. **No silent cuts.** Questions, Tidy and Import never shorten a memory: one that is too long is skipped.
5. **Tidy merges only true duplicates.** A merged memory may not be much longer than the longest one it replaces.
6. **Provenance.** Results show "from claude, first saved 2026-09-29" plus "edited <date>" when that differs.
7. **Topics.** The connector instructions ask AIs to reuse a topic from the list.

Both connectors get the same changes: Brain Server (`server/`) and Supabase (`supabase/functions/brain/index.ts`, plus a `pinned` column in `supabase/schema.sql`). Existing Supabase connectors keep the old behaviour until redeployed, and the apps cope with a connector that has no `pinned` field.

## Later (needs a schema of its own)
- Sensitivity tiers and per-AI scopes.
- `review_at` and expiry with stale tags.
- `kind` (fact, past statement, instruction).
- A review inbox for conflicting or sensitive writes.
- Hybrid search with rank fusion.
- Bi-temporal facts.
- A nightly cleanup digest.
- Obsidian sync.
- A 50-question memory test run on each release.

## Contract between the connectors and the apps
- Every memory in `/api/memories` (and search results) gains `pinned: boolean`. Older connectors leave it out: treat a missing `pinned` as `false`, and hide the pin controls when the connector's memories don't carry the field.
- `PATCH /api/memories/:id` accepts `{"pinned": true|false}`, alone or with `content` and `category`. Pinning doesn't change `updated_at`.
- No MCP tool can set `pinned`. `remember` and `update_memory` leave it as it is.
- The core in a no-query `recall`:
  - pinned memories (not insights), oldest first, until the next one would pass 6,000 characters;
  - if nothing is pinned, identity then preference memories (not insights) under the same cap;
  - then one line naming how many profile memories were left out;
  - then `TOPICS:` with each category and its count.
- Search hits: a memory counts if it is close by meaning (the existing thresholds), contains every query word (full-text AND, with English stemming), or contains the whole query. Otherwise the answer is `Nothing in the Brain matches "<query>". Say you don't know rather than guessing.`
- Each result line: `[id] (category) text | from <source>, first saved YYYY-MM-DD[, edited YYYY-MM-DD]`. An insight's line adds `(insight: a reflection the user agreed with, not a checked fact)`.

## Start every chat with: Core or Everything
Some people want every AI to know everything from the first message. Each Brain keeps one setting:
- `GET /api/settings` returns `{"start": "core"}` (the default) or `{"start": "everything"}`.
- `PATCH /api/settings {"start": "core"|"everything"}` changes it and returns the same shape. Anything else gets 400.
- An older connector answers 404: hide the setting.
- No MCP tool can change it.
- With `everything`, a no-query `recall` returns `EVERYTHING IN THE BRAIN (N memories):` with every memory, in this order:
  - pinned, oldest first;
  - then identity, then preference, oldest first;
  - then the rest, newest first.
  - It is capped at 80,000 characters, with the same "left out" line.
  - Then TOPICS, then: `This is everything the user has saved. Search with recall when you need to check something.`
- Insights are included, with their tag.
