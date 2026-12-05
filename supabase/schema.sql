-- The Brain's database. setup.sh runs this for you; or paste it into Supabase (SQL Editor → Run).
-- Safe to run again: it only adds what's missing.
-- Everything is read and written only by the `brain` edge function: row level security is on with
-- no policies, so the public API keys can't touch any of it.

create extension if not exists vector with schema extensions;

-- Memories: one lasting fact each, with a 384-number embedding (gte-small, made inside Supabase).
create table if not exists public.memories (
  id bigint generated always as identity primary key,
  content text not null check (length(content) between 1 and 2000),
  category text not null default 'general',
  source text not null default 'unknown',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  fts tsvector generated always as (to_tsvector('english', content || ' ' || category)) stored,
  embedding extensions.vector(384)
);
-- Pinned memories are the small core an AI loads at the start of a chat. Only the user pins (in the
-- app or the website); no AI tool can. Added in Dec 2026: this line also adds it to older Brains.
alter table public.memories add column if not exists pinned boolean not null default false;
create index if not exists memories_fts_idx on public.memories using gin (fts);
create index if not exists memories_updated_idx on public.memories (updated_at desc);
create index if not exists memories_embedding_idx on public.memories using hnsw (embedding extensions.vector_ip_ops);

-- When a memory's text changes by hand (without a new embedding), clear the old embedding so the
-- function makes a fresh one.
create or replace function public.memories_clear_stale_embedding() returns trigger
language plpgsql set search_path to '' as $$
begin
  if new.content is distinct from old.content
     and new.embedding::text is not distinct from old.embedding::text then
    new.embedding := null;
  end if;
  return new;
end;
$$;
drop trigger if exists memories_clear_stale_embedding on public.memories;
create trigger memories_clear_stale_embedding before update on public.memories
  for each row execute function public.memories_clear_stale_embedding();

-- Keys: only SHA-256 hashes are stored. Each AI connector or website gets its own key;
-- delete a row to cut that one off.
create table if not exists public.brain_keys (
  key_hash text primary key,
  label text not null,
  created_at timestamptz not null default now()
);

-- The to-do list (Mac app, widget, and the add_task / complete_task tools).
create table if not exists public.tasks (
  id bigint generated always as identity primary key,
  title text not null check (char_length(title) between 1 and 300),
  notes text check (notes is null or char_length(notes) <= 2000),
  due date,
  priority smallint not null default 0 check (priority between 0 and 3),
  done boolean not null default false,
  done_at timestamptz,
  source text not null default 'unknown' check (char_length(source) <= 40),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists tasks_open_idx on public.tasks (done, due nulls last, priority desc);

alter table public.memories enable row level security;
alter table public.brain_keys enable row level security;
alter table public.tasks enable row level security;
revoke all on public.memories, public.brain_keys, public.tasks from anon, authenticated;

-- The user's own settings for their Brain, changed only from their apps (never by an AI).
-- start: what a no-query recall begins every chat with, 'core' (the default) or 'everything'.
create table if not exists public.brain_settings (
  k text primary key,
  v text not null
);
alter table public.brain_settings enable row level security;
revoke all on public.brain_settings from anon, authenticated;
