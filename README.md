# Rolltop

A minimal, end-to-end encrypted macOS app for writing notes on your desk and sending them as letters.

The product doc and technical plan live on the project's kban board (Documents).

## Layout

```
core/      Rust workspace: crypto, protocol, vault, sync, letters, wire, client (all requests and the live connection), ffi (UniFFI)
app/       Swift package: SwiftUI app over the Rust core
server/    Cloudflare Worker (workers-rs), Durable Objects, D1 migrations, download page
licences/  licences of the fonts, emoji data and libraries Rolltop contains
scripts/   build, bundle and test scripts
```

## Build, run and test

Requirements: macOS 15+, the Xcode Command Line Tools (full Xcode isn't needed), [bun](https://bun.com/docs/installation) 1.4.4, Node.js 24, and Rust 1.93.1 or later with the Wasm target and `worker-build`:

```sh
rustup target add wasm32-unknown-unknown
cargo install worker-build --locked
```

bun installs and starts Cloudflare's tools, but Node.js still runs them: `cf` stops with "cloudflare.config.ts loading is not supported on Bun" if Node.js is missing or you start it with `bunx --bun`.

Run these from the repository root. The `bun run` in `bun run build` and `bun run publish` matters: `bun build` and `bun publish` are bun's own commands.

| Command | What it does |
|---|---|
| `bun run dev` | Builds the app and opens it. If Rolltop is already open, it quits that copy first, which saves the open note. |
| `bun run build` | Builds a release `build/Rolltop.app`. Quit Rolltop first if you opened it from there. See [Developer ID and notarization](#developer-id-and-notarization) for signed builds. |
| `bun run deploy` | Verifies the signed, notarized downloads and deploys the Worker with them. With `--dry-run`, it builds and checks the Worker but uploads nothing, and needs no Cloudflare login. |
| `bun run publish` | Raises the version, signs and notarizes the app and disk image, deploys them and commits the new version. See [Release an update by hand](#release-an-update-by-hand). With `--dry-run`, it skips notarization, leaves downloads out of the site, uploads and commits nothing, and puts the version back. |
| `bun run licences` | Updates the lists in `licences/`. Run it after changing dependencies, and commit the result. |
| `scripts/test.sh` | Builds everything and runs all tests: a type check and deploy dry run for the Worker (which builds it but uploads nothing), `cargo test` for `core/` and `server/`, a Wasm build of the crate they share (`rolltop-wire`), the integration tests against a local server, a check that `licences/` is up to date, the tests of the [release](#releases) workflow and scripts, of `bun run publish` and of the [disk image](#the-disk-image), and the app's Swift build, tests and update checks. With `worker`, `linux`, `linux-server`, `mac` or `mac-server` after it, it runs only that part, as [CI](#tests-on-a-mac-or-on-linux) does. The first three also run on Linux. `linux-server` and `mac-server` need what `worker` builds. |
| `scripts/test-server.sh` | Runs only the integration tests: accounts with the real protocol, syncing records, letters and live updates, against `cf dev` with a temporary local database and throwaway secrets. They cover the server, and then the account, sync and letters clients, also when requests or answers get lost. Uses the Worker that was last built. With arguments, it runs that command with the server instead: `scripts/test.sh` runs `swift test` this way, for the tests of the account window, of two Macs that sync and of two people who write to each other. For `swift`, it starts only the two servers that those tests use. |
| `scripts/test-performance.sh` | Measures how long the app takes to answer in a vault with 5,000 notes, and fails if something takes longer than its limit. `scripts/test.sh` doesn't run it, because the times are right only on a Mac that isn't busy. [AGENTS.md](AGENTS.md) has the rules that keep the app fast. |
| `scripts/test-updates.ts` | Runs only the tests of [updates](#updates), after a `swift build`: a small app without windows takes Rolltop's place and updates itself from a local feed, with a made-up key. |
| `scripts/test-publish.sh` | Runs only the tests of `bun run publish`, in a temporary repository. Nothing is packaged or deployed. With `--short`, it runs only those in which macOS's old Bash and tools differ the most from others. |
| `scripts/test-workflow.ts` | Checks [`ci.yml`](.github/workflows/ci.yml) without GitHub: which job runs when and where, and what it may do. `scripts/test-release.sh` runs the commands of its release jobs, with stand-ins, and `scripts/test-site.sh` tests the download page and `bun run deploy`. |
| `scripts/test-dmg.sh` | Runs only the tests of the [disk image](#the-disk-image), with a small stand-in for the app. |
| `scripts/build-core.sh` | Builds `librolltop_ffi.a` and generates the Swift bindings into `app/Sources` (gitignored). Run it before using `swift build` directly. Add `--disable-keychain` to that: otherwise SwiftPM looks for a GitHub password in your keychain when it downloads Sparkle. |
| `scripts/package-app.sh` | Builds the app, then packages it as `build/Rolltop-<version>.dmg`, the [disk image](#the-disk-image) that people download, and `build/Rolltop-<version>.zip`, for updates. The version comes from `core/Cargo.toml`. With a [key for updates](#updates), it also signs the zip and writes the update feed, `build/appcast.xml`. |
| `cd server && bun install --frozen-lockfile` | Installs Cloudflare's `cf` CLI at the pinned version. Run it once before deploying or using `cf`. |
| `cd server && bunx cf dev` | Builds the Worker and runs it locally, with a local D1 database and Durable Objects. Open `localhost:8787` for the download page, or try `curl localhost:8787/health`. Accounts need [two more steps](#accounts-in-cf-dev). |

`bun run deploy` and `cf dev` fail if `build/Rolltop-<version>.dmg` or `build/Rolltop-<version>.zip` is missing. Prepare both with `scripts/package-app.sh --notarize rolltop`. For `cf dev` and deploy dry runs, set `ROLLTOP_WITHOUT_DOWNLOAD=1` to omit downloads even when local packages exist.

Letters are encrypted with Signal's [libsignal](https://github.com/signalapp/libsignal), which Cargo fetches from GitHub at a pinned release. Its build needs `protoc`, so the first build of `core/` also downloads a pinned one into `core/target/tools`. To use your own, set `PROTOC` to its path. `core/rolltop-protocol/src/lib.rs` describes the protocol.

After changing the Rust FFI surface, rerun `scripts/build-core.sh` so the Swift bindings match the library.

### Accounts in `cf dev`

Without its secrets, the Worker answers every account request with `{"error":"unavailable"}`. To try accounts locally, make secrets for local use and create the tables in the local database. The database `id` must be the one in `server/cloudflare.config.ts`:

```sh
cargo run --manifest-path server/Cargo.toml --example new-secrets > server/.dev.vars
cd server && bunx cf d1 migrations apply <uuid> --local
```

Rate limits apply here too, such as 20 sign-ins an hour. To clear them, send another address, for example `-H 'CF-Connecting-IP: 192.0.2.1'`: `cf dev` believes it, and Cloudflare doesn't.

## Deploy the Worker

The Worker is served only at `rolltop.dev`. `server/cloudflare.config.ts` describes it: name, domain, database and Durable Objects. `server/wrangler.config.ts` holds only the build command, which `cf` runs before each build, and the folder of static files.

The Worker also serves the download page at `/`. The page is `server/index.template.html`, and its other files are in `server/public/`. `scripts/build-site.sh`, part of the build command, adds the version, the icons, the disk image, and the zip and feed for updates. API routes in `server/src/lib.rs` always win over files, and unknown paths get `404.html`.

For the first deploy, use the Cloudflare account that has the `rolltop.dev` zone. The Worker is at the zone's top, `rolltop.dev` itself, and the deploy makes the DNS record for it. If that name already has a CNAME record, delete it first, under DNS > Records. If it has other records in the way, such as an A record from a parked page, `cf` asks whether to replace them.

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

4. Go back to the repository root. Set up the [notarization profile](#developer-id-and-notarization), submit the app and disk image to Apple, and check the Worker deployment without uploading it to Cloudflare. If you have `build/Rolltop.app` open, quit it first, because this replaces it:

   ```sh
   cd ..
   scripts/package-app.sh --notarize rolltop
   bun run deploy --dry-run
   ```

5. Deploy. This also creates the `Mailbox` and `Vault` Durable Object classes, the hourly job that deletes the vaults of deleted accounts and [counts letters](#the-page-for-admins), and the DNS record and certificate for the domain. It fails, instead of creating another database, if the `id` is missing:

   ```sh
   bun run deploy
   ```

6. Check that it answers, and that the download on https://rolltop.dev works. A new certificate can take a few minutes:

   ```sh
   curl https://rolltop.dev/health
   ```

7. Turn on accounts, as described below. Until then, only the download page works.

Later deploys happen with each [release](#releases), once publishing is set up. Until then, they need only `bun run publish`, which [also raises the version](#release-an-update-by-hand). `bun run deploy` is enough if the app hasn't changed. It never raises the version, and it can't tell when the packaged app is older than the code.

GitHub [applies new migrations automatically](#migrations). For a manual deploy, run `bunx cf d1 migrations list <uuid>` in `server/` and apply any pending files with `bunx cf d1 migrations apply <uuid>` before deploying. These commands use the live database unless you pass `--local`.

### How much the server stores

Each account's encrypted notes are in a `Vault` Durable Object of its own, and letters that wait for a Mac are in the account's `Mailbox`. The D1 database has the rest: accounts, devices, prekeys, rate limits and [how many letters are sent](#the-page-for-admins). Two settings in `server/cloudflare.config.ts` say how much there may be of what all accounts share:

| Setting | For | Free plan | Paid plan |
|---|---|---|---|
| `DATABASE_MAX_BYTES` | The D1 database | 500 MB, which is all that Cloudflare allows and what it's set to | Up to 10 GB: `"10000000000"` |
| `VAULTS_MAX_BYTES` | All vaults together | 4 GB, which it's set to. Cloudflare allows 5 GB for all Durable Objects, so 1 GB is left for the mailboxes | As much as you want to pay for: 5 GB are included, and each further GB costs $0.20 a month |

The Worker refuses sign-ups once either is at 75% of its setting, and more notes from new accounts once the vaults are. The longer an account has existed, the later that happens: at 95% after 100 days. Everyone can still read, delete and make notes shorter, and the app says that the server is full. [`space.rs`](server/src/space.rs) has these numbers, the quota of each account, and how many bytes one network can send in letters in a day. [`letters.rs`](server/src/letters.rs) limits how many letters one account can send, and [`mailbox.rs`](server/src/mailbox.rs) how much can wait in one mailbox.

To see how much there is, run `bunx cf d1 query <uuid> --sql "SELECT count(*), sum(bytes) FROM vault_sizes"` in `server/`. The free plan also has a limit for how many rows all Durable Objects write in a day, 100,000. When it is used up, nobody can sync until midnight UTC.

### Delete or restore a vault

Rolltop can't delete accounts yet. When a row of `accounts` is deleted in the database, its vault goes on a list, `deleted_accounts`. The hourly job empties the vaults on it, and tries those that fail again the next hour. What stays of a vault is a note that it is deleted, so that a late request can't bring it back. The mailbox isn't emptied: its letters go after 90 days.

Whoever restores a vault to an earlier state, with Cloudflare's point-in-time recovery, has to give it a new random `id` in the same step. That is how the Macs notice it, and send again what it lost. The same happens if an account ever gets an empty vault.

### Remove the vaults from before Durable Objects

Until December 2026, the vaults were tables in D1. Nothing was moved: each Mac notices that its account has a new vault, and sends all its notes again. If your database is that old, apply the new migrations, deploy, and open Rolltop on every Mac. Once they all say that everything is synced, delete the old tables. **This can't be undone**, and a note that is on no Mac is lost with them:

```sh
cd server
bunx cf d1 query <uuid> --sql "DROP TABLE vault_records; DROP TABLE vaults;"
```

For `cf dev`, delete `server/.cloudflare/state` instead and [create the tables again](#accounts-in-cf-dev).

### Turn on accounts

Accounts need the tables from `server/migrations/` and two Worker secrets:

| Secret | What it is for |
|---|---|
| `LOOKUP_PEPPER` | Turns a name and address into the id that an account is stored under. A stolen database can't be searched for names without it. |
| `OPAQUE_SERVER_SETUP` | The server's part of every password check. |

**If either is lost or replaced, everyone is locked out for good.** No password or recovery key works any more, and neither value can be worked out from the database. Notes that are already on someone's Mac stay readable there. Cloudflare never shows a secret again, so keep your own copy.

Do this once, from the repository root:

1. Create the tables, if you haven't yet:

   ```sh
   (cd server && bunx cf d1 migrations apply <uuid>)
   ```

2. Make the secrets, in a file outside the repository that only you can read:

   ```sh
   (umask 077 && cargo run --manifest-path server/Cargo.toml --example new-secrets > ~/rolltop-secrets.env)
   ```

3. Save both lines of that file in your password manager.

4. Deploy with them. Later deploys keep them, so never pass `--secrets-file` again unless you are restoring your saved copy:

   ```sh
   bun run deploy --secrets-file ~/rolltop-secrets.env
   ```

5. Check that accounts are on. This asks to end a session that doesn't exist, so the right answer is `{"error":"unauthorized"}`. `unavailable` means that a secret is missing or malformed, and `internal` that the tables are missing:

   ```sh
   curl -X POST -H "Authorization: Bearer $(printf 'A%.0s' {1..43})" https://rolltop.dev/auth/sign-out
   ```

6. Delete the file:

   ```sh
   rm ~/rolltop-secrets.env
   ```

### The page for admins

`https://rolltop.dev/admin` shows how many users there are, how much they store, how full the server is, and how many letters were sent on each of the last 30 days. It only shows, and changes nothing. Until it is [turned on](#turn-on-the-page-for-admins), and for everyone who isn't an admin, the path answers "Page not found".

An admin doesn't get to see what one user does. There is no list of users, and no name, id or hash. For storage and letters per user there are only the average, the median, and how many users are in each range:

- Each range has at least 5 users. Smaller ones are merged with the next, so they can't be worked out from the total either.
- With fewer than 10 users there are only totals.
- Today's letters show once the day is over, in UTC. Otherwise reloading the page would show when letters are sent.

**What is counted.** While a day lasts, the database has a counter for each account that has sent something, under a key that changes every day and that nobody can link to the account without `LOOKUP_PEPPER`. The hourly job makes the counters of a finished day into a total and those ranges, and deletes them. After 30 days that goes too. A letter counts once, however many Macs it goes to and however often the app has to try. **What isn't:** whom a letter was for, at what time it was sent, and how many letters an account has sent over more than a day.

Counting never holds up a letter. If the tables are missing or the database fails, letters go out uncounted, and the page says which days are missing or were counted only in part.

This is about the page. Whoever can query the database itself, which takes access to the Cloudflare account, sees more: `vault_sizes` has the size of each vault, by the random id of its account. [`admin.rs`](server/src/admin.rs) and the files in `server/src/admin/` have the details.

### Turn on the page for admins

[Cloudflare Access](https://developers.cloudflare.com/cloudflare-one/access-controls/applications/http-apps/self-hosted-public-app/) asks admins to sign in. The Worker checks that itself with each request, by the signature of the token that Access adds, so a mistake in these settings can hide the page but not open it. Cloudflare sometimes renames its menus.

1. GitHub [applies migrations](#migrations) during publication. If you deploy by hand and still need `0006_letter_counts.sql`, run this from the repository root.

   ```sh
   (cd server && bunx cf d1 migrations apply <uuid>)
   ```

2. In the [Cloudflare dashboard](https://dash.cloudflare.com), open Zero Trust. The first time, it asks for a team name and a plan. Settings then shows the team domain, such as `<team>.cloudflareaccess.com`.

3. Under Integrations > Identity providers, add One-time PIN, unless there is another way to sign in already. It sends a code by email.

4. Under Access controls > Applications, choose Create new application > Self-hosted and private > Add public hostname:

   - Domain `rolltop.dev`, no subdomain, **path `admin`**. Without the path, Access would stand in front of the whole server, and the app and the download page would stop working for everyone.
   - A policy with the action Allow that includes only your own address, with the selector Emails.

5. Edit the application and copy its Application Audience (AUD) Tag from Additional settings.

6. Put both into `server/cloudflare.config.ts` and commit it. Neither is a secret:

   ```ts
   ACCESS_TEAM_DOMAIN: bindings.text("https://<team>.cloudflareaccess.com"),
   ACCESS_AUDIENCE: bindings.text("<AUD tag>"),
   ```

7. Deploy, with `bun run deploy` or by pushing to `main`.

8. Check that a stranger is sent to the sign-in page, and that the app's server still answers. The first prints a 302 to `<team>.cloudflareaccess.com`, and the second `"status":"ok"`:

   ```sh
   curl -sI https://rolltop.dev/admin
   curl https://rolltop.dev/health
   ```

9. Open https://rolltop.dev/admin and sign in. The first letters show the day after.

If it says "Page not found" after signing in, the Worker's log in the dashboard says what is wrong with the token, such as another AUD tag. To turn the page off, empty both settings and deploy. If you delete the Access application, a new one gets another AUD tag.

## Releases

Each push to `main` that passes the tests becomes a new version, without a person. [`ci.yml`](.github/workflows/ci.yml) does that on GitHub, in this order:

1. **worker**, **test** and **server** run the [tests](#tests-on-a-mac-or-on-linux). Everything that is released waits for all of them. Pull requests stop here.
2. **version** decides what to release: a new version, a version that has its tag but may not be published, or nothing if the commit is part of a newer release.
3. **build** compiles a new version from scratch on a Mac while the tests run, and passes the app on in a ZIP made with `ditto`. It receives no secrets.
4. **sign**, on another Mac, [signs and notarizes](#developer-id-and-notarization) the app and disk image, checks both downloads and makes their checksums.
5. **verify** checks the downloads again with Apple's tools, on a Mac without secrets.
6. **release** makes a [GitHub Release](https://github.com/rplaurie/rolltop/releases) with the disk image, the zip for updates, their checksums and the titles of the commits since the last one, and tags the commit. Only this job can change the repository.
7. **prepare** gets those files from GitHub, checks the live version, finds out whether there are [new migrations](#migrations) and writes the release notes. Until publishing is [set up](#set-up-publishing), it says so, and the run ends here.
8. **feed** verifies the files from GitHub on a Mac and signs the update feed for them.
9. **publish** builds the Worker and download page with those same files, applies new migrations, then deploys the Worker and offers the zip to installed apps.

For a version that has its tag already, **build**, **sign** and **verify** are skipped, and the files on GitHub are published.

**Only Macs can verify.** **release** and **publish** run on Linux, where Apple's tools don't exist. So the Mac before them passes on one line with the commit, the version and the SHA-256 of each file it has verified, as an output of its job. The files themselves travel as artifacts, which another job of the run could replace, together with the checksums in them. `scripts/check-downloads.sh` therefore compares them with that line, and stops if it is missing or a file differs. On a Mac it ignores the line and always asks Apple's tools, and `bun run deploy` never passes one on.

**Versions.** The next version is always higher than the last tag and than the version that is live, which has no tag if it was [published by hand](#release-an-update-by-hand). The workflow takes the higher of the two and raises its last number: after the tag `v0.1.3`, with 0.1.5 live, comes 0.1.6. It never commits that. `main` keeps the version in `core/Cargo.toml`, which is used as it is only if it is higher than both. For a version such as 0.2.0, run `scripts/set-version.sh 0.2.0` and push that. Don't push tags like `v0.2.0` yourself.

The live version is the one in the [update feed](https://rolltop.dev/download/appcast.xml). If the feed can't be read, the run stops instead of guessing; run its failed jobs again later. Only a 404 means that nothing is published yet.

**Running a release again.** Once a commit has its tag, it keeps that version, and another run finishes what the first one didn't. **publish** replaces the live files only with a higher version, or with the same build of the same version: the feed has the signature of the live zip, which has to fit the zip on GitHub. **prepare** checks that first, and **publish** again right before the deploy. If someone publishes the same or a higher version by hand during a run, the run stops. Before there is a tag, "Re-run all jobs" then chooses a higher version. After that, the next push does.

**One at a time.** A release that has started is never cancelled. Commits pushed in the meantime go together into the next one, and GitHub shows the runs between as cancelled. Running a workflow again doesn't release its commit twice. Do that only while no other run waits, because it would take the waiting run's place.

**Text.** The titles of the commits are what users read in the update window, without those that `bun run publish` makes, followed by `app/Resources/release-notes.md`. Keep the note about the first signed update through the transition.

**Tools.** `ci.yml` names the runner, Xcode and Rust that the app is built with. Keep them the same as on your Mac. The app needs the macOS 26 SDK.

### Tests on a Mac or on Linux

Macs are for what needs macOS; everything else runs on Linux. Each step in `scripts/test.sh` names its part, and the script stops if one doesn't, or if `ci.yml` leaves out a part:

| Part | Job | What it tests |
|---|---|---|
| `worker` | **worker**, on Linux | Builds the Worker and the download page, for the two parts with a server. No release uses them. |
| `linux` | **test (linux)** | The crates in `core/` and `server/`, the licences, and the scripts for releases and publishing |
| `linux-server` | **test (linux-server)**, after **worker** | The server and the clients in `core/`, against `cf dev` |
| `mac` | **test (mac)** | The app, its bundle, disk image, updates and signature |
| `mac-server` | **test (mac)**, at its end | The app's suites named `…ServerTests`, against `cf dev` |

**test (mac)** starts at once. The disk image test uses a stand-in app, so it runs while Rust and Swift compile. Once Swift has built the tests and fetched Sparkle, the update tests and two Swift test processes run together on the same Mac.

The window tests in `RolltopTests` take turns with the keyboard. They have a main thread of their own so the editor and model tests can run at the same time. Both processes use the same compiled tests. One selects `RolltopTests` and the other skips it, so new test targets are included automatically. SwiftPM locks its build directory even with `--skip-build`, so one process gets a temporary clone of that directory.

Only the last part waits for the Worker. It runs the app's server tests using the original build directory.

Two crates are tested on both. `rolltop-client` asks macOS whether to trust a server and waits for sockets with its `poll`, and `rolltop-vault` has SQLite write to the disk in macOS's own way. `mac_tests` in `scripts/test.sh` names those tests. The Mac runs exactly these, and Linux all others, so a new test runs on Linux unless it is on the list.

The Mac also runs the scripts that people use on theirs, with macOS's own Bash 3.2 and BSD tools. All scripts have to work with those.

### The disk image

People download `Rolltop-<version>.dmg`. Its window shows Rolltop and the Applications folder, to drag the one onto the other. Installed apps update themselves with the zip instead, which has the same build of the app and doesn't have to be mounted on every user's Mac.

`scripts/make-dmg.sh` makes the image and then checks it: `hdiutil verify`, the app against the original, its signature and the layout. It needs no screen and never controls Finder, so it also runs on GitHub. The first run downloads two pinned Python libraries, `ds_store` and `mac_alias`, which write the layout.

- `scripts/lay-out-dmg.py` has the size of the window and the places of the icons.
- `scripts/draw-dmg-background.swift` draws the picture behind them, `app/Resources/dmg-background.tiff`. Run it after changing it, and commit the picture. Finder writes the icons' names in black on it, also in dark mode, so it has to stay light.

No test sees the window. After changing the layout, run `scripts/package-app.sh` and open the image in `build/`.

Public releases include a signed and notarized image. For a local build, see [Developer ID and notarization](#developer-id-and-notarization).

### Pause releases

```sh
gh variable set RELEASES --body paused
```

Pushes are then only tested. A release that is already running goes on; cancel it on GitHub if you have to. To go on, run `gh variable delete RELEASES`. The next push releases everything since the last version, or run the last workflow again with "Re-run all jobs".

To stop only publishing, delete one of its secrets. Versions then still appear on GitHub.

### Set up publishing

Do this once, after the [first deploy](#deploy-the-worker) and after [making the key](#make-the-key) and committing `app/Resources/update-key.txt`. Whoever has these secrets can install anything on users' Macs, so only `main` may use them. Anyone who can push to `main` can use them too.

1. On GitHub, open Settings > Environments and create `release`, or open it if a push has made it already. Under "Deployment branches and tags", choose "Selected branches and tags" and add only the branch `main`. Do this before adding a secret.

2. Use one Cloudflare API token for deployment and migrations. Give it the Workers Editor role for the `rolltop` Worker and [D1 Write](https://developers.cloudflare.com/api/d1/methods/query/) for the account that owns the database. If you change the Worker's domain, deploy from your Mac with Zone > Workers Routes > Write for the old and new zones.

3. Add the secrets. `gh` prompts for each value without putting it in your shell history.

   ```sh
   gh secret set CLOUDFLARE_API_TOKEN --env release
   gh secret set CLOUDFLARE_ACCOUNT_ID --env release
   gh secret set SPARKLE_PRIVATE_KEY --env release
   ```

   `SPARKLE_PRIVATE_KEY` is the private key that you saved in your password manager.

From then on, don't use `bun run publish` or `bun run deploy`. They would replace the released version with the one from your Mac.

### Migrations

Add a numbered SQL file to `server/migrations/` and push it with the Worker change. D1 records migrations by filename, so keep existing files unchanged. The current Worker must keep working after the migration, even if the new deployment fails. Add new tables or columns before relying on them.

The **prepare** job compares the SQL files with the Git tag for the version served by the live update feed. If they match, **publish** skips D1. If new files were added, or if there is no feed or no such tag, it checks the configured database for pending migrations after the build. It applies only pending files and verifies that none remain before deploying. Editing or removing a migration from the live tag stops publication.

If a migration fails, the old Worker stays live. Fix the cause and retry publication. D1 skips files it already applied, including when the migrations succeeded but deployment failed. No manual approval or GitHub variable update is needed.

## Updates

Rolltop updates itself with [Sparkle](https://sparkle-project.org), once there is a key to sign updates with. "Check for Updates…" in the Rolltop menu looks for a new version. At the second launch, Sparkle asks whether it may also look once a day. Until the user agrees, the app sends nothing. A check asks the Worker for `/download/appcast.xml` and says only which version of Rolltop and Sparkle asks.

The public key is in `app/Resources/update-key.txt`, and only there. Without that file, the app is built without updating and has no menu item. The private key is in the login keychain of whoever made it and, once [publishing](#set-up-publishing) is set up, in a secret on GitHub that only `main` can use. Apps accept an update only if that key has signed both the feed and the zip, and if the version isn't older. `scripts/embed-sparkle.sh` has the settings and the reasons for them.

Now and then macOS doesn't list an open app for some milliseconds, and Sparkle then takes Rolltop for closed. `UpdateRestart.swift` finishes the update in that case: Rolltop quits the usual way, and opens again.

### Make the key

Do this once, from the repository root:

1. Build the app, which also downloads Sparkle's tools:

   ```sh
   bun run build
   ```

2. Make the key. It goes into your login keychain as "Private key for signing Sparkle updates":

   ```sh
   app/.build/artifacts/app/Sparkle/bin/generate_keys
   ```

3. Save a copy of the private key in your password manager, and then delete the file:

   ```sh
   (umask 077 && app/.build/artifacts/app/Sparkle/bin/generate_keys -x ~/rolltop-update-key.txt)
   rm ~/rolltop-update-key.txt
   ```

   **If this key is lost, installed apps can't be updated any more.** Everyone then has to download Rolltop again by hand. Whoever else gets it, and can also change what the Worker serves, can install anything on users' Macs.

4. Write the public key to its file, and commit that file:

   ```sh
   app/.build/artifacts/app/Sparkle/bin/generate_keys -p > app/Resources/update-key.txt
   ```

Versions from before that have to be replaced by hand once.

### Release an update by hand

Only while [publishing on GitHub](#set-up-publishing) isn't set up:

1. Run `git pull`, which also gets the tags of the releases on GitHub.
2. Say what is new in `app/Resources/release-notes.md`, which the update window shows.
3. Run `bun run publish` with the [local profile](#developer-id-and-notarization) set up. macOS asks whether `generate_appcast` may use the key. It stops before the deploy if installed apps wouldn't accept the update.
4. Push the commit "Release <version>" that it made.

`bun run publish` takes the highest of the version in `core/Cargo.toml`, the published one and the last tag, and raises its last number, also if you have just raised it yourself. It stops if it can't read the update feed, because it wouldn't know the published version. To choose a higher version, name it first: `bun run publish 0.2.0`. Every real publish uses the `rolltop` Keychain profile by default. To use another, pass `--notarize PROFILE`. Neither `--sign` nor `--identity` skips notarization.

It commits only the files with the version, on the current branch, and only after the deploy. It never pushes or tags. If something fails, or you press Ctrl-C, it puts those files back. A deploy that seems to have failed may have gone through; just run the command again.

If only the Worker has changed, `bun run deploy` is enough. It needs the packaged files of the version in `core/Cargo.toml`, which a dry run or a failed publish replaces. To make them again, run `scripts/package-app.sh --notarize rolltop`, or `ROLLTOP_SAME_VERSION=1 scripts/package-app.sh --notarize rolltop` if that version is published already.

### Developer ID and notarization

Every public download requires a Developer ID signature and a stapled Apple notarization ticket. [The verifier](scripts/verify-downloads.sh) checks the disk image and the app inside both the image and the update ZIP. GitHub Releases and Worker builds reject packages that fail verification, including previously built files. On Linux, they take only the files that a Mac has verified in the same [run](#releases). Local deploys always rebuild the Worker so they cannot reuse unchecked assets.

Ordinary builds and tests sign ad hoc and need no Apple account. With a Developer ID Application certificate and its private key in the login keychain, run these from the repository root.

```sh
security find-identity -v -p codesigning
bun run build --sign
scripts/package-app.sh --sign
bun run publish --sign --dry-run
```

These contact Apple's timestamp service without submitting the app for notarization. The scripts require a valid Developer ID Application identity for team `43JD98Y785`. If there are several, replace `--sign` with `--identity FINGERPRINT`, using the 40 hexadecimal digits from the first command. A missing or ambiguous identity stops the build. The Sparkle update key is separate. To test packaging without signing a feed, use `ROLLTOP_UNSIGNED_UPDATE=1 scripts/package-app.sh --sign`.

For public distribution, set up a local Keychain profile once, following the prompts. The last two commands below are alternatives. The first makes the downloads locally. The second raises the version and publishes them.

```sh
xcrun notarytool store-credentials rolltop
scripts/package-app.sh --notarize rolltop
bun run publish
```

`--notarize` implies signing and also accepts `--identity FINGERPRINT`. It uploads to Apple, so it cannot be combined with a publish dry run. The scripts [sign from the inside out](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac), submit a temporary ZIP, require Apple to accept it, and staple the ticket to the app. Both downloads come from that app. The disk image then gets its own signature, timestamp, [notarization and ticket](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution). The scripts verify the signature, team, runtime, timestamp, ticket and Gatekeeper assessment of each app copy and check the disk image before signing the update feed.

#### Signing on GitHub

The signing credentials are [secrets of the `rplaurie` organization](https://docs.github.com/en/actions/how-tos/write-workflows/choose-what-workflows-do/use-secrets#creating-secrets-for-an-organization), so its other apps can use them too. Only an owner of the organization can set them.

Unlike the secrets in the `release` environment, they aren't limited to `main`: anyone who can push any branch to a repository with access can use them. Give write access only to people who may sign as this team. Pull requests from forks don't get them.

1. In Keychain Access, under My Certificates, select only this team's Developer ID Application identity with its private key. Export it as a password-protected .p12 outside the repository. For notarization, create a team API key in App Store Connect and save the .p8 outside the repository. Use the key ID and issuer ID from App Store Connect.
2. Store the Base64 contents of the .p12, its password and the API key as separate secrets. `gh` needs the `admin:org` scope for this, which `gh auth refresh --scopes admin:org` adds. Enter the requested values at the prompts.

   ```sh
   base64 -i /path/to/Rolltop.p12 | gh secret set DEVELOPER_ID_P12 --org rplaurie --visibility all
   gh secret set P12_PASSWORD --org rplaurie --visibility all
   gh secret set NOTARY_PRIVATE_KEY --org rplaurie --visibility all < /path/to/AuthKey.p8
   gh secret set NOTARY_KEY_ID --org rplaurie --visibility all
   gh secret set NOTARY_ISSUER --org rplaurie --visibility all
   ```

   Without `--visibility`, only private repositories get a secret, and this one is public. To give access to some repositories only, replace `--visibility all` with `--repos rolltop,<other>`. Don't set a secret with the same name in this repository, because GitHub would use that one instead.

3. Keep the originals in secure storage and remove temporary exports. Never put credentials in logs, caches or artifacts. Only the signing step receives these secrets. It imports the identity into a [temporary runner keychain](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications), checks the [Apple Developer ID G2 intermediate](https://www.apple.com/certificateauthority/), and removes the keychain and temporary files on exit. A missing secret or failed check stops the release. A retry for an existing tag uses the files already on GitHub.

#### The first signed update

Keep the existing Sparkle EdDSA key through the change of signing identity. The first signed version may prompt for the login password to read “Rolltop vault key”. After a denial, allow access and choose Try Again. If the old account item couldn't be migrated, sign in again. Later versions signed by the same team should retain access. Sparkle still lets the user choose when to install.

Run `scripts/test-signing.sh` for the packaging order and failure cases without credentials. With the identity installed, `scripts/test-updates.ts --developer-id` tests both transitions in temporary stand-in apps. To test the first public release, download the notarized disk image in a browser on a clean Mac, drag the app to Applications and open it. In a disposable macOS user account, start with an ad hoc version, sign in with a disposable account and make a note. Install the signed update through Sparkle, check the note and sign-in after any Keychain prompt, quit and reopen. Repeat with a second signed update. Keep real vaults out of these tests.

An app that was opened in the disk image, or in the Downloads folder without being moved, can't update itself, because it runs from a read-only place. "Check for Updates…" then says so, and to move it to the Applications folder. The daily check says nothing.

## The window

The window has two panes. The navigation pane has the search field, All Notes, Recent Notes (the 20 most recently edited), the folders, and the mailbox with the Inbox, Drafts and Sent. The row below them has an icon for the [sync](#sync) status, if there is an account, and a button that opens [Settings](#settings). The main pane lists the notes or letters of what is selected there, with the dates they were created and edited. A folder lists only the notes directly in it.

Clicking a note opens it in place of the list. The back button or ⌘[ saves it and returns to the list, at the same place. So does a click on the selected row of the navigation pane; a click on another row saves it and shows that row's list.

The control at the top right of the list, or View > Sort By, sorts by last edited, date created or title. Choosing the current one again reverses the order. One choice applies to All Notes and every folder. Recent Notes always has the newest edit first, and search results the best match.

“Move to” in a note's context menu, or in the File menu, puts the note in another folder, in a new one, or in no folder (All Notes). It does the same with a draft, which becomes a note.

Drag a note, a draft or a folder onto a folder to move it there, or onto All Notes to move it to the top level. A closed folder opens when a drag stays over it.

### More windows

“Open in New Window” in the context menu of a note, a letter or a draft shows it in a window of its own, and “Reply in New Window” (⌥⌘R) answers a letter in one, so that the letter can be read next to it. A note is open in one window at most: whatever would open it again, such as a click in another window's list, brings that window to the front instead. The new window begins with the sidebar closed, and can do what the first one does: with the sidebar open, it goes to other folders and notes without changing what the other windows show. Each window has its own folder, open note, search, sort order, focus mode and undo steps. The text size and everything in Settings are the same in all. Commands in the menus are for the window in front.

[`NotesStore`](app/Sources/RolltopNotes/NotesStore.swift) has what the windows share: the vault, the folders and the letters. Every way to open a note goes through its `bringForward`. [`NotesModel`](app/Sources/RolltopNotes/NotesModel.swift) is one window's state, and [`AppModel`](app/Sources/RolltopNotes/AppModel.swift) has all of them.

- **A note that is deleted, moved or renamed in another window's list** changes in its own window as if another Mac had done it. The window saves first. A new name is one undo step there, and the cursor and the scroll position stay.
- **A closed window has no open note or unsent letter.** The first window lets go of both when it closes, and shows its list when it opens again. The letter stays as a draft.
- **Each window can have a letter that the user writes.** “Send…”, “Reply” and “New Letter” begin it in the window that they were chosen in. If it covers a note that the user opens from another window, the letter closes as usual and stays as a draft. [`LetterComposers`](app/Sources/RolltopNotes/LetterComposers.swift) has them all.
- **A draft is open in one window at most,** and so is the answer to a letter. Otherwise two windows would save over each other, or send it twice. A letter to read also comes to the front instead of opening twice, except while an answer covers it.
- **A window that was opened to write a letter closes with it,** unless the user has gone to something else in it, or it is the only window.
- **Locking, signing out and quitting** save every window first. Locking then closes all but the first one, which has the lock screen. They don't come back after unlocking.
- **macOS keeps the titles and places of windows on the disk,** outside the vault. So no window is named after its note: they are “Rolltop”, “Rolltop 2” and so on. Further windows don't open again at the next launch, and there are no tabs, whose names would all say the same.
- **Opening one comes in steps,** because AppKit takes longer to make the toolbar's buttons than it takes to make everything else: first the window, then the text, then the rest. See `Opening` in [`MainWindow`](app/Sources/Rolltop/MainWindow.swift).

### Shortcuts

| Shortcut | What it does |
|---|---|
| ↑, ↓ and Return | Choose and open a note in the list |
| ⌘[ | Close the note |
| ⌘N, ⇧⌘N | New note, new folder |
| ⌥⌘N | New letter |
| ⌘⌫ | Delete the note or letter, or the folder if the navigation pane has the focus |
| ⌘F | Search all notes; Return or ↓ goes to the results |
| ⇧⌘D, ⌘R | Write a letter from the note, answer the letter |
| ⌥⌘R | Answer the letter in a new window |
| ⌘L | Lock Rolltop, if the lock is on |
| ⇧⌘F | Focus mode: only the text, centred in the window. Esc leaves it. |

## Writing

Notes and letters are stored as Markdown, but the editor shows only formatted text: no `#`, `**`, backticks or link addresses, also not in the line with the cursor. Opening a note never changes it, and an edit changes only the Markdown of the lines it touches.

| Type | To get |
|---|---|
| `# `, `## `, … at the start of a line | A heading. The first line of a note is always its title. |
| `- `, `* `, `+ ` or `1. ` | A list. Return goes on with it, and in an empty item ends it. Tab and ⇧Tab change the level. |
| `> ` | A quote |
| `**bold**`, `*italic*`, `<u>underlined</u>`, `~~struck through~~`, `` `code` `` | That formatting |
| `[text](address)` | A link. Its address shows when the pointer is on it, and ⌘-click opens it. |
| ```` ``` ```` and Return | A block of code. Return in an empty last line ends it. |
| `---` | A line across the page |

Marks are normal text until the last one is typed. Then they become formatting, and ⌘Z right after that turns them back into text. Text like `2 * 3` stays as it is, and if other Markdown apps would take it for formatting, it's stored with a backslash.

⌘B, ⌘I, ⌘U and ⇧⌘X (strikethrough) format the selection, the word at the cursor, or what is typed next. ⌘K adds a link, or changes or removes the one at the cursor. ⌘1 to ⌘3 make a heading and ⌘0 makes body text. The toolbar and its style menu have these too, and show what is on at the cursor. Backspace at the start of a heading, list item or quote first makes it a normal line. Home and End go to the beginning and end of the paragraph, and with Shift they select up to there.

Copying puts formatted text on the pasteboard for other apps, and Markdown for Rolltop and plain text fields. Pasted Markdown becomes formatted text.

Notes from other apps can also have headings with a line of `===` or `---` below their text. They show as headings, and an edit in one writes it with `#`. So `---` is a line across the page only if there is no text directly above it; Rolltop writes `***` where it has to be one. A block of code in a quote needs the marks of the quote on each fence.

Tables, footnotes and HTML other than `<u>` have no formatting, so their marks show as text. An image shows its description, as a link. **A line of more than 8,000 characters has no formatting inside it and shows its marks,** because someone could send a letter that would otherwise freeze the app.

[`MarkdownDocument`](app/Sources/RolltopEditor/Markdown/MarkdownDocument.swift) holds the Markdown and says how it shows, and every edit goes through it. The text view only has what is on screen. [`MarkdownText`](app/Sources/RolltopEditor/Markdown/MarkdownText.swift) turns Markdown into formatted or plain text outside the editor.

### Spelling

Misspelled words in notes and in letters being written have red dots under them. Code, emoji shortcodes and other people's letters aren't checked. Settings turns this off, and so does Check Spelling in the text's context menu. While it is off, macOS's automatic spelling correction is off in Rolltop too.

The checker is the one built into macOS. It runs in a process on this Mac, and we saw no network connection while it checked, but Apple doesn't guarantee that it never sends anything, such as usage statistics. Rolltop asks it not to remember what is typed, with an option that Apple doesn't document, and to let go of a note when it closes or the notes are locked.

The checker would save the words it is taught in a plain file, `~/Library/Spelling/LocalDictionary`, so Rolltop's own Learn Spelling keeps them in the vault instead, encrypted. They stay on this Mac and aren't synced, and other apps don't know them. The system's spelling panel, which has a Learn button of its own, isn't available in the text. [`Spelling`](app/Sources/RolltopEditor/View/Spelling.swift) documents it.

## Accounts

Writing notes needs no account. The Account tab of Settings, and the Account menu in the Rolltop menu, open a window for signing up, signing in, changing the password and signing out. Its text grows with the notes' text size.

Signing up shows the recovery key before the account exists, and asks for three of its words before creating the account. Closing the window or quitting before that creates nothing. The words are only ever in memory, unless the user copies or prints them.

A new password needs at least 10 characters. The Rust core checks that (`NEW_PASSWORD_MIN_CHARS` in `core/rolltop-client/src/password.rs`), and only when a password is set.

The name and password fields are marked for password managers. Without an Apple Developer account the app can't be linked to the website, so macOS doesn't suggest the right login by itself. The address isn't marked, and is always typed by hand. Rolltop keeps it on this Mac for the user's letters, [encrypted with the account](#where-notes-are-stored).

### How much is used

For someone who is signed in, the Account tab of Settings says how much of the account's storage is used and how fast it grows, and how many letters they have sent. An account can send 100 letters a day, whatever their size and however old the account is. A letter counts once, when the server has accepted it, however many Macs it goes to and however often the app has to try. What is used comes back bit by bit, one letter about every 14 minutes, and not at midnight. Letters over the limit wait on the Mac, and go out by themselves.

The app asks the server for these numbers when the tab opens and when the user comes back to it, with `POST /account/usage`. The answer is only numbers, and only about the caller's own account. The storage is the number that the server compares with the quota, and the letters are worked out from the counter of their rate limit. So the server stores nothing new for this, except how often an account asks: 120 times an hour at most. The app keeps the last answer in memory until it quits, and never writes it to disk. Without a connection, the tab says that the numbers are from earlier. If the server is too old to know the request, the lines aren't there. [`UsageModel`](app/Sources/RolltopNotes/UsageModel.swift) and [`usage.rs`](server/src/usage.rs) have the rest.

## Sync

`rolltop_sync::sync` pulls account records and pushes local changes. It saves progress in the vault, including the exact ciphertext of any unanswered push. On first sync, local and account notes are combined.

If the account gets a new vault on the server, every Mac sends its notes again, and those that several Macs have stay one note.

When two Macs edit a note offline, the newer text stays in the note and the other becomes a conflict copy beside it. An edit survives a concurrent deletion. The app marks conflict copies in the note list and above their text. The [merge rules](core/rolltop-sync/src/lib.rs) cover clock differences, folder moves and server restores.

[`SyncModel`](app/Sources/RolltopNotes/SyncModel.swift) decides when the app syncs: at launch, a few seconds after typing stops, when the Mac wakes up or goes online, for Sync Now in the Account menu, and when another Mac has changed something, and for at most 1.5 seconds when quitting. After errors it waits longer each time, from 5 seconds up to 5 minutes, or as long as the server says. Without an account it sends nothing and shows nothing.

A new account has room for 2 MB, and for 1 MB more each day, up to 100 MB. Until everything fits, the core sends what does, starting with deletions, folders and contacts, and then the notes that were edited last. Letters come after the notes, and those from others may take up at most half of the room, so that nobody can keep someone's notes from syncing by writing to them. Only the Macs can keep that rule, because the server can't tell a letter from a note. The rest stays on the Mac, which tries again when the room grows, or once an hour while the whole server is full. The status in the sidebar then says how much is stored and how many changes are only on this Mac.

[`SyncStatusView`](app/Sources/Rolltop/SyncStatusView.swift) shows how syncing is going as an icon at the bottom of the sidebar, with the state in a few words as its tooltip. If the user has to do something, such as sign in again, it is a warning sign on a colored background. A click opens a popover with what the state means, how much is backed up and how many changes wait, for example "1,204 notes and 12 folders backed up, 3 changes waiting". A note, folder or letter counts as backed up only if the server has confirmed it just as it is now, so one that was edited since doesn't. Drafts count as letters. Deletions and changed contacts wait like any other change. `Vault::backup` counts all of it at once, without decrypting anything, and only the open popover asks for it, once a second.

The open note takes in a synced text as one step for undo, with the cursor and the scroll position kept. If it has unsaved typing, that stays, and the synced text becomes a conflict copy. An open draft does the same.

`rolltop_client::Live` keeps a WebSocket open on which the server says that another Mac has pushed something, or that a letter has arrived. The message has no content; the Mac then syncs as usual. Swift uses it as `LiveConnection`. It connects again by itself after a lost connection, and each time reports that there may be news, since some may have been missed. [`rolltop_wire`](core/rolltop-wire/src/lib.rs) documents the protocol.

`scripts/test-server.sh` exercises two vaults against a temporary local Worker. To run longer offline simulations, use `cd core && ROLLTOP_SYNC_SECONDS=120 cargo test -p rolltop-sync --test random_edits -- --nocapture`. Set `ROLLTOP_SYNC_SEED` to replay a failed scenario.

## Letters

Choose "New" in the Inbox, Drafts or Sent to start with a blank page. File > New Letter (⌥⌘N) works from the desk too. To start with a note, choose "Send…" on it. This copies its text into a letter with the note's title as a heading. Changing the letter never changes the note.

The letter opens in the main pane with three buttons at the bottom right. Its first line is ordinary text unless you make it a heading. The lists show that heading as the title, or the start of the text if there’s no heading.

Whom it goes to always stands above the text, as on paper: the name, and the address below it on as many lines as it needs. Return begins a new one. Rolltop leaves out all spaces and line breaks when it compares addresses, but not commas. An answer shows whose letter it answers. If letters are off on this Mac, Send asks for the password there too. Rolltop knows the user's own address from signing in, and never asks for it here. Without an account there is a way to sign up or sign in instead. [`PrivateTextField`](app/Sources/RolltopEditor/View/PrivateTextField.swift) keeps macOS from learning, suggesting or changing anything in the name and address.

Everyone the user has written to or got a letter from is a contact. While the user types a name, the contacts that have it show below it: ↓ and Return, or a click, choose one. The address book icon beside the name opens [all of them](app/Sources/Rolltop/ContactsSheet.swift), with a search through names and addresses. A small check mark after the address says that it's one of a contact. Changing a contact's name or address makes the letter one to someone new.

A contact has the address that the user typed when they first wrote to them, encrypted in the vault like everything else. The server only gets a hash of it with the name. For people who have only written to the user, it's [the one in their letter](#the-writers-address), once Rolltop has checked it. An address that the user typed is never replaced by one from a letter. It's “not known” if it isn't checked yet or isn't true, if the letter came from an older version, and for contacts from before Rolltop kept it. Letters reach them without it. Typing it once, in its place, adds it when that letter is sent.

The first letter from someone whom the user hasn't sent one before has a small info icon after the name, in the Inbox and above the open letter. Its tooltip says “This is your first letter from this sender”. The contact remembers which letter that was, so the icon doesn't move to the next one if it is deleted. Contacts from before Rolltop kept this have none.

- **Send** (⌘↩) sends the letter at once. If something is missing, it says what and puts the cursor there. Then the letter closes and is in Sent, where one that is still waiting shows why. If nobody has the name and address, a notice says so, whatever the user is doing by then, and opens the letter again to correct them.
- **Save Draft** (⌘S) puts it in Drafts. Going elsewhere, locking or quitting does the same with a changed letter.
- **Discard** (⇧⌘⌫) deletes it with its draft, and asks first if the user has typed something.

Drafts are records of the vault, and sync like notes, with conflict copies if two Macs edit the same one. The server can't tell them from notes. Writing them needs no account. A draft of an answer remembers which letter it answers. Whom any other letter was for is only kept in memory, until the notes are locked, the user signs out or Rolltop quits. Moving a draft to All Notes or a folder makes a note of it, titled "Untitled Letter" if it had no title. Sending a draft deletes it, unless another Mac has changed it meanwhile. Search finds neither drafts nor letters. [`drafts.rs`](core/rolltop-vault/src/drafts.rs) has the rules, also for older versions of the app, which keep drafts but don't show them.

The Rust core sends and receives letters. [`LettersModel`](app/Sources/RolltopNotes/LettersModel.swift) decides when the app exchanges them with the server, and has the number of unread letters. While someone is signed in and the notes are unlocked, [`DockBadge`](app/Sources/Rolltop/DockBadge.swift) shows that number on the Dock icon. [`DockIcon`](app/Sources/Rolltop/DockIcon.swift) draws it, because macOS has no setting for the colour of its own badge. The Inbox, Sent and the contacts are records of the vault, so they sync like notes. Letters can't be edited. Reading or deleting one shows on the user's other Macs, and the other person isn't told.

A Mac's private letter keys, its sessions and letters that haven't been sent are in a table of the vault that never syncs. They belong to one account: signing out keeps them, and another account on the same Mac gets its own. A Mac asks for the password once to turn on letters, which signing up or in already covers until the app quits.

A letter is encrypted once, with a random key of its own, and the server stores it once. Each of the recipient's Macs gets that key through its own Signal session, with a hash that ties it to exactly this letter. The server deletes the letter when the last of them has it, or after 90 days. [`rolltop_wire`](core/rolltop-wire/src/lib.rs) has the format and what a Mac checks before it saves anything.

### The writer's address

Every letter has the text, and the name and address of who wrote it, like the return address on an envelope. All of that is in the encrypted part, which is padded, so the server can't read it or tell it from the size. Whoever gets the letter sees the name and address. There is no setting for this, and signing up says so. Letters that were waiting to be sent when Rolltop was updated get the address if no attempt may have reached the server. Otherwise they go out as they were written. Older versions of Rolltop can read letters with an address and don't show it.

Anyone could write another person's name and address into a letter. So Rolltop looks them up on the server, as it does for a recipient that the user types, and believes them only if they lead to the account that sent the letter. The contact then gets the address, and the name counts as confirmed. Until then, nothing shows the address. It is only in the part of the vault that never syncs, and one that isn't true is deleted.

The letter shows at once, and the check comes after it: one for each contact, not for each letter, and at most 5 in an hour on a Mac, because writing to someone new needs the same lookups. Without a connection it waits. After a false address, Rolltop checks nothing more from that account for a day. The server learns the hash of the name and address that are looked up, as for any recipient. If they are true, it has that hash already, and has just delivered a letter from that account. [`claims.rs`](core/rolltop-letters/src/claims.rs) has the rules.

[`rolltop_letters`](core/rolltop-letters/src/lib.rs) documents what a letter contains, what happens after a lost connection, what a letter costs, and the limits. To try it with several accounts, run `scripts/test-server.sh`.

## Export

"Export Everything…" in the Account tab of Settings saves all notes, letters and drafts as Markdown files in one .zip file. It works without an account and offline, but not while the notes are locked. **The file isn't encrypted**, which the app says first: anyone who gets it can read it.

This is on purpose. The export is a copy that users make for themselves, to read their notes without Rolltop or to take them to another app. It isn't Rolltop's backup and isn't a way to share: the vault, everything that syncs, and any backup or sharing in Rolltop must be encrypted. Rolltop makes an export only when the user asks for one, and never sends it anywhere. Once it is saved, Rolltop no longer protects it: a folder that syncs, such as one in iCloud Drive, uploads it, and Time Machine copies it, like any other file.

What is in it:

- `Notes/` has the notes in their folders, also the empty ones, each exactly as it is stored. The files have the notes' dates.
- `Inbox/` and `Sent/` have the letters, with whom they are from or to and when above the text. Letters that are still on their way are in `Sent/`, marked "(not sent)", also those of an account that has been signed out of.
- `Drafts/` has the letters that the user is still writing, each with when it was edited last above the text.
- The account, its password and token, all keys, contacts' addresses and accounts, and the settings aren't in it, so it can't replace a backup of the vault and its key.

File names come from the titles, changed where macOS or Windows couldn't store them. Names that are taken get a number. [`Exporter`](app/Sources/RolltopNotes/Export/Exporter.swift) writes the .zip file in a private temporary folder on the same disk, and only a complete one takes its place. No other readable copy reaches the disk. The finished file is for its owner only, on disks that have permissions; many USB sticks don't.

If the export fails or is cancelled, or if Rolltop quits, the unfinished file is deleted, and a file that was to be replaced stays as it was. Locking the notes stops the export the next time it reads from the vault. If everything has been read by then, the file is still completed. Only a crash, a forced quit, a power failure or a disk that is unplugged can leave the unfinished file in that temporary folder.

## Printing

Print… in the File menu prints the open note or letter as it looks in the editor, without Markdown marks and in black on white. Words that aren't saved yet are printed too, and printing never changes the note. Letters have whom they are from and to and when above the text. The print panel has Rolltop's own options for the title and the page numbers, which are kept in `UserDefaults`. Everything else, such as the paper, its margins and saving a PDF, is macOS's.

**What is printed isn't encrypted.** Rolltop writes no files for it, but macOS does: its print system keeps the pages of a job on the disk, possibly for a while after they are printed, and may send them to the printer over the network without encryption. The print queue, and often the printer, show the title of the note as the name of the job. A saved PDF can be read by anyone who gets it, unless it is given a password in macOS's save panel. If the notes are locked while the print panel is open, Rolltop closes it; a job that has already begun goes on.

[`PrintLayout`](app/Sources/RolltopEditor/Printing/PrintLayout.swift) makes the pages with Core Text, off the main thread before the panel opens. [`PrintView`](app/Sources/Rolltop/Printing/PrintView.swift) hands them to macOS.

## Where notes are stored

The app keeps its notes in `~/Library/Application Support/Rolltop/vault.sqlite`, encrypted with a random key it makes on first launch. The key is in the login keychain as "Rolltop vault key" (service `com.rolltop.app`). Without that key the notes can't be read, so back up both or neither.

Signing up for an account keeps that key, and stores it on the server encrypted. Signing in on another Mac encrypts the notes there again with the account's key. Meanwhile the new key is also in the keychain as "Rolltop next vault key"; if the app is interrupted, the next launch finishes or undoes the change. Rolltop reads the current key once at launch. Creating or replacing a key also reads it back before relying on it.

The file `account` beside the vault holds the signed-in account with the user's name and address, encrypted with a key made from the vault key. Only the user can read it. Each sign-in has a random number inside the encrypted file that must match `account-state`. Both files are excluded from backups. Signing out clears that number and removes the account file. Putting back an old account file alone cannot undo sign-out. Someone who restores both files and has the vault key can still use a token until the server rejects it. Signing out works offline, so the server may not hear about it.

An account file from before Rolltop kept the user's address counts as signed out: sign in again. So does the “Rolltop account” item that older versions had in the login keychain. Rolltop tries once to remove it, without a second prompt. The notes and their key stay where they are.

### The lock

Someone with an account can make Rolltop ask for their password when it opens. It is off by default, and Settings turns it on. Lock Now (⌘L) in the Rolltop menu locks at once. The "Rolltop vault key" item then holds the key only encrypted with the password (Argon2id at the cost of signing in, with a random salt), so the same lock protects the account file. Turning the lock on or off leaves that file alone. Unlocking needs no connection. The letter keys are in the vault, so they are locked with it. [`VaultOpener`](app/Sources/RolltopNotes/VaultOpener.swift) documents what happens when a change is interrupted, and [`rolltop_client::lock`](core/rolltop-client/src/lock.rs) the format.

The password is the account's. A new one set on this Mac, or used here to sign in, also becomes the lock's. If it was changed on another Mac, the old one unlocks until then. A forgotten password takes the recovery key and a connection.

Signing out turns the lock off, without a connection or the password: from then on, the notes open without one. If the server ends the session instead, for example because the password was changed on another Mac, the lock stays on. [`AccountModel.signOut`](app/Sources/RolltopNotes/AccountModel.swift) documents what happens when signing out is interrupted.

### Touch ID

While the lock is on, Settings can also let Touch ID unlock the notes. That is off by default, and turning it on takes the password. The lock screen then has a button for it, and always the password too. The prompt never opens by itself. If Touch ID is cancelled, fails or can't be used, for example with the lid closed, the password still works.

A Keychain item that takes a fingerprint would need an Apple Developer account. So the app makes a key in the Mac's Secure Enclave that works only with a fingerprint enrolled at that time, and encrypts the vault key to it. The result is the file `touch-id.json` beside the vault, which only the user can read and which backups are asked to leave out. It is an extra: the Keychain items stay as they are, and losing the file never matters. [`TouchIDUnlock`](app/Sources/RolltopNotes/TouchID.swift) documents it.

Touch ID turns itself off, and the file is deleted, when:

- **the lock changes:** it is turned off, the user signs out or signs in again, the notes move to another account's key, or the password is changed or replaced with the recovery key. The app accepts the file only for the exact lock it was made for, so this also holds if the file can't be deleted.
- **the fingerprints on the Mac change.** The Secure Enclave then refuses the key for good.
- **a fingerprint is accepted, but the file turns out to be damaged,** twice in a row. If the Secure Enclave only refuses to use the key, that may pass, so Touch ID stays on. The password works, and Settings can turn Touch ID off.

The user can then turn it on again with the password.

What Touch ID adds to the limits below:

- Anyone with a fingerprint on this Mac can open the notes.
- The key in the Secure Enclave isn't tied to Rolltop, because the app isn't signed by a known developer. Any program that runs as the user can show a Touch ID prompt with its own text, and gets the vault key if the user agrees.
- The vault key stays the same, and a Secure Enclave key can't be deleted from a list. Someone with an old copy of the file can still decrypt it, with a program of their own, on this Mac and with an enrolled finger, until the fingerprints change. The file is of no use on another Mac.

### What the lock doesn't do

- Someone with the Mac's files and keychain still sees the user's name, the account's random id, and how many notes, folders, drafts and letters there are, with their sizes.
- They can guess passwords as fast as they can run Argon2id, and a right guess is also the account's password. Only a good password helps.
- The vault key stays the same. Copies of the keychain from before the lock was turned on, such as backups, still hold it, and it opens newer copies of the notes too. Remains can also be left on the disk. The same goes for the account's token until that session ends, and for a copy locked with an older password.
- While Rolltop is unlocked, the key and the notes are in its memory.

The random id of the account that the notes were last used with stays in `UserDefaults` after signing out. If the user then signs in to another account, the app asks before the notes join it.

Running any build of the app, `swift run` included, uses this vault; the tests use temporary ones.

The theme, font, text size, paragraph spacing, spelling checks and sort order are ordinary preferences, saved in `UserDefaults`.

## Settings

Settings has two tabs. Changes apply at once, also to open notes and letters.

- **Formatting:** theme, font, text size, paragraph spacing, and whether [spelling](#spelling) is checked. The spacing is a multiple of the text size. It goes between paragraphs and around lists, quotes and code, but not between their rows. "Normal" is the default.
- **Account:** the name and address of whoever is signed in, with [how much of it is used](#how-much-is-used), [the lock](#the-lock) with Touch ID, and the [export](#export).

[`EditorFont`](app/Sources/RolltopEditor/Appearance/EditorFont.swift) lists the fonts. To add one, put its four files and its licence in a folder in `Resources/Fonts`, and add it there, in `scripts/licences.ts` and [below](#third-party-data).

## Licence

Copyright © 2026 Rolltop contributors

Rolltop is free software under the [GNU Affero General Public License, version 3 only](LICENSE) (`AGPL-3.0-only`). It comes with no warranty.

Rolltop also contains work by others, under their own licences. [`licences/app.txt`](licences/app.txt) lists what is in the app and [`licences/server.txt`](licences/server.txt) what is in the Worker and the download page, with the full licence texts. The app's list and the AGPL ship inside the app; the About panel links to both.

`bun run licences` writes both lists from Cargo's dependencies. `scripts/test.sh` fails if they are out of date, or if a new crate's licence isn't known to fit with the AGPL. If a merge or rebase conflicts in them, run it again instead of resolving the conflict by hand.

When the repository has a public address, fill in `repository` in `core/Cargo.toml`. The About panel and the download page then link to it.

## Third-party data

The writing fonts in `app/Sources/RolltopEditor/Resources/Fonts` are unmodified files from their official releases or repositories, in regular, italic, bold and bold italic. Each is under the SIL Open Font License 1.1; the licence sits next to the font files and also ships inside the app.

| Font | Release |
|---|---|
| Source Serif 4, © Adobe | [source-serif 4.005R](https://github.com/adobe-fonts/source-serif/releases/tag/4.005R) (OTF) |
| Inter, © The Inter Project Authors | [inter v4.1](https://github.com/rsms/inter/releases/tag/v4.1) (TTF, from `extras`) |
| IBM Plex Sans, © IBM Corp. | [@ibm/plex-sans 1.3.6](https://github.com/IBM/plex/releases/tag/%40ibm%2Fplex-sans%401.3.6) (OTF) |
| IBM Plex Mono, © IBM Corp. | [@ibm/plex-mono 2.5.0](https://github.com/IBM/plex/releases/tag/%40ibm%2Fplex-mono%402.5.0) (OTF) |
| Literata, © The Literata Project Authors | [literata 3.103](https://github.com/googlefonts/literata/releases/tag/3.103) (TTF) |
| Atkinson Hyperlegible Next, © The Atkinson Hyperlegible Next Project Authors | [atkinson-hyperlegible-next, commit 7925f50](https://github.com/googlefonts/atkinson-hyperlegible-next/tree/7925f50f649b3813257faf2f4c0b381011f434f1/fonts/otf) (OTF) |
| JetBrains Mono, © The JetBrains Mono Project Authors | [JetBrainsMono 2.304](https://github.com/JetBrains/JetBrainsMono/releases/tag/v2.304) (TTF, "NL": without ligatures) |
| Courier Prime, © The Courier Prime Project Authors | [CourierPrime, commit 7fd585a](https://github.com/quoteunquoteapps/CourierPrime/tree/7fd585a2dd4c1612c79b3308e300923d1c13df93/fonts/ttf) (TTF) |
| OpenDyslexic, © Abbie Gonzalez | [opendyslexic 0.91.12](https://github.com/antijingoist/opendyslexic/releases/tag/v0.91.12) (OTF) |

New York and Charter are fonts of macOS. The app uses them from there and doesn't contain them.

The download page uses the regular and bold WOFF2 files from the same Source Serif 4 release, also unmodified. They and their licence are in `server/public/fonts`.

The emoji shortcodes in `app/Sources/RolltopEditor/Resources/emoji.json` come from [gemoji](https://github.com/github/gemoji) v4.1.0 (`db/emoji.json`, reduced to each emoji and its shortcodes). Copyright (c) 2019 GitHub, Inc., under the [MIT License](app/Sources/RolltopEditor/Resources/gemoji-LICENSE.txt), which also ships inside the app.
