#!/usr/bin/env bun
// Usage: scripts/check-update.ts <public key> <version> <zip> <feed>
//
// Fails unless apps with this public key will accept the feed, and the zip as an update to
// this version. It needs only the public key, so it finds a zip that was signed with another
// one, or packaged again after signing, before anyone downloads it.
import { basename } from "node:path";

const [publicKey, version, zipPath, feedPath] = process.argv.slice(2);

function fail(message: string): never {
  console.error(`error: ${message}`);
  process.exit(1);
}

const key = await crypto.subtle.importKey("raw", Buffer.from(publicKey, "base64"), "Ed25519", false, ["verify"]);
const isSigned = (signature: string, data: Uint8Array<ArrayBuffer>) =>
  crypto.subtle.verify("Ed25519", key, Buffer.from(signature, "base64"), data);

const zip = await Bun.file(zipPath).bytes();
const feed = Buffer.from(await Bun.file(feedPath).bytes());

// Sparkle adds the feed's own signature in a comment at the end, over all that comes before.
const start = feed.lastIndexOf("<!-- sparkle-signatures:\n");
const signature = feed.subarray(start).toString().match(/^edSignature: *(\S+)$/m)?.[1];
if (start < 0 || !signature) fail(`${feedPath} isn't signed`);
const contents = new Uint8Array(feed.subarray(0, start));
if (!(await isSigned(signature, contents))) {
  fail(`${feedPath} was changed after signing, or signed with another key than app/Resources/update-key.txt`);
}

const text = new TextDecoder().decode(contents);
const versions = [...text.matchAll(/<sparkle:version>(.*?)<\/sparkle:version>/g)].map((match) => match[1]);
if (versions.join() !== version) fail(`${feedPath} offers version ${versions.join(", ") || "none"}, not ${version}`);

const enclosures = [...text.matchAll(/<enclosure\s[^>]*>/g)].map((match) => match[0]);
const attribute = (name: string) => enclosures[0]?.match(new RegExp(`\\s${name}="([^"]*)"`))?.[1] ?? "";
if (enclosures.length !== 1 || !attribute("url").endsWith(`/${basename(zipPath)}`)) {
  fail(`${feedPath} doesn't offer ${basename(zipPath)}`);
}
if (attribute("length") !== String(zip.length) || !(await isSigned(attribute("sparkle:edSignature"), zip))) {
  fail(`${zipPath} isn't the file that ${feedPath} was made for`);
}
