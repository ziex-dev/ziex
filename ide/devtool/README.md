# Ziex DevTools

The Ziex DevTools panel is a Ziex app. It ships as a browser extension for
Chrome, Firefox and Safari, and as a website (devtool.ziex.dev).

```
app/                  panel app, all Zig (panel.zig talks to the inspected page)
  pages/inspected.js  helper the panel evals in the inspected page
  pages/storage/      Storage panel; the UI is the kit's `studio`
  pages/services/     Services panel: email, flags, cache, live connections
  pages/bundle/       Bundle panel
extension/
  background.ts       relays SPA navigations and logs
  content.ts          isolated-world bridge (in Safari, it also injects page.js)
  page.ts             page-world history hook
  devtools.ts         devtools page: adds the panel, runs evals for it
  shared.ts           message types, error forwarding
  manifest.zig        manifests for each browser, plus the Safari plists
  safari.swift        Safari container app and extension
```

The panel never calls devtools APIs directly, because Safari kills a panel that
does. It sends its evals to the devtools page, and the devtools page forwards
navigations back to it.

## Storage panel

Browses and edits what the inspected app stores. Requests and answers are
`zx.util.devtool.storage` on both sides:

- **Server** (database, KV, cache, bucket, files): `POST
  /.well-known/_zx/devtool?storage` on the dev server. Dev builds only, and only
  for the extension, devtool.ziex.dev and local pages. Project files are
  read-only and `.env` files aren't shown.
- **Browser** (`zx.kv`, browser files (OPFS), local and session storage, cookies,
  IndexedDB, Cache storage): `storage` in `inspected.js`, so it needs the
  extension.

Files open in the kit's code editor. Zig, ZX, CSS, HTML, JSON, JavaScript and
TypeScript are highlighted with tree-sitter in a Web Worker (`storage/worker.zig`),
which fetches each language when a file first needs it. Other languages get basic
colors, and so does everything when the worker can't run.

Databases open in the kit's SQL studio, the one the site's examples use:

- **Editing:** double-click a cell. Changes wait until you apply them, in one
  transaction that fails if a row changed since it was loaded. Results are
  editable when they come from one table and include its primary key.
- **Live:** re-runs the query every 2 seconds, or less often if it's slow, and
  marks what changed.
- **From the Network panel:** a query's span has "Open in Storage", which shows
  the query and its plan.
- **Read-only:** makes the server refuse statements that write. It prevents
  mistakes; it isn't access control.

Query history and saved queries stay in the browser's local storage.

## Services panel

Requests and answers are `zx.util.devtool.services`, over `POST
/.well-known/_zx/devtool?services`, for the same callers as the Storage panel.
The app side is `App/Server/Services.zig`. It runs in dev builds with the native
server only.

- **Email:** `zx.email` messages are caught, not delivered, unless "Also deliver
  for real" is on. The last 100 are kept.
- **Flags:** lists the flags the app has evaluated, as providers can't list
  theirs. Overrides apply to every visitor of the dev app.
- **Cache:** counts since the app started. "Page" is responses kept for
  `caching`; the rest is `zx.cache`, by namespace.
- **Live:** open WebSockets, topics and the last 300 messages. Send to one
  connection or publish to a topic.

Emails, overrides and the delivery setting are saved in `devtool/` in the app's
data directory, so they outlast a rebuild.

## Bundle panel

`zx dev` measures each client wasm after a build that changes it, from the
function names dev builds keep, and serves the result at
`/.well-known/_zx/bundle`. Sizes are a file's own code: what it calls elsewhere is
counted there. They are of the development build, which is much larger than what
ships. Files are told apart as app, Ziex or Zig by the first part of their name,
so an app folder named e.g. `runtime` is listed under Ziex.

## MCP server

`zx dev` answers MCP (Streamable HTTP) at `/.well-known/_zx/mcp`:

```sh
claude mcp add --transport http ziex http://localhost:3000/.well-known/_zx/mcp
```

It is part of the dev server rather than the app, so it still reports errors when
a build fails. The tools are in `src/util/devtool/Mcp.zig`. They can override
flags, invalidate the cache and send WebSocket messages; storage and the database
are read-only.

## Build

```sh
zig build extension -Doptimize=ReleaseSmall   # or: chromium / firefox / safari
```

This outputs:

- `zig-out/{chromium,firefox,safari}/`: the unpacked extensions
- `zig-out/ziex-devtools-{chromium,firefox}.zip`: the store uploads
- `zig-out/Ziex DevTools.app` and `ziex-devtools-safari.zip`: the Safari app,
  built on macOS only

Notes:

- **Version:** comes from `build.zig.zon`.
- **Browser-specific code:** each browser's scripts are built with
  `__BROWSER__` defined, so the other browsers' branches are removed.
- **Safari app:** built with `swiftc` and `codesign` from Xcode's command line
  tools. It is ad-hoc signed and not notarized.
- **Type check:** `npm install && npm run typecheck`.

## Test locally

Open DevTools on a Ziex app (e.g. one running `zx dev`). The Ziex tab appears
once Ziex is detected on the page.

- **Chrome:** at `chrome://extensions`, enable Developer mode, click "Load
  unpacked" and pick `zig-out/chromium`.
- **Firefox (140+):** at `about:debugging#/runtime/this-firefox`, click "Load
  Temporary Add-on" and pick `zig-out/firefox/manifest.json`.
- **Safari:** run `zig build safari && open "zig-out/Ziex DevTools.app"`, then
  follow steps 3-5 of [Installing in Safari](#installing-in-safari).

After rebuilding, reload the extension: use the reload button in Chrome or
Firefox, or reopen the app for Safari.

Errors from the panel and the devtools page appear in the background console.
In Safari, open it from Develop > Web Extension Background Content.

## Publish

1. Bump `.version` in `build.zig.zon`, then build.
2. **Chrome:** upload `ziex-devtools-chromium.zip` in the
   [developer dashboard](https://chrome.google.com/webstore/devconsole). The
   extension requests no permissions; keep it that way, since the store rejects
   unused ones.
3. **Firefox:** upload `ziex-devtools-firefox.zip` on
   [AMO](https://addons.mozilla.org/developers/) (add-on ID `devtools@ziex.dev`).
   Because the scripts are minified, also upload an archive of `ide/devtool` as
   the source, with the build command as the instructions.
4. **Safari:** attach `ziex-devtools-safari.zip` to the GitHub release. An App
   Store listing needs a paid Apple Developer account.

### Installing in Safari

1. Unzip `ziex-devtools-safari.zip` and move `Ziex DevTools.app` to `/Applications`.
2. Remove the download quarantine (the app isn't notarized) and open the app:

   ```sh
   xattr -cr "/Applications/Ziex DevTools.app" && open "/Applications/Ziex DevTools.app"
   ```

3. In Safari, go to Settings > Advanced and enable "Show features for web developers".
4. Go to Develop > Developer Settings and enable "Allow unsigned extensions".
   Safari turns this off when it quits, so repeat this step after each restart.
5. Go to Settings > Extensions and enable Ziex DevTools.
