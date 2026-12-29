#!/usr/bin/env bun
// Writes the lists of third-party licences: licences/app.txt, which ships inside the
// app, and licences/server.txt, for the Worker.
//
//   bun run licences            writes both lists
//   bun run licences --check    fails if they are out of date; needs no network
//
// The Rust crates come from Cargo's dependency tree, and their licence texts from the
// crates themselves. What Cargo doesn't know about is in `lists` below, with its texts
// next to the fonts and emoji data, or in licences/:
//
//   rust-standard-library.txt   put together by hand from the Rust 1.96.0 release and
//                               the crates it contains. Look at it again when a new Rust
//                               release changes library/Cargo.lock.
//   Sparkle.txt                 the LICENSE of the release that app/Package.swift names
//   <crate>.txt                 for a crate published without its licence text
//   Apache-2.0.txt, CC0-1.0.txt, MPL-2.0.txt
//                               the same, for any crate: these texts name no copyright
//                               holder, so they are the same for all
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";

const root = join(import.meta.dir, "..");
const command = "bun run licences";
const check = process.argv.includes("--check");
/** What is wrong with the crates, to report all at once. */
const problems = new Set<string>();

/** Licences that code inside an AGPL-3.0-only program may have. */
const compatible = new Set([
  "0BSD", "AGPL-3.0-only", "AGPL-3.0-or-later", "Apache-2.0", "Apache-2.0 WITH LLVM-exception",
  "BSD-2-Clause", "BSD-3-Clause", "BSL-1.0", "CC0-1.0", "GPL-3.0-only", "GPL-3.0-or-later", "ISC",
  "LGPL-3.0-only", "LGPL-3.0-or-later", "MIT", "MIT-0", "MPL-2.0", "Unicode-3.0", "Unicode-DFS-2016",
  "Unlicense", "Zlib",
]);

/** Folders with licences of code that isn't compiled in. */
const unused: Record<string, string[]> = {
  "libsqlite3-sys": ["sqlcipher"], // Only plain SQLite is.
};

type Entry = { name: string; licence: string; url?: string; texts: string[] };
type Crate = {
  name: string;
  version: string;
  license: string | null;
  repository: string | null;
  source: string | null;
  manifest_path: string;
};

const fonts = "app/Sources/RolltopEditor/Resources/Fonts";
const ofl = "SIL Open Font License 1.1";
const sourceSerif = {
  name: "Source Serif 4 (font)",
  licence: ofl,
  url: "https://github.com/adobe-fonts/source-serif",
};
const rust: Entry = {
  name: "Rust standard library",
  licence: "MIT OR Apache-2.0, and others for some parts",
  url: "https://github.com/rust-lang/rust",
  texts: [read("licences/rust-standard-library.txt")],
};

const lists = [
  {
    file: "licences/app.txt",
    title: "Third-party licences in the Rolltop app",
    crates: ["core", "aarch64-apple-darwin", "--package=rolltop-ffi"],
    others: [
      { ...sourceSerif, texts: [read(`${fonts}/SourceSerif4/LICENSE.md`)] },
      { name: "Inter (font)", licence: ofl, url: "https://github.com/rsms/inter", texts: [read(`${fonts}/Inter/LICENSE.txt`)] },
      { name: "IBM Plex Sans (font)", licence: ofl, url: "https://github.com/IBM/plex", texts: [read(`${fonts}/IBMPlexSans/LICENSE.txt`)] },
      { name: "IBM Plex Mono (font)", licence: ofl, url: "https://github.com/IBM/plex", texts: [read(`${fonts}/IBMPlexMono/LICENSE.txt`)] },
      { name: "Literata (font)", licence: ofl, url: "https://github.com/googlefonts/literata", texts: [read(`${fonts}/Literata/LICENSE.txt`)] },
      { name: "Atkinson Hyperlegible Next (font)", licence: ofl, url: "https://github.com/googlefonts/atkinson-hyperlegible-next", texts: [read(`${fonts}/AtkinsonHyperlegibleNext/LICENSE.txt`)] },
      { name: "JetBrains Mono (font)", licence: ofl, url: "https://github.com/JetBrains/JetBrainsMono", texts: [read(`${fonts}/JetBrainsMonoNL/LICENSE.txt`)] },
      { name: "Courier Prime (font)", licence: ofl, url: "https://github.com/quoteunquoteapps/CourierPrime", texts: [read(`${fonts}/CourierPrime/LICENSE.txt`)] },
      { name: "OpenDyslexic (font)", licence: ofl, url: "https://github.com/antijingoist/opendyslexic", texts: [read(`${fonts}/OpenDyslexic/LICENSE.txt`)] },
      {
        name: "gemoji (emoji shortcodes)",
        licence: "MIT",
        url: "https://github.com/github/gemoji",
        texts: [read("app/Sources/RolltopEditor/Resources/gemoji-LICENSE.txt")],
      },
      {
        name: `Sparkle ${read("app/Package.swift").match(/Sparkle\/releases\/download\/([^/]+)\//)?.[1] ?? fail("app/Package.swift names no Sparkle release")}`,
        licence: "MIT, and others for some parts",
        url: "https://github.com/sparkle-project/Sparkle",
        texts: [read("licences/Sparkle.txt")],
      },
      { name: "SQLite", licence: "public domain", url: "https://www.sqlite.org/copyright.html", texts: [] },
      rust,
    ],
  },
  {
    file: "licences/server.txt",
    title: "Third-party licences in the Rolltop server and download page",
    crates: ["server", "wasm32-unknown-unknown"],
    others: [{ ...sourceSerif, texts: [read("server/public/fonts/LICENSE.txt")] }, rust],
  },
];

function read(path: string): string {
  return readFileSync(join(root, path), "utf8");
}

function fail(message: string): never {
  console.error(`error: ${message}`);
  process.exit(1);
}

function cargo(folder: string, args: string[]): string {
  const offline = check ? ["--offline"] : [];
  const run = Bun.spawnSync(["cargo", ...args, "--locked", ...offline], { cwd: join(root, folder) });
  if (!run.success) fail(`cargo ${args[0]} failed in ${folder}/:\n${run.stderr}`);
  return run.stdout.toString();
}

/** The crates compiled into a program, without its own crates, build scripts and macros. */
function crates([folder, target, ...options]: string[]): Entry[] {
  const metadata = JSON.parse(cargo(folder, ["metadata", "--format-version=1", `--filter-platform=${target}`]));
  const known = new Map<string, Crate>(metadata.packages.map((c: Crate) => [`${c.name} v${c.version}`, c]));
  // Unlike `cargo metadata`, this gives only the features the program is built with.
  const tree = cargo(folder, [
    "tree", `--target=${target}`, ...options, "--edges=normal,no-proc-macro", "--prefix=none", "--no-dedupe", "--format={p}",
  ]);
  const used = new Set(tree.split("\n").filter(Boolean).map((line) => line.split(" ").slice(0, 2).join(" ")));
  return [...used].sort().flatMap((id) => {
    const crate = known.get(id) ?? fail(`cargo metadata doesn't list ${id}`);
    if (crate.source === null) return []; // Rolltop's own.
    const licence = crate.license?.replaceAll("/", " OR ") ?? "no licence named in Cargo.toml";
    if (!fits(licence)) {
      problems.add(
        `${id} is under "${licence}", which isn't on the list of licences known to fit with AGPL-3.0. ` +
          "If it does fit, add it to `compatible` in scripts/licences.ts. If not, Rolltop can't use this crate.",
      );
    }
    return [{
      name: `${crate.name} ${crate.version}`,
      licence,
      url: crate.repository ?? sourceOf(crate),
      texts: licenceTexts(crate, licence),
    }];
  });
}

/** Where Cargo got a crate: its Git repository, or its page on crates.io. */
function sourceOf(crate: Crate): string {
  if (crate.source?.startsWith("git+")) return crate.source.slice(4).replace(/[?#].*$/, "");
  return `https://crates.io/crates/${crate.name}`;
}

/** Whether an SPDX expression allows use in an AGPL-3.0-only program. */
function fits(expression: string): boolean {
  const tokens = expression.replace(/ WITH /g, "+").match(/[()]|[^\s()]+/g) ?? [];
  const either = (): boolean => {
    let result = both();
    while (tokens[0] === "OR") {
      tokens.shift();
      result = both() || result;
    }
    return result;
  };
  const both = (): boolean => {
    let result = one();
    while (tokens[0] === "AND") {
      tokens.shift();
      result = one() && result;
    }
    return result;
  };
  const one = (): boolean => {
    const token = tokens.shift() ?? "";
    if (token !== "(") return compatible.has(token.replace("+", " WITH "));
    const result = either();
    return tokens.shift() === ")" && result;
  };
  return either() && tokens.length === 0;
}

function licenceTexts(crate: Crate, licence: string): string[] {
  const folder = dirname(crate.manifest_path);
  let files = licenceFiles(folder, unused[crate.name]);
  // A crate from a Git repository often has its licence at the top of the repository.
  const checkout = folder.match(/^.*\/git\/checkouts\/[^/]+\/[^/]+/)?.[0];
  for (let parent = folder; checkout && files.length === 0 && parent !== checkout; ) {
    parent = dirname(parent);
    files = readdirSync(parent).filter(isLicence).map((name) => join(parent, name));
  }
  if (files.length > 0) return files.map((file) => readFileSync(file, "utf8"));

  const standard = licence.split(" OR ").filter((id) => ["Apache-2.0", "CC0-1.0", "MPL-2.0"].includes(id));
  const ours = [crate.name, ...standard].map((name) => `licences/${name}.txt`).find((path) => existsSync(join(root, path)));
  if (ours) return [read(ours)];
  problems.add(
    `${crate.name} ${crate.version} (${licence}) is published without its licence text. ` +
      `Copy the text from ${crate.repository ?? "its repository"} to licences/${crate.name}.txt.`,
  );
  return [];
}

function licenceFiles(folder: string, skip: string[] = []): string[] {
  return readdirSync(folder, { withFileTypes: true })
    .sort((a, b) => (a.name < b.name ? -1 : 1))
    .flatMap((item) => {
      const path = join(folder, item.name);
      if (item.isDirectory()) return skip.includes(item.name) ? [] : licenceFiles(path);
      return isLicence(item.name) ? [path] : [];
    });
}

function isLicence(name: string): boolean {
  return /^(licen[cs]e|unlicense|copying|copyright|notice)/i.test(name) && !/\.(rs|c|h|html)$/i.test(name);
}

function render(title: string, entries: Entry[]): string {
  // Many crates share a text, apart from line breaks and spaces. Each is printed once.
  const texts = new Map<string, { text: string; names: string[] }>();
  for (const { name, texts: own } of entries) {
    for (const text of own) {
      const key = text.replace(/\s+/g, " ").trim();
      if (!texts.has(key)) texts.set(key, { text, names: [] });
      const { names } = texts.get(key)!;
      if (!names.includes(name)) names.push(name);
    }
  }
  const line = "-".repeat(80);
  return [
    title,
    "",
    "Each entry has its licence and where to get its source code. The licence texts follow.",
    "",
    ...entries.flatMap(({ name, licence, url }) => [name, `    ${licence}`, `    ${url}`]),
    ...[...texts.values()].flatMap(({ text, names }) => [
      "", line, ...wrap(names), line, "", text.replace(/\r/g, "").replace(/[ \t]+$/gm, "").replace(/^\n+|\n+$/g, ""),
    ]),
    "",
  ].join("\n");
}

function wrap(names: string[]): string[] {
  const lines = [""];
  names.forEach((name, i) => {
    const word = i < names.length - 1 ? `${name}, ` : name;
    if (lines.at(-1)!.length + word.trimEnd().length > 80) lines.push("");
    lines[lines.length - 1] += word;
  });
  return lines.map((line) => line.trimEnd());
}

const results = lists.map((list) => ({
  file: list.file,
  text: render(list.title, [...list.others, ...crates(list.crates)]),
}));
if (problems.size > 0) fail(`${[...problems].join("\n\n")}\n\nAfter fixing this, run: ${command}`);

for (const { file, text } of results) {
  if (!check) {
    writeFileSync(join(root, file), text);
    console.log(`Wrote ${file}`);
  } else if (!existsSync(join(root, file)) || read(file) !== text) {
    fail(`${file} is out of date, probably because a dependency changed.\nTo fix it, run this and commit the result: ${command}`);
  }
}
