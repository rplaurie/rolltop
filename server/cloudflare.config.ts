// The Rolltop Worker: https://developers.cloudflare.com/cf/projects/cloudflare-config/
import { bindings, defineConfig, exports, triggers } from "cf/config";

const name = "rolltop";
const dbId = "54597c5b-c770-414e-986a-e326f0ba1b3f";

export default defineConfig({
  worker: {
    name,
    entrypoint: "build/index.js",
    compatibilityDate: "2026-12-01",

    // Served only here: no workers.dev address and no preview URLs.
    domains: ["rolltop.dev"],
    workersDev: false,
    previewUrls: false,

    // The download page and its files. Every request goes to the Worker first, so a
    // file can never hide an API route; see `fetch` in src/lib.rs.
    assets: {
      runWorkerFirst: true,
      notFoundHandling: "404-page",
    },

    env: {
      ASSETS: bindings.assets(),
      // Accounts, devices and prekeys.
      DB: bindings.d1({ name, id: dbId }),
      // One Mailbox per account.
      MAILBOX: bindings.durableObject({ worker: name, exportName: "Mailbox" }),
      // One Vault per account: its encrypted notes.
      VAULT: bindings.durableObject({ worker: name, exportName: "Vault" }),
      // How large the database may get, in bytes, before the Worker stops storing more. It
      // must not be more than the Cloudflare plan allows: 500 MB for one database on the
      // free plan, 10 GB ("10000000000") on the paid one. See src/space.rs.
      DATABASE_MAX_BYTES: bindings.text("500000000"),
      // The same for all vaults together. On the free plan, all Durable Objects can have
      // 5 GB, and this leaves 1 GB of that for the mailboxes. The paid plan has no limit,
      // but each GB above 5 costs $0.20 a month. There, this is what you want to pay for.
      VAULTS_MAX_BYTES: bindings.text("4000000000"),
      // The Cloudflare Access application in front of /admin: the team's address, as in
      // "https://<team>.cloudflareaccess.com", and the application's AUD tag. Neither is a
      // secret. Without them /admin doesn't exist. README.md says where to find them.
      ACCESS_TEAM_DOMAIN: bindings.text(""),
      ACCESS_AUDIENCE: bindings.text(""),
    },
    // Every hour: deletes the vaults of deleted accounts, and makes the letters that were
    // counted on a finished day into anonymous numbers.
    triggers: [triggers.scheduled({ schedule: "17 * * * *" })],
    exports: {
      Mailbox: exports.durableObject({ storage: "sqlite" }),
      Vault: exports.durableObject({ storage: "sqlite" }),
    },
  },
});
