# Rolltop

A minimal, end-to-end encrypted macOS app for writing notes on your desktop and sending them as letters.

The product doc and technical plan live on the project's kban board (Documents).

## Layout

```
core/      Rust workspace: crypto, protocol, vault, sync, wire, ffi (UniFFI)
app/       Swift package: SwiftUI app over the Rust core
server/    Cloudflare Worker (workers-rs), Durable Objects, D1 migrations, download page
licences/  licences of the fonts, emoji data and libraries Rolltop contains
scripts/   build, bundle and test scripts
```

## Build, run and test

Requirements: macOS 15+, the Xcode Command Line Tools (full Xcode isn't needed), [bun](https://bun.com/docs/installation) 1.4.4, Node.js 24, and Rust with the Wasm target and `worker-build`:

```sh
rustup target add wasm32-unknown-unknown
cargo install worker-build --locked
```

bun installs and starts Cloudflare's tools, but Node.js still runs them: `cf` stops with "cloudflare.config.ts loading is not supported on Bun" if Node.js is missing or you start it with `bunx --bun`.

Run these from the repository root. The `bun run` in `bun run build` and `bun run publish` matters: `bun build` and `bun publish` are bun's own commands.

| Command | What it does |
|---|---|
| `bun run dev` | Builds the app and opens it. If Rolltop is already open, it quits that copy first, which saves the open note. |
| `bun run build` | Builds a release `build/Rolltop.app`. Quit Rolltop first if you opened it from there. |
| `bun run deploy` | Deploys the Worker, with the app that was last packaged as the download. With `--dry-run`, it builds and checks the Worker but uploads nothing, and needs no Cloudflare login. |
| `bun run publish` | Packages the app, then does the same as `bun run deploy`. Also takes `--dry-run`. |
| `bun run licences` | Updates the lists in `licences/`. Run it after changing dependencies, and commit the result. |
| `scripts/test.sh` | Builds everything and runs all tests: `cargo test` for `core/` and `server/`, a Wasm build of the crate they share (`rolltop-wire`), a type check and deploy dry run for the Worker (which builds it but uploads nothing), a check that `licences/` is up to date, then `swift build` and `swift test` for the app. CI runs the same script. |
| `scripts/build-core.sh` | Builds `librolltop_ffi.a` and generates the Swift bindings into `app/Sources` (gitignored). Run it before using `swift build` directly. |
| `scripts/package-app.sh` | Builds the app, then zips it into `build/Rolltop-<version>.zip` for the download page. The version comes from `core/Cargo.toml`. |
| `cd server && bun install --frozen-lockfile` | Installs Cloudflare's `cf` CLI at the pinned version. Run it once before deploying or using `cf`. |
| `cd server && bunx cf dev` | Builds the Worker and runs it locally, with a local D1 database and Durable Objects. Open `localhost:8787` for the download page, or try `curl localhost:8787/health`. |

`bun run deploy` and `cf dev` fail if `build/Rolltop-<version>.zip` is missing. Run `scripts/package-app.sh` first, or for `cf dev` and dry runs put `ROLLTOP_WITHOUT_DOWNLOAD=1` before the command to go without the download.

Letters are encrypted with Signal's [libsignal](https://github.com/signalapp/libsignal), which Cargo fetches from GitHub at a pinned release. Its build needs `protoc`, so the first build of `core/` also downloads a pinned one into `core/target/tools`. To use your own, set `PROTOC` to its path. `core/rolltop-protocol/src/lib.rs` describes the protocol.

After changing the Rust FFI surface, rerun `scripts/build-core.sh` so the Swift bindings match the library.

## Deploy the Worker

The Worker is served only at `rolltop.infopanel.org`. `server/cloudflare.config.ts` describes it: name, domain, database and Durable Objects. `server/wrangler.config.ts` holds only the build command, which `cf` runs before each build, and the folder of static files.

The Worker also serves the download page at `/`. The page is `server/index.template.html`, and its other files are in `server/public/`. `scripts/build-site.sh`, part of the build command, adds the version, the icons and the zipped app. API routes in `server/src/lib.rs` always win over files, and unknown paths get `404.html`.

For the first deploy, use the Cloudflare account that has the `infopanel.org` zone. `rolltop.infopanel.org` must not already have a CNAME record.

1. In `server/`, install the tools and sign in. If your login can reach more than one account, also set `CLOUDFLARE_ACCOUNT_ID` in your shell; don't commit it.

   ```sh
   cd server
   bun install --frozen-lockfile
   bunx cf auth login
   ```

2. Create the database. The command prints its `uuid`:

   ```sh
   bunx cf d1 create --name rolltop
   ```

3. In `server/cloudflare.config.ts`, change the `DB` binding to `bindings.d1({ name, id: "<uuid>" })` and commit it.

4. Go back to the repository root. Package the app and check the deploy, without uploading anything. If you have `build/Rolltop.app` open, quit it first, because this replaces it:

   ```sh
   cd ..
   bun run publish --dry-run
   ```

5. Deploy. This also creates the `Mailbox` Durable Object class, and the DNS record and certificate for the domain. It fails, instead of creating another database, if the `id` is missing:

   ```sh
   bun run deploy
   ```

6. Check that it answers, and that the download on https://rolltop.infopanel.org works. A new certificate can take a few minutes:

   ```sh
   curl https://rolltop.infopanel.org/health
   ```

Later deploys need only `bun run publish`. To release a new version, change `version` in `core/Cargo.toml` first. `bun run deploy` is enough if the app hasn't changed, but it can't tell when the zip is older than the code.

Whenever `server/migrations/` has new `.sql` files, apply them before deploying: in `server/`, run `bunx cf d1 migrations apply <uuid>`, which changes the live database.

## The window

The window has two panes. The navigation pane has the search field, All Notes, Recent Notes (the 20 most recently edited), the folders, and the Inbox and Sent placeholders for the mailbox. The main pane lists the notes of what is selected there, with the dates they were created and edited. A folder lists only the notes directly in it.

Clicking a note opens it in place of the list. The back button or ⌘[ saves it and returns to the list, at the same place. So does a click on the selected row of the navigation pane; a click on another row saves it and shows that row's list.

The control at the top right of the list, or View > Sort By, sorts by last edited, date created or title. Choosing the current one again reverses the order. One choice applies to All Notes and every folder. Recent Notes always has the newest edit first, and search results the best match.

“Move to” in a note's context menu, or in the File menu, puts the note in another folder, in a new one, or in no folder (All Notes).

Drag a note or folder onto a folder to move it there, or onto All Notes to move it to the top level. A closed folder opens when a drag stays over it.

| Shortcut | What it does |
|---|---|
| ↑, ↓ and Return | Choose and open a note in the list |
| ⌘[ | Close the note |
| ⌘N, ⇧⌘N | New note, new folder |
| ⌘⌫ | Delete the note, or the folder if the navigation pane has the focus |
| ⌘F | Search all notes; Return or ↓ goes to the results |
| ⇧⌘F | Focus mode: only the text, centred in the window. Esc leaves it. |

## Where notes are stored

The app keeps its notes in `~/Library/Application Support/Rolltop/vault.sqlite`, encrypted with a random key it makes on first launch. The key is in the login keychain as "Rolltop vault key" (service `com.rolltop.app`). Without that key the notes can't be read, so back up both or neither. Running any build of the app, `swift run` included, uses this vault; the tests use temporary ones.

The font, text size, theme and sort order are ordinary preferences, saved in `UserDefaults`.

## Licence

Copyright © 2026 Rolltop contributors

Rolltop is free software under the [GNU Affero General Public License, version 3 only](LICENSE) (`AGPL-3.0-only`). It comes with no warranty.

Rolltop also contains work by others, under their own licences. [`licences/app.txt`](licences/app.txt) lists what is in the app and [`licences/server.txt`](licences/server.txt) what is in the Worker and the download page, with the full licence texts. The app's list and the AGPL ship inside the app; the About panel links to both.

`bun run licences` writes both lists from Cargo's dependencies. `scripts/test.sh` fails if they are out of date, or if a new crate's licence isn't known to fit with the AGPL. If a merge or rebase conflicts in them, run it again instead of resolving the conflict by hand.

When the repository has a public address, fill in `repository` in `core/Cargo.toml`. The About panel and the download page then link to it.

## Third-party data

The writing fonts in `app/Sources/RolltopEditor/Resources/Fonts` are unmodified files from their official releases, in regular, italic, bold and bold italic. Each is under the SIL Open Font License 1.1; the licence sits next to the font files and also ships inside the app.

| Font | Release |
|---|---|
| Source Serif 4, © Adobe | [source-serif 4.005R](https://github.com/adobe-fonts/source-serif/releases/tag/4.005R) (OTF) |
| Inter, © The Inter Project Authors | [inter v4.1](https://github.com/rsms/inter/releases/tag/v4.1) (TTF, from `extras`) |
| IBM Plex Sans, © IBM Corp. | [@ibm/plex-sans 1.3.6](https://github.com/IBM/plex/releases/tag/%40ibm%2Fplex-sans%401.3.6) (OTF) |
| IBM Plex Mono, © IBM Corp. | [@ibm/plex-mono 2.5.0](https://github.com/IBM/plex/releases/tag/%40ibm%2Fplex-mono%402.5.0) (OTF) |

The download page uses the regular and bold WOFF2 files from the same Source Serif 4 release, also unmodified. They and their licence are in `server/public/fonts`.

The emoji shortcodes in `app/Sources/RolltopEditor/Resources/emoji.json` come from [gemoji](https://github.com/github/gemoji) v4.1.0 (`db/emoji.json`, reduced to each emoji and its shortcodes). Copyright (c) 2019 GitHub, Inc., under the [MIT License](app/Sources/RolltopEditor/Resources/gemoji-LICENSE.txt), which also ships inside the app.
