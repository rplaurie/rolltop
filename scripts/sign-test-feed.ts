// Usage: bun scripts/sign-test-feed.ts <file for the private key> <file for the public key> <version> <zip> <feed>
//
// Only for tests: signs a feed for a zip as Sparkle does, with a key that is made here.
import { createPrivateKey, createPublicKey, generateKeyPairSync, sign } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
const [keyFile, publicFile, version, zip, feed] = process.argv.slice(2);
if (!existsSync(keyFile)) {
  writeFileSync(keyFile, generateKeyPairSync("ed25519").privateKey.export({ format: "pem", type: "pkcs8" }), { mode: 0o600 });
}
const key = createPrivateKey(readFileSync(keyFile));
writeFileSync(publicFile, createPublicKey(key).export({ format: "der", type: "spki" }).subarray(-32).toString("base64"));
const signature = (data: Uint8Array) => sign(null, data, key).toString("base64");
const data = readFileSync(zip);
const contents = `<sparkle:version>${version}</sparkle:version>
<enclosure url="https://example.com/Rolltop-${version}.zip" length="${data.length}" sparkle:edSignature="${signature(data)}"/>
`;
writeFileSync(feed, `${contents}<!-- sparkle-signatures:\nedSignature: ${signature(Buffer.from(contents))}\n-->\n`);
