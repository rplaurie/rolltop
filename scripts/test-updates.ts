#!/usr/bin/env bun
// Tests updates from one version to the next: the scripts that sign them, and what an
// installed app accepts. Run `swift build --package-path app` first, which gets Sparkle.
//
//   scripts/test-updates.ts            runs all ad hoc tests
//   scripts/test-updates.ts --developer-id   tests two Developer ID upgrades with a real identity
//   scripts/test-updates.ts <words>    runs only those with these words in their name
//
// Rolltop itself never runs here. app/Tests/UpdateStandIn takes its place, with the same
// framework, signatures and settings, and Rolltop's own code for opening again. Each test has its own copy, bundle id and feed, in a
// temporary folder. The key is made up here and never in a keychain. Nothing shows a window.
import { $ } from "bun";
import { createPrivateKey, createPublicKey, randomBytes, sign } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";

const root = join(import.meta.dir, "..");
const sparkle = join(root, "app/.build/artifacts/app/Sparkle");
const frameworks = join(sparkle, "Sparkle.xcframework/macos-arm64_x86_64");
if (!existsSync(frameworks)) {
  console.error("error: Sparkle isn't there yet. Run this first: swift build --package-path app");
  process.exit(1);
}

const temp = realpathSync(mkdtempSync(join(tmpdir(), "rolltop-test-updates.")));
const run = randomBytes(4).toString("hex");
const ids: string[] = [];
const pids = new Set<number>();
const quiet = $.env({ ...process.env, CFFIXED_USER_HOME: temp }); // Where Sparkle's tools keep a cache.

type Key = { file: string; public: string; sign: (data: Uint8Array) => string };

/** A key as Sparkle's generate_keys exports it: the 32 bytes that it is made from. */
function makeKey(name: string): Key {
  const seed = randomBytes(32);
  const file = join(temp, `${name}.key`);
  writeFileSync(file, seed.toString("base64"), { mode: 0o600 });
  const der = Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]);
  const key = createPrivateKey({ key: der, format: "der", type: "pkcs8" });
  const raw = createPublicKey(key).export({ format: "der", type: "spki" }).subarray(-32);
  return { file, public: raw.toString("base64"), sign: (data) => sign(null, data, key).toString("base64") };
}

/** Signs a feed that a test has changed, as Sparkle's tools do. */
function signFeed(contents: string, key: Key): string {
  const data = Buffer.from(contents);
  return `${contents}<!-- sparkle-signatures:\nedSignature: ${key.sign(data)}\nlength: ${data.length}\n-->\n`;
}

const withoutSignature = (feed: string) => feed.slice(0, feed.lastIndexOf("<!-- sparkle-signatures:"));

function check(condition: boolean, message: string): asserts condition {
  if (!condition) throw new Error(message);
}

const key = makeKey("right");
const otherKey = makeKey("other");
const requests: string[] = [];
const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  fetch(request) {
    const { pathname, search } = new URL(request.url);
    requests.push(pathname + search);
    const file = join(temp, pathname);
    return existsSync(file) ? new Response(Bun.file(file)) : new Response("Not found", { status: 404 });
  },
});

type Options = { developerID?: boolean; settings?: Record<string, boolean>; key?: Key };

/** One installed app and its feed. */
class Install {
  readonly folder: string;
  readonly app: string;
  readonly zip: string;
  readonly feed: string;
  readonly id: string;
  private readonly events: string;

  constructor(readonly name: string) {
    this.folder = join(temp, name);
    this.app = join(this.folder, "StandIn.app");
    this.zip = join(this.folder, "download/StandIn.zip");
    this.feed = join(this.folder, "download/appcast.xml");
    this.events = join(this.folder, "events.txt");
    this.id = `org.rolltop.update-test.${run}.${name}`;
    ids.push(this.id);
    mkdirSync(join(this.folder, "download"), { recursive: true });
    writeFileSync(this.events, "");
  }

  /** Builds the app with Rolltop's settings, apart from `settings`. */
  async build(version: string, { settings = checksAtLaunch, developerID = false }: Options = {}, app = this.app) {
    mkdirSync(join(app, "Contents/MacOS"), { recursive: true });
    await $`cp ${join(temp, "StandIn")} ${join(app, "Contents/MacOS/StandIn")}`;
    const info = {
      CFBundleExecutable: "StandIn",
      CFBundleIdentifier: this.id,
      CFBundleName: "StandIn",
      CFBundlePackageType: "APPL",
      CFBundleShortVersionString: version,
      CFBundleVersion: version,
      LSBackgroundOnly: true,
      LSMinimumSystemVersion: "15.0",
      NSAppTransportSecurity: { NSAllowsLocalNetworking: true },
    };
    const plist = join(app, "Contents/Info.plist");
    writeFileSync(plist, JSON.stringify(info));
    await $`plutil -convert xml1 ${plist}`;
    const feedURL = `http://127.0.0.1:${server.port}/${this.name}/download/appcast.xml`;
    await $`${root}/scripts/embed-sparkle.sh ${app} ${frameworks} ${feedURL} ${key.public}`.quiet();
    for (const [name, value] of Object.entries(settings)) await $`plutil -replace ${name} -bool ${value ? "YES" : "NO"} ${plist}`;
    if (developerID) {
      const sign = 'source "$1/scripts/signing.sh"; identity="$(developer_identity "")"; ' +
        'sign_sparkle "$2" "$identity"; sign_code "$identity" "$2"; verify_app "$2"';
      await $`bash -euo pipefail -c ${sign} test ${root} ${app}`.quiet();
    } else {
      await $`codesign --force --sign - ${app}`.quiet();
    }
  }

  /** Publishes a version with the script that package-app.sh uses. */
  async publish(version: string, options: Options = {}) {
    const app = join(this.folder, "new/StandIn.app");
    await this.build(version, options, app);
    const { file } = options.key ?? key;
    await quiet`${root}/scripts/make-update.sh ${app} ${this.zip} ${this.feed} --ed-key-file ${file}`.quiet();
    rmSync(join(this.folder, "new"), { recursive: true });
  }

  changeFeed(change: (feed: string) => string) {
    writeFileSync(this.feed, change(readFileSync(this.feed, "utf8")));
  }

  async launch() {
    await $`open -g -n ${this.app}`;
  }

  log(): string[] {
    const lines = readFileSync(this.events, "utf8").split("\n").filter(Boolean);
    for (const line of lines) if (line.startsWith("launched ")) pids.add(Number(line.split(" ")[2]));
    return lines;
  }

  /** Waits for the event, and fails if another one of `instead` comes first. */
  async waitFor(event: string, instead = ["refused", "failed"]): Promise<string> {
    for (const end = Date.now() + 60_000; Date.now() < end; await Bun.sleep(100)) {
      const lines = this.log();
      const found = lines.find((line) => line.startsWith(event));
      if (found) return found;
      const wrong = lines.find((line) => instead.some((start) => line.startsWith(start)));
      check(!wrong, `expected "${event}", got "${wrong}"`);
    }
    throw new Error(`no "${event}" within a minute. Events: ${this.log().join("; ") || "none"}`);
  }

  async version(): Promise<string> {
    return (await $`plutil -extract CFBundleVersion raw ${join(this.app, "Contents/Info.plist")}`.text()).trim();
  }

  /** Launches 1.0.9 and checks that it refuses what is published, for this reason. */
  async refuses(reason: RegExp) {
    await this.launch();
    const refusal = await this.waitFor("refused", ["ready", "offered", "saved"]);
    check(reason.test(refusal), `expected ${reason}, got "${refusal}"`);
    await Bun.sleep(1000);
    check((await this.version()) === "1.0.9", "the app was replaced");
    check(this.log().filter((line) => line.startsWith("launched")).length === 1, "the app was started again");
  }
}

// Looks for an update at once, and answers as someone who clicks Install Update and then
// Install and Relaunch. The test "asks first" uses Rolltop's settings as they are.
const checksAtLaunch = { SUEnableAutomaticChecks: true, TestChecksAtLaunch: true, TestInstalls: true };

const tests: Record<string, (install: Install) => Promise<void>> = {
  // 1.0.10 is newer than 1.0.9, though not in the alphabet.
  "installs a newer version": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.10");
    await install.launch();
    await install.waitFor("launched 1.0.10");
    check((await install.version()) === "1.0.10", "the app wasn't replaced");
    check(install.log().includes("saved"), "the app didn't get to save");
    await $`codesign --verify --deep --strict ${install.app}`.quiet();
    check(!(await $`xattr -r ${install.app}`.text()).includes("com.apple.quarantine"), "the new app is in quarantine");
  },

  // How the release workflow does it: the zip exists already, and no file holds the key.
  "installs a zip that was signed later, with a key from standard input": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.10");
    rmSync(install.feed);
    const before = readFileSync(install.zip);
    const notes = join(install.folder, "notes.md");
    writeFileSync(notes, "- Something new\n");
    const input = Buffer.from(readFileSync(key.file, "utf8"));
    await quiet`${root}/scripts/sign-update.sh ${install.zip} ${install.feed} ${notes} --ed-key-file - < ${input}`.quiet();
    check(readFileSync(install.zip).equals(before), "signing changed the zip");
    check(readFileSync(install.feed, "utf8").includes("Something new"), "the feed doesn't have the notes");
    await install.launch();
    await install.waitFor("launched 1.0.10");
  },

  // For some milliseconds, macOS can say that an app isn't open though it is. Sparkle believes
  // it, and leaves the app closed after the update.
  "opens again if Sparkle takes it for closed": async (install) => {
    await install.build("1.0.9", { settings: { ...checksAtLaunch, TestLooksClosed: true } });
    await $`ditto ${install.app} ${join(install.folder, "Closed.app")}`;
    await install.publish("1.0.10");
    await install.launch();
    await install.waitFor("launched 1.0.10");
    check((await install.version()) === "1.0.10", "the app wasn't replaced");
    const events = install.log().map((line) => line.split(" ")[0]).join();
    check(events.startsWith("launched,held,saved,launched"), `it didn't stay open until it was replaced: ${events}`);
  },

  // The same, but later: Sparkle doesn't find the app when it wants to ask it to quit.
  "quits by itself if Sparkle doesn't ask it to": async (install) => {
    await install.build("1.0.9", { settings: { ...checksAtLaunch, TestMissesQuit: true } });
    await install.publish("1.0.10");
    await install.launch();
    await install.waitFor("launched 1.0.10");
    const events = install.log().map((line) => line.split(" ")[0]).join();
    check(events.startsWith("launched,ready,missed,saved,launched"), `it didn't quit by itself: ${events}`);
  },

  "waits while something can't be saved": async (install) => {
    const unsaved = join(install.folder, "unsaved");
    writeFileSync(unsaved, "");
    await install.build("1.0.9");
    await install.publish("1.0.10");
    await install.launch();
    await install.waitFor("stayed open", ["refused", "failed", "saved"]);
    await Bun.sleep(2000);
    check((await install.version()) === "1.0.9", "the app was replaced while it was open");
    rmSync(unsaved);
    await install.waitFor("launched 1.0.10");
    check(install.log().includes("saved"), "the app didn't get to save");
  },

  // Rolltop's own settings: no request before the question, and no installing by itself.
  "asks first": async (install) => {
    await install.build("1.0.9", { settings: {} });
    await install.publish("1.0.10");
    const own = () => requests.filter((path) => path.startsWith(`/${install.name}/`));
    await install.launch();
    const first = await install.waitFor("launched");
    await Bun.sleep(3000);
    check(own().length === 0 && install.log().length === 1, "it looked for updates, or asked, at the first launch");
    process.kill(Number(first.split(" ")[2]));
    await Bun.sleep(500);
    await install.launch();
    await install.waitFor("asked");
    await install.waitFor("offered 1.0.10", ["refused", "failed", "ready"]);
    check(own().join() === `/${install.name}/download/appcast.xml`, `it sent more than a plain request: ${own().join()}`);
  },

  "refuses a changed zip": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.10");
    const zip = readFileSync(install.zip);
    zip[zip.length >> 1] ^= 1;
    writeFileSync(install.zip, zip);
    await install.refuses(/EdDSA signature.*(fail|not match|incorrect|invalid)/i);
  },

  "refuses a zip signed with another key": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.10");
    const signature = otherKey.sign(readFileSync(install.zip));
    install.changeFeed((feed) =>
      signFeed(withoutSignature(feed).replace(/sparkle:edSignature="[^"]*"/, `sparkle:edSignature="${signature}"`), key));
    await install.refuses(/EdDSA signature.*(fail|not match|incorrect|invalid)/i);
  },

  "refuses a changed feed": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.10");
    install.changeFeed((feed) => feed.replace("<sparkle:version>1.0.10<", "<sparkle:version>1.0.11<"));
    await install.refuses(/feed is improperly signed/);
  },

  "refuses a feed signed with another key": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.10");
    install.changeFeed((feed) => signFeed(withoutSignature(feed), otherKey));
    await install.refuses(/feed is improperly signed/);
  },

  "refuses a feed without a signature": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.10");
    install.changeFeed(withoutSignature);
    await install.refuses(/feed is improperly signed/);
  },

  "refuses an older version": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.8");
    await install.refuses(/up to date/i);
  },

  // Only someone with the key could sign this.
  "refuses an older version that the feed calls newer": async (install) => {
    await install.build("1.0.9");
    await install.publish("1.0.8");
    install.changeFeed((feed) => signFeed(withoutSignature(feed).replaceAll("1.0.8<", "1.0.10<"), key));
    await install.refuses(/downgrade/i);
  },

  // Someone who opens the app in the disk image's window, without dragging it out first.
  "can't update in the disk image, and says why": async (install) => {
    await install.build("1.0.9");
    await $`plutil -insert TestFolder -string ${install.folder} ${join(install.app, "Contents/Info.plist")}`;
    await $`codesign --force --sign - ${install.app}`.quiet();
    await install.publish("1.0.10");
    const dmg = join(install.folder, "StandIn.dmg");
    const volume = join(install.folder, "volume");
    await $`${root}/scripts/make-dmg.sh ${install.app} ${dmg}`;
    mkdirSync(volume);
    await $`hdiutil attach -quiet -nobrowse -noautoopen -readonly -mountpoint ${volume} ${dmg}`;
    try {
      await $`open -g -n ${join(volume, "StandIn.app")}`;
      await install.waitFor("refused 1003 StandIn can’t be updated because it was opened from a read-only", ["ready", "offered", "saved"]);
      check(!requests.some((path) => path.startsWith(`/${install.name}/`)), "it looked for an update anyway");
    } finally {
      install.log();
      await $`hdiutil detach -quiet -force ${volume}`;
    }
  },

  // What package-app.sh and build-site.sh stop before it is published.
  "the scripts stop a bad release": async (install) => {
    const fails = async (command: ReturnType<typeof $>, reason: RegExp) => {
      const { exitCode, stderr } = await command.quiet().nothrow();
      check(exitCode !== 0 && reason.test(stderr.toString()), `expected ${reason}, got ${exitCode}: ${stderr}`);
    };
    let error = "";
    await install.publish("1.0.10", { key: otherKey }).catch((reason) => (error = String(reason.stderr ?? reason)));
    check(error !== "" && !existsSync(install.zip), "an update signed with another key was written");

    await install.publish("1.0.10");
    const checkUpdate = (version: string) =>
      $`${root}/scripts/check-update.ts ${key.public} ${version} ${install.zip} ${install.feed}`;
    await checkUpdate("1.0.10").quiet();
    await fails(checkUpdate("1.0.11"), /offers version 1\.0\.10, not 1\.0\.11/);
    const url = `http://127.0.0.1:${server.port}/${install.name}/download/appcast.xml`;
    const checkVersion = (version: string) => $`${root}/scripts/check-version.sh ${version} ${url}`;
    await checkVersion("1.0.11").quiet();
    await checkVersion("1.0.10").env({ ...process.env, ROLLTOP_SAME_VERSION: "1" }).quiet();
    await fails(checkVersion("1.0.10"), /is published already/);
    await fails(checkVersion("1.0.9"), /is published already/);
    await $`${root}/scripts/check-version.sh 1.0.0 ${url}.missing`.quiet();

    appendFileSync(install.zip, "x");
    await fails(checkUpdate("1.0.10"), /isn't the file/);
    install.changeFeed((feed) => feed.replace("StandIn", "Other"));
    await fails(checkUpdate("1.0.10"), /was changed after signing/);
  },
};

async function cleanUp() {
  server.stop(true);
  for (const pid of pids) try { process.kill(pid); } catch {}
  await Bun.sleep(300);
  const library = join(homedir(), "Library");
  for (const id of ids) {
    await $`defaults delete ${id}`.quiet().nothrow();
    for (const folder of ["Caches", "HTTPStorages"]) rmSync(join(library, folder, id), { recursive: true, force: true });
    rmSync(join(library, "Preferences", `${id}.plist`), { force: true });
  }
  rmSync(temp, { recursive: true, force: true });
}
for (const signal of ["SIGINT", "SIGTERM"] as const) process.on(signal, () => void cleanUp().then(() => process.exit(1)));

let failed = 0;
try {
  if (readFileSync(join(sparkle, "LICENSE"), "utf8") !== readFileSync(join(root, "licences/Sparkle.txt"), "utf8")) {
    throw new Error("licences/Sparkle.txt isn't the licence of this Sparkle. Copy its LICENSE there and run: bun run licences");
  }
  const sources = [join(root, "app/Tests/UpdateStandIn/main.swift"), join(root, "app/Sources/Rolltop/UpdateRestart.swift")];
  const options = ["-swift-version", "6", "-target", "arm64-apple-macosx15.0", "-F", frameworks, "-framework", "Sparkle"];
  const rpath = ["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"];
  await $`swiftc ${options} ${rpath} ${sources} -o ${join(temp, "StandIn")}`;

  const signedUpgrade = (developerID: boolean) => async (install: Install) => {
    await install.build("1.0.9", { developerID });
    await install.publish("1.0.10", { developerID: true });
    await install.launch();
    await install.waitFor("launched 1.0.10");
    check((await install.version()) === "1.0.10", "the app wasn't replaced");
    await $`codesign --verify --deep --strict ${install.app}`.quiet();
  };
  const waiting = process.argv[2] === "--developer-id"
    ? Object.entries({ "ad hoc to Developer ID": signedUpgrade(false), "Developer ID to Developer ID": signedUpgrade(true) })
    : Object.entries(tests).filter(([title]) => title.includes(process.argv.slice(2).join(" ")));
  const runTest = async ([title, test]: (typeof waiting)[number]) => {
    const install = new Install(`test-${ids.length + 1}`);
    try {
      await test(install);
      console.log(`ok      ${title}`);
    } catch (error) {
      failed += 1;
      const output = error instanceof $.ShellError ? `\n${error.stdout}${error.stderr}` : "";
      console.log(`FAILED  ${title}: ${error instanceof Error ? error.message : error}${output}`);
      console.log(`        ${install.log().join("\n        ")}`);
    }
  };
  // A few at a time: they mostly wait for each other's processes to start.
  await Promise.all(Array.from({ length: 4 }, async () => {
    for (let next = waiting.shift(); next; next = waiting.shift()) await runTest(next);
  }));
} finally {
  await cleanUp();
}
if (failed > 0) process.exit(1);
