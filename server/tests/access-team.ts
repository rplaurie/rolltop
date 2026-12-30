// A stand-in for a Cloudflare Access team, for the tests of /admin. It has the keys at the
// same path as the real one, and signs whatever a test asks for.
//
// GET /cdn-cgi/access/certs   the public keys
// POST /sign                  { header, claims, key? } -> a token. With key "stranger", a key
//                             signs that isn't one of the team's.
import { createServer } from "node:http";
import { generateKeyPairSync, sign } from "node:crypto";

const [current, previous, stranger] = [1, 2, 3].map(() =>
  generateKeyPairSync("rsa", { modulusLength: 2048 }),
);
const jwk = (pair: typeof current, kid: string) => ({
  ...pair.publicKey.export({ format: "jwk" }),
  kid,
  alg: "RS256",
  use: "sig",
});
const keys = [jwk(current, "current"), jwk(previous, "previous")];
const pairs: Record<string, typeof current> = { current, previous, stranger };
const encode = (value: unknown) => Buffer.from(JSON.stringify(value)).toString("base64url");

const server = createServer(async (request, response) => {
  if (request.url === "/cdn-cgi/access/certs") {
    response.end(JSON.stringify({ keys }));
  } else if (request.url === "/sign") {
    let body = "";
    for await (const chunk of request) body += chunk;
    const { header, claims, key } = JSON.parse(body);
    const signed = `${encode(header)}.${encode(claims)}`;
    const signature = sign("sha256", Buffer.from(signed), pairs[key ?? "current"].privateKey);
    response.end(`${signed}.${signature.toString("base64url")}`);
  } else {
    response.writeHead(404).end();
  }
});
server.listen(0, "127.0.0.1", () => {
  const address = server.address();
  if (address && typeof address === "object") {
    console.log(`Ready on http://127.0.0.1:${address.port}`);
  }
});
