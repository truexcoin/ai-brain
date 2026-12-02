# Brain for Mac

A native Mac app and desktop widget for your Brain. Needs macOS 26 and Xcode 26 or later.

- **Memories**: the 3D map beside a native memory list. Search by meaning, filter by topic, then
  Remember, Edit or Forget. Clicking a neuron opens its memory; picking a memory flies the map to it.
- **Ask**: chat with Claude about yourself. Answers stream in and cite memories (`#12`); click one to
  see it on the map.
- **To-do**: a to-do list stored in the Brain. Claude and ChatGPT can add, finish and change tasks in
  any chat (connector tools `add_task`, `list_tasks`, `complete_task`, `update_task`,
  `delete_task`), and the app picks them up within 30 seconds. Type dates into a task
  ("Call Sam on Friday"). Suggest Tasks asks Claude for next steps from your goals; nothing is added
  until you click Add.
- **Menu bar**: next tasks and quick add.
- **Widget** (small, medium, large): the map, the memory count and the next to-dos, with circles you
  can click to finish a task. It never shows memory text.

## Build your own

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
2. In `project.yml`, change the three settings at the top:
   - `DEVELOPMENT_TEAM`: your Apple team ID (Xcode > Settings > Accounts; a free account works for
     running on your own Mac).
   - `BRAIN_BUNDLE_ID`: any reverse-domain name, such as `com.yourname.brain`.
   - `BRAIN_SERVER`: your dashboard's https address. The app only ever talks to this address.
3. Build and install:

```sh
xcodegen generate
xcodebuild -project Brain.xcodeproj -scheme Brain -configuration Release \
  -derivedDataPath build -allowProvisioningUpdates build
ditto build/Build/Products/Release/Brain.app /Applications/Brain.app
open /Applications/Brain.app
```

Or open `Brain.xcodeproj` in Xcode and press Run. Then sign in with your dashboard password and add
the widget from the desktop (right-click > Edit Widgets).

## Keys

Signing in once pairs the Mac (`POST /api/app/pair`) and returns two keys:

- the **app key**, in the login Keychain, works like a signed-in browser;
- the **widget key**, in the app group container, can only read `/api/widget` and tick tasks done.

Settings > Disconnect This Mac removes both from the server and signs out the map view.
To cut off every paired Mac at once, delete `app-tokens.json` in the server's state folder.

## Testing

Debug builds only: `BRAIN_SNAPSHOT=1 BRAIN_TEST_TOKEN=<app key>` renders every screen and widget size
to PNGs in the app's temp folder. To use a local demo server, write its address into the app group's
defaults (`defaults write ~/Library/Group\ Containers/<team>.<bundle id>/Library/Preferences/<team>.<bundle id> server http://localhost:4747`).
