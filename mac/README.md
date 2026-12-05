# Brain for Mac

A native Mac app and desktop widget for your Brain. Needs macOS 26 or later.

**[Download it](https://github.com/truexcoin/ai-brain/releases/latest/download/Brain-mac.zip)**, unzip
it and drag Brain into Applications. It isn't notarized yet, so the first time, open System Settings >
Privacy & Security and click **Open Anyway** next to Brain. Or build your own (below; needs Xcode 26).

It works two ways, chosen on the first screen:

- **On this Mac (no server).** Set Up a New Brain does everything `setup.sh` does from inside the
  app: paste a [Supabase access token](https://supabase.com/dashboard/account/tokens) and it makes
  the project, database, connector and keys, then shows the addresses for Claude and ChatGPT with
  Copy buttons (and can connect Claude Code). The token is used once and never saved. Use a Brain I
  Already Have takes a connector address from `my-connectors.txt` instead. From then on the app is
  the server: it talks to your connector directly and shows the map from its own copy of `web/`.
- **Through your dashboard website.** Sign in with the dashboard password, as before.

- **Memories**: the 3D map beside a native memory list. Search by meaning, filter by topic, then
  Remember, Edit or Forget. Clicking a neuron opens its memory; picking a memory flies the map to it.
- **Ask**: chat with Claude about yourself. Answers stream in and cite memories (`#12`); click one to
  see it on the map.
- **Tidy**: Claude suggests merges, clearer wording and better topics. Nothing changes until you
  click Apply.
- **Import**: drop the data export from ChatGPT or Claude (the .zip they email you), or any files
  or folders of notes and documents, and Claude picks out lasting facts about you. Or paste another
  AI's reply to the import prompt. You tick what to keep; nothing is saved until you click Import.
  From an export only your own messages (and any saved memories or custom instructions) are read,
  newest first. Account details in the export are never unpacked. Folders are read on this Mac:
  text, Markdown, CSV, JSON, web pages, RTF, Word, OpenDocument and PDF files, newest first, up to
  8,000 characters from each. Brain doesn't follow links or aliases, skips hidden files, folders like
  .git, node_modules and Library, files over 25 MB, media and anything that looks like a password or
  key (.env, .pem, .key, SSH keys, credentials, keychains, databases, a key inside the text), and
  stops after 2,000 files. Files written by other people are read with care: Claude keeps only
  facts clearly about you. An import uses at most 3 of the day's Claude requests, plus one for
  linked pages.
  With "Also read the web pages linked" on, it also opens up to 40 of the newest links from your
  own messages and files (never the AI's replies) and keeps facts about you from them. Those pages are opened
  without cookies or logins, never on this Mac or your local network (checked again on every
  redirect), and links carrying a token, key or password are skipped.
- **To-do**: a to-do list stored in the Brain. Claude and ChatGPT can add, finish and change tasks in
  any chat (connector tools `add_task`, `list_tasks`, `complete_task`, `update_task`,
  `delete_task`), and the app picks them up within 30 seconds. Type dates into a task
  ("Call Sam on Friday"). Suggest Tasks asks Claude for next steps from your goals; nothing is added
  until you click Add.
- **Updates**: once a day the app checks this repo's newest GitHub release. Click Install and Restart
  and it downloads the new version, checks it's signed by the same developer and is the same app,
  then replaces itself. Turn it off in Settings > Updates, or use Brain > Check for Updates….
- **Menu bar**: next tasks and quick add.
- **Widget** (small, medium, large): the map, the memory count and the next to-dos, with circles you
  can click to finish a task. It never shows memory text.

## Build your own

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
2. In `project.yml`, change the settings at the top:
   - `DEVELOPMENT_TEAM`: your Apple team ID (Xcode > Settings > Accounts; a free account works for
     running on your own Mac).
   - `BRAIN_BUNDLE_ID`: any reverse-domain name, such as `com.yourname.brain`.
   - `BRAIN_UPDATES`: the GitHub repo whose releases your copy updates from. Set it to your fork,
     or leave it empty to turn updates off (updates must be signed by your own team to install).
   - `BRAIN_SERVER`: your dashboard's https address, if you have one. It only fills in the address
     on the "Connect to My Brain Website" screen; you can type any address there.
3. Build and install:

```sh
xcodegen generate
xcodebuild -project Brain.xcodeproj -scheme Brain -configuration Release \
  -derivedDataPath build -allowProvisioningUpdates build
ditto build/Build/Products/Release/Brain.app /Applications/Brain.app
open /Applications/Brain.app
```

Or open `Brain.xcodeproj` in Xcode and press Run. The build copies `web/`, `supabase/schema.sql`
and the connector into the app. Then add the widget from the desktop (right-click > Edit Widgets).

## Claude on this Mac

Ask, Tidy and Suggest Tasks pick a Claude in Settings:

- **Claude Code**: runs your installed `claude` in print mode, so requests count against your own
  Claude plan. Sign in to it once in Terminal first. It runs in an empty folder with no tools, MCP
  servers, skills, settings or saved sessions; it only reads the prompt and writes an answer.
- **Anthropic API key**: kept in the Keychain and sent only to api.anthropic.com.

Either way the app allows 50 Claude requests a day. Because it starts `claude`, the main app is not
sandboxed; the widget still is.

## Keys

**On this Mac:** the connector addresses (claude, chatgpt, perplexity, dashboard) are in the login
Keychain. The app uses the dashboard one. The widget gets only counts, dots and task titles through
the app group, and ticks it finishes are handed to the app to send. Settings > Disconnect This Mac
forgets the addresses on this Mac; your Brain and connectors keep working.

**Perplexity:** Settings > Your Brain > Perplexity > Save Plugin… writes `Brain-for-Perplexity.zip`
(only you can read it) with the brain-memory skill and the perplexity address. Upload it in
Perplexity under Plugins > Add custom > Upload plugin or skill, then delete it: it holds the key.
Brains set up before 1.6, or added with "Use a Brain I Already Have", have no perplexity key yet:
Make a Key… asks once for a Supabase access token (never saved), adds the key's hash to
`brain_keys`, and only then saves the address to the Keychain.

**Through your dashboard:** signing in once pairs the Mac (`POST /api/app/pair`) and returns two keys:

- the **app key**, in the login Keychain, works like a signed-in browser;
- the **widget key**, in the app group container, can only read `/api/widget` and tick tasks done.

Settings > Disconnect This Mac removes both from the server and signs out the map view.
To cut off every paired Mac at once, delete `app-tokens.json` in the server's state folder.

## Testing

Debug builds only: `BRAIN_SNAPSHOT=1 BRAIN_TEST_CONNECTOR=<connector address>` runs the "this Mac"
mode against that Brain without touching the Keychain, prints what worked (counts only, never memory
text), and renders the setup and Tidy screens; add `BRAIN_TEST_NO_CLAUDE=1` to skip Claude.
`BRAIN_SNAPSHOT=1 BRAIN_TEST_TOKEN=<app key>` renders every screen and widget size
to PNGs in the app's temp folder.
`BRAIN_SNAPSHOT=1 BRAIN_TEST_PIN=1 BRAIN_TEST_KEYCHAIN=1` checks Pin to Core end to end, with
`BRAIN_TEST_SERVER=<a demo server>` (website mode) or `BRAIN_TEST_CONNECTOR=<a connector on this Mac>`;
`BRAIN_TEST_PIN=unsupported` checks the pin controls stay hidden for a connector without `pinned`.
`BRAIN_TEST_START=1` (same setups) checks Start every chat with: it shows, switching sends PATCH and
sticks after a reload, the Core header follows it, and it's put back; `BRAIN_TEST_START=unsupported`
checks it stays hidden when the Brain answers 404. To use a local demo server, write its address into the app group's
defaults (`defaults write ~/Library/Group\ Containers/<team>.<bundle id>/Library/Preferences/<team>.<bundle id> server http://localhost:4747`).
