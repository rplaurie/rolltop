# Rolltop

A minimal, end-to-end encrypted macOS app for writing notes on your desktop and sending them as letters.

The product doc and technical plan live on the project's kban board (Documents).

## Layout

```
core/      Rust workspace: crypto, protocol, vault, sync, wire, ffi (UniFFI)
app/       Swift package: SwiftUI app over the Rust core
server/    Cloudflare Worker (workers-rs), Durable Objects, D1 migrations
scripts/   build, bundle and test scripts
```

## Build, run and test

Requirements: macOS 15+, the Xcode Command Line Tools (full Xcode isn't needed), and Rust with the Wasm target and `worker-build`:

```sh
rustup target add wasm32-unknown-unknown
cargo install worker-build --locked
```

| Command | What it does |
|---|---|
| `scripts/test.sh` | Builds everything and runs all tests: `cargo test` for `core/` and `server/`, `worker-build` for the Worker, then `swift build` and `swift test` for the app. CI runs the same script. |
| `scripts/build-core.sh` | Builds `librolltop_ffi.a` and generates the Swift bindings into `app/Sources` (gitignored). Run it before using `swift build` directly. |
| `scripts/bundle-app.sh` | Builds a release `build/Rolltop.app`. Launch it with `open build/Rolltop.app`. |
| `cd server && worker-build --release` | Builds the Worker into `server/build/`. Deploying needs a real D1 `database_id` in `server/wrangler.toml`. |

After changing the Rust FFI surface, rerun `scripts/build-core.sh` so the Swift bindings match the library.

## Where notes are stored

The app keeps its notes in `~/Library/Application Support/Rolltop/vault.sqlite`, encrypted with a random key it makes on first launch. The key is in the login keychain as "Rolltop vault key" (service `com.rolltop.app`). Without that key the notes can't be read, so back up both or neither. Running any build of the app, `swift run` included, uses this vault; the tests use temporary ones.

The font, text size and theme are ordinary preferences, saved in `UserDefaults`.

## Third-party data

The writing fonts in `app/Sources/RolltopEditor/Resources/Fonts` are unmodified files from their official releases, in regular, italic, bold and bold italic. Each is under the SIL Open Font License 1.1; the licence sits next to the font files and also ships inside the app.

| Font | Release |
|---|---|
| Source Serif 4, © Adobe | [source-serif 4.005R](https://github.com/adobe-fonts/source-serif/releases/tag/4.005R) (OTF) |
| Inter, © The Inter Project Authors | [inter v4.1](https://github.com/rsms/inter/releases/tag/v4.1) (TTF, from `extras`) |
| IBM Plex Sans, © IBM Corp. | [@ibm/plex-sans 1.3.6](https://github.com/IBM/plex/releases/tag/%40ibm%2Fplex-sans%401.3.6) (OTF) |
| IBM Plex Mono, © IBM Corp. | [@ibm/plex-mono 2.5.0](https://github.com/IBM/plex/releases/tag/%40ibm%2Fplex-mono%402.5.0) (OTF) |

The emoji shortcodes in `app/Sources/RolltopEditor/Resources/emoji.json` come from [gemoji](https://github.com/github/gemoji) v4.1.0 (`db/emoji.json`, reduced to each emoji and its shortcodes). Copyright (c) 2019 GitHub, Inc., under the [MIT License](app/Sources/RolltopEditor/Resources/gemoji-LICENSE.txt), which also ships inside the app.
