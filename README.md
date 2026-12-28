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
