"""
Sets up your own Brain: a Supabase project, the database, the connector, keys, and the dashboard.
Run it through ./setup.sh. Safe to run again: it picks up where it left off and keeps your keys.

    ./setup.sh                      asks a few questions, then does everything
    ./setup.sh --new-project        make a new Supabase project (free plan is fine)
    ./setup.sh --project <ref>      use a project you already have
    ./setup.sh --claude-key         add or change the Anthropic key (for Ask, Tidy, Suggest Tasks)
    ./setup.sh --claude-code        also connect Claude Code to your Brain
    ./setup.sh --yes                no questions (for scripts and for Claude Code)
    ./setup.sh --no-start           don't open the dashboard at the end

Files it writes here (none are ever committed; see .gitignore):
    .brain-setup.json      which project this folder uses
    my-connectors.txt      your connector addresses (secret: they work like passwords)
    connector-url.txt      the dashboard's own connector address
    Brain-for-Perplexity.zip  the Brain plugin for Perplexity (holds its connector key)
    brain.env              the Anthropic key, if you add one
    .supabase-db-password  the database password of a project this made
"""

from __future__ import annotations

import argparse
import getpass
import hashlib
import json
import os
import secrets
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
import importlib.util
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# setup.sh runs Python with -I, which leaves this folder off the import path, so load it by file.
_spec = importlib.util.spec_from_file_location("perplexity_plugin", ROOT / "tools" / "perplexity_plugin.py")
perplexity_plugin = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(perplexity_plugin)
STATE = ROOT / ".brain-setup.json"
CONNECTORS = ROOT / "my-connectors.txt"
DASHBOARD_URL = ROOT / "connector-url.txt"
ENV = ROOT / "brain.env"
DB_PASSWORD = ROOT / ".supabase-db-password"
LABELS = ("claude", "chatgpt", "perplexity", "dashboard")
REGIONS = ("us-east-1", "us-east-2", "us-west-1", "us-west-2", "ca-central-1", "sa-east-1", "eu-west-1",
           "eu-west-2", "eu-west-3", "eu-central-1", "eu-central-2", "eu-north-1", "ap-south-1",
           "ap-southeast-1", "ap-southeast-2", "ap-northeast-1", "ap-northeast-2", "ap-east-1")

TTY = sys.stdin.isatty()
step_no = 0


def step(text: str) -> None:
    global step_no
    step_no += 1
    print(f"\n{step_no}. {text}", flush=True)


def done(text: str) -> None:
    print(f"   ✓ {text}", flush=True)


def fail(text: str) -> None:
    print(f"\n✗ {text}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def ask(question: str, default: str = "") -> str:
    if not TTY:
        return default
    hint = f" [{default}]" if default else ""
    answer = input(f"   {question}{hint}: ").strip()
    return answer or default


def save_private(path: Path, text: str) -> None:
    path.touch(mode=0o600, exist_ok=True)
    path.chmod(0o600)
    path.write_text(text)


def supabase(*args: str, quiet: bool = False) -> dict | list | str:
    """Runs the Supabase CLI and returns its JSON (or text). Fails with the CLI's own message."""
    cmd = ["supabase", *args]
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    out = r.stdout.strip()
    data = None
    if out.startswith(("{", "[")):
        try:
            data = json.loads(out)
        except json.JSONDecodeError:
            data = None
    if isinstance(data, dict) and data.get("_tag") == "Error":
        raise RuntimeError(data.get("error", {}).get("message", "unknown error"))
    if r.returncode != 0:
        msg = (r.stderr or out).strip().splitlines()
        msg = [m for m in msg if "new version of Supabase CLI" not in m and "We recommend updating" not in m]
        raise RuntimeError(" ".join(msg[-3:]) or f"supabase {args[0]} failed")
    return data if data is not None else out


def sql(ref: str, query: str | None = None, file: Path | None = None) -> list:
    args = ["db", "query", "--linked", "--project-ref", ref, "--output-format", "json"]
    args += ["-f", str(file)] if file else [query or ""]
    data = supabase(*args)
    return data.get("rows", []) if isinstance(data, dict) else []


# --- steps ---------------------------------------------------------------------------------------

def check_tools() -> None:
    step("Checking your tools")
    if sys.version_info < (3, 10):
        fail("This needs Python 3.10 or later. Install it from python.org or with Homebrew, then try again.")
    done(f"Python {sys.version.split()[0]}")
    if not shutil.which("supabase"):
        hint = "brew install supabase/tap/supabase" if shutil.which("brew") else "see https://supabase.com/docs/guides/cli"
        fail(f"The Supabase CLI isn't installed. Install it ({hint}), then run ./setup.sh again.")
    done("Supabase CLI")
    try:
        supabase("projects", "list", "--output-format", "json")
    except RuntimeError:
        if not TTY:
            fail("You're not signed in to Supabase. Run `supabase login` (it opens your browser), then try again.")
        print("   You need to sign in to Supabase. Your browser will open.")
        if subprocess.run(["supabase", "login"], cwd=ROOT).returncode != 0:
            fail("Supabase sign-in didn't finish. Run `supabase login`, then ./setup.sh again.")
    done("Signed in to Supabase")


def projects() -> list[dict]:
    data = supabase("projects", "list", "--output-format", "json")
    return data.get("projects", []) if isinstance(data, dict) else (data if isinstance(data, list) else [])


def wait_healthy(ref: str) -> None:
    for i in range(48):  # up to 8 minutes
        p = next((p for p in projects() if p.get("ref") == ref), None)
        status = (p or {}).get("status", "")
        if status == "ACTIVE_HEALTHY":
            return
        if i == 0:
            print("   Waiting for Supabase to start the project (usually 1 to 3 minutes)…", flush=True)
        time.sleep(10)
    fail(f"The project {ref} still isn't ready. Check it at https://supabase.com/dashboard, then run ./setup.sh again.")


def create_project(args) -> str:
    data = supabase("orgs", "list", "--output-format", "json")
    orgs = data.get("organizations", []) if isinstance(data, dict) else data
    if not orgs:
        fail("Your Supabase account has no organisation. Make one at https://supabase.com/dashboard, then try again.")
    org = args.org
    if not org:
        org = orgs[0]["id"]
        if len(orgs) > 1 and TTY:
            for i, o in enumerate(orgs, 1):
                print(f"   {i}) {o['name']}")
            pick = ask("Which organisation", "1")
            org = orgs[int(pick) - 1]["id"] if pick.isdigit() and 1 <= int(pick) <= len(orgs) else orgs[0]["id"]
    region = args.region or ask("Region (closest to you)", "us-east-1")
    if region not in REGIONS:
        fail(f"Pick a region from: {', '.join(REGIONS)}")
    password = secrets.token_urlsafe(24)
    save_private(DB_PASSWORD, password + "\n")
    name = args.name or "ai-brain"
    print(f"   Making project “{name}” in {region}…", flush=True)
    try:
        out = supabase("projects", "create", name, "--org-id", org, "--db-password", password,
                       "--region", region, "--output-format", "json", "--yes")
    except RuntimeError as e:
        fail(f"Supabase couldn't make the project: {e}\n  (The free plan allows two active projects. Pause or delete one, "
             "or run ./setup.sh --project <ref> to use one you have.)")
    ref = ""
    if isinstance(out, dict):
        ref = out.get("ref") or out.get("id") or (out.get("project") or {}).get("ref", "")
    if not ref:  # older CLIs print text; find it by name instead
        newest = sorted((p for p in projects() if p.get("name") == name), key=lambda p: p.get("created_at", ""))
        ref = newest[-1]["ref"] if newest else ""
    if not ref:
        fail("The project was made, but its ref wasn't printed. Run ./setup.sh --project <ref> with the ref from the Supabase dashboard.")
    return ref


def choose_project(args) -> str:
    step("Choosing your Supabase project")
    state = json.loads(STATE.read_text()) if STATE.exists() else {}
    if args.project:
        ref = args.project
    elif args.new_project:
        ref = create_project(args)
    elif state.get("ref"):
        ref = state["ref"]
        print(f"   Using the project from last time ({ref}). Run with --project or --new-project to change it.")
    else:
        mine = projects()
        if mine and TTY:
            print("   Your projects:")
            for i, p in enumerate(mine, 1):
                print(f"   {i}) {p.get('name')}  ({p.get('ref')}, {p.get('region')})")
            print("   n) Make a new one (recommended: the Brain's tables go in their own project)")
            pick = ask("Pick one", "n")
            if pick.isdigit() and 1 <= int(pick) <= len(mine):
                ref = mine[int(pick) - 1]["ref"]
            else:
                ref = create_project(args)
        else:
            ref = create_project(args)
    if not any(p.get("ref") == ref for p in projects()):
        fail(f"No project with ref {ref} on this Supabase account.")
    wait_healthy(ref)
    save_private(STATE, json.dumps({"ref": ref}, indent=2) + "\n")
    done(f"Project {ref}")
    return ref


def set_up_database(ref: str) -> None:
    step("Setting up the database (memories, keys, to-dos)")
    last = None
    for _ in range(6):  # a brand-new database can take a minute to accept queries
        try:
            sql(ref, file=ROOT / "supabase" / "schema.sql")
            done("Tables ready, locked to the connector only")
            return
        except RuntimeError as e:
            last = e
            time.sleep(15)
    fail(f"Couldn't set up the database: {last}")


def deploy_connector(ref: str) -> None:
    step("Deploying the connector (a Supabase Edge Function)")
    try:
        supabase("functions", "deploy", "brain", "--project-ref", ref, "--no-verify-jwt", "--use-api")
    except RuntimeError as e:
        fail(f"Deploying didn't work: {e}")
    done("Connector deployed")


def make_keys(ref: str) -> dict[str, str]:
    step("Making a key for each AI")
    base = f"https://{ref}.supabase.co/functions/v1/brain"
    urls: dict[str, str] = {}
    if CONNECTORS.exists():
        for line in CONNECTORS.read_text().splitlines():
            label, _, url = line.partition(": ")
            if label in LABELS and url.startswith(base + "/"):
                urls[label] = url.strip()
    rows = []
    for label in LABELS:
        if label in urls:
            continue
        key = secrets.token_urlsafe(32)
        urls[label] = f"{base}/{key}/mcp"
        rows.append(f"('{hashlib.sha256(key.encode()).hexdigest()}', '{label}')")
    # Every key is (re)registered, so a key kept from last time works even after a database reset.
    hashes = [f"('{hashlib.sha256(u[len(base) + 1:-4].encode()).hexdigest()}', '{l}')" for l, u in urls.items()]
    sql(ref, "insert into public.brain_keys (key_hash, label) values " + ", ".join(hashes) +
        " on conflict (key_hash) do nothing;")
    lines = [f"{l}: {urls[l]}" for l in LABELS]
    save_private(CONNECTORS, "# Your Brain's connector addresses. Anyone with one can read your memories.\n"
                             "# To cut one off, delete its row in the brain_keys table in Supabase.\n" + "\n".join(lines) + "\n")
    save_private(DASHBOARD_URL, urls["dashboard"] + "\n")
    done("Keys made" if rows else "Kept your keys from last time")
    return urls


def check_connector(urls: dict[str, str]) -> None:
    step("Checking the connector answers")
    api = urls["dashboard"][: -len("/mcp")] + "/api/memories"
    for _ in range(12):
        try:
            with urllib.request.urlopen(urllib.request.Request(api, headers={"Accept": "application/json"}), timeout=30) as r:
                count = len(json.load(r).get("memories", []))
                done(f"Your Brain is up ({count} {'memory' if count == 1 else 'memories'})")
                return
        except (urllib.error.URLError, TimeoutError, ValueError):
            time.sleep(5)
    fail("The connector didn't answer. Wait a minute and run ./setup.sh again.")


def claude_key(args) -> None:
    key = os.environ.get("ANTHROPIC_API_KEY", "").strip()
    have = ENV.exists() and "ANTHROPIC_API_KEY=" in ENV.read_text()
    if not key and TTY and (args.claude_key or not have):
        step("Claude for Ask, Tidy and Suggest Tasks (optional)")
        print("   Paste an Anthropic API key from https://console.anthropic.com (it won't show), or press Return to skip.")
        key = getpass.getpass("   Key: ").strip()
    elif not key:
        return
    else:
        step("Claude for Ask, Tidy and Suggest Tasks")
    if not key:
        done("Skipped. Add one later with ./setup.sh --claude-key")
        return
    if not key.startswith("sk-ant-"):
        fail("That doesn't look like an Anthropic key (they start with sk-ant-). Nothing was saved.")
    lines = [l for l in (ENV.read_text().splitlines() if ENV.exists() else []) if not l.startswith("ANTHROPIC_API_KEY=")]
    save_private(ENV, "\n".join(lines + [f"ANTHROPIC_API_KEY={key}"]) + "\n")
    venv = ROOT / ".venv"
    if not (venv / "bin" / "python").exists():
        subprocess.run([sys.executable, "-m", "venv", str(venv)], check=True)
    r = subprocess.run([str(venv / "bin" / "python"), "-m", "pip", "install", "-q", "--upgrade", "anthropic"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail("Couldn't install the anthropic package: " + (r.stderr.strip().splitlines() or ["unknown error"])[-1])
    done("Key saved in brain.env (only your user can read it); at most 50 Claude requests a day")


def claude_code(args, urls: dict[str, str]) -> None:
    if not shutil.which("claude"):
        if args.claude_code:
            print("   Claude Code isn't installed, so it wasn't connected.")
        return
    if not args.claude_code and (not TTY or ask("Connect Claude Code to your Brain too? (y/n)", "y").lower() != "y"):
        return
    step("Connecting Claude Code")
    subprocess.run(["claude", "mcp", "remove", "--scope", "user", "ai-brain"], capture_output=True)
    r = subprocess.run(["claude", "mcp", "add", "--scope", "user", "--transport", "http", "ai-brain", urls["claude"]],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print("   Couldn't add it: " + (r.stderr.strip() or r.stdout.strip())[:200])
        return
    done("Claude Code can now use your Brain in every project (server “ai-brain”)")


def main() -> None:
    ap = argparse.ArgumentParser(prog="./setup.sh", description="Sets up your own AI Brain.")
    ap.add_argument("--project", help="use this Supabase project ref")
    ap.add_argument("--new-project", action="store_true", help="make a new Supabase project")
    ap.add_argument("--name", help="name for a new project (default ai-brain)")
    ap.add_argument("--region", choices=REGIONS, help="region for a new project")
    ap.add_argument("--org", help="Supabase organisation id for a new project")
    ap.add_argument("--claude-key", action="store_true", help="add or change the Anthropic key")
    ap.add_argument("--claude-code", action="store_true", help="connect Claude Code to your Brain")
    ap.add_argument("--yes", action="store_true", help="ask nothing; use defaults")
    ap.add_argument("--no-start", action="store_true", help="don't start the dashboard at the end")
    ap.add_argument("--show-keys", action="store_true", help="print the connector addresses at the end")
    args = ap.parse_args()
    global TTY
    TTY = TTY and not args.yes

    print("Setting up your AI Brain. This takes about 5 minutes for a new project.")
    check_tools()
    ref = choose_project(args)
    set_up_database(ref)
    deploy_connector(ref)
    urls = make_keys(ref)
    check_connector(urls)
    claude_key(args)
    claude_code(args, urls)
    plugin = perplexity_plugin.build(urls["perplexity"], perplexity_plugin.DEFAULT_OUT)

    print("\n✓ Your Brain is ready.\n")
    print("Connect your AIs with the addresses in my-connectors.txt (keep them secret):")
    print("  • Claude: Settings > Connectors > Add custom connector, paste the “claude” address.")
    print("  • ChatGPT: turn on developer mode (Settings, Apps & Connectors), create a connector with the")
    print("    “chatgpt” address and no authentication.")
    print(f"  • Perplexity: Plugins > Add custom > Upload plugin or skill, choose {plugin.name}, then")
    print("    connect “brain”. (Or add the “perplexity” address as a remote MCP connector, no authentication.)")
    if args.show_keys or (TTY and not args.yes):
        print()
        for label in ("claude", "chatgpt", "perplexity"):
            print(f"  {label}: {urls[label]}")
    print("\nTry it: tell one AI “remember that I'm learning the drums”, then ask another what you're learning.")
    if args.no_start:
        print("Open the dashboard any time with ./dashboard.sh")
        return
    print("\nOpening your dashboard at http://localhost:4747 (Ctrl+C stops it; ./dashboard.sh starts it again).\n")
    os.execv("/bin/sh", ["/bin/sh", str(ROOT / "dashboard.sh")])


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nStopped. Run ./setup.sh again to pick up where you left off.")
        raise SystemExit(130)
