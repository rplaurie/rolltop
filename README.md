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

Requirements: macOS 15+, the Xcode Command Line Tools (full Xcode isn't needed), Node.js 24 with npm, and Rust with the Wasm target and `worker-build`:

```sh
rustup target add wasm32-unknown-unknown
cargo install worker-build --locked
```

| Command | What it does |
|---|---|
| `scripts/test.sh` | Builds everything and runs all tests: `cargo test` for `core/` and `server/`, a type check and deploy dry run for the Worker (which builds it but uploads nothing), then `swift build` and `swift test` for the app. CI runs the same script. |
| `scripts/build-core.sh` | Builds `librolltop_ffi.a` and generates the Swift bindings into `app/Sources` (gitignored). Run it before using `swift build` directly. |
| `scripts/bundle-app.sh` | Builds a release `build/Rolltop.app`. Launch it with `open build/Rolltop.app`. |
| `cd server && npm ci` | Installs Cloudflare's `cf` CLI at the pinned version. Run it once before the commands below. |
| `cd server && npx cf dev` | Builds the Worker and runs it locally, with a local D1 database and Durable Objects. Try `curl localhost:8787/health`. |
| `cd server && npx cf deploy --dry-run` | Builds the Worker and checks its configuration without uploading. No Cloudflare login needed. |

After changing the Rust FFI surface, rerun `scripts/build-core.sh` so the Swift bindings match the library.

## Deploy the Worker

The Worker is served only at `rolltop.infopanel.org`. `server/cloudflare.config.ts` describes it: name, domain, database and Durable Objects. `server/wrangler.config.ts` holds only the `worker-build` command, which `cf` runs before each build.

For the first deploy, use the Cloudflare account that has the `infopanel.org` zone. `rolltop.infopanel.org` must not already have a CNAME record.

1. In `server/`, install the tools and sign in. If your login can reach more than one account, also set `CLOUDFLARE_ACCOUNT_ID` in your shell; don't commit it.

   ```sh
   cd server
   npm ci
   npx cf auth login
   ```

2. Create the database. The command prints its `uuid`:

   ```sh
   npx cf d1 create --name rolltop
   ```

3. In `server/cloudflare.config.ts`, change the `DB` binding to `bindings.d1({ name, id: "<uuid>" })` and commit it.

4. Check, then deploy. The deploy also creates the `Mailbox` Durable Object class, and the DNS record and certificate for the domain. `--no-provision` makes it fail, instead of creating another database, if the `id` is missing:

   ```sh
   npx cf deploy --dry-run
   npx cf deploy --no-provision
   ```

5. Check that it answers. A new certificate can take a few minutes:

   ```sh
   curl https://rolltop.infopanel.org/health
   ```

Later deploys need only step 4. Whenever `server/migrations/` has new `.sql` files, apply them before deploying with `npx cf d1 migrations apply <uuid>`, which changes the live database.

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
