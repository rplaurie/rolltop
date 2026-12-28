// The Rolltop Worker: https://developers.cloudflare.com/cf/projects/cloudflare-config/
import { bindings, defineConfig, exports } from "cf/config";

const name = "rolltop";

export default defineConfig({
  worker: {
    name,
    entrypoint: "build/index.js",
    compatibilityDate: "2026-12-01",

    // Served only here: no workers.dev address and no preview URLs.
    domains: ["rolltop.infopanel.org"],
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
      // Accounts, devices, prekeys and vault records. Add the database's `id`
      // before the first deploy; see "Deploy the Worker" in the README.
      // Its migrations are in ./migrations.
      DB: bindings.d1({ name }),
      // One Mailbox per account.
      MAILBOX: bindings.durableObject({ worker: name, exportName: "Mailbox" }),
    },

    exports: {
      Mailbox: exports.durableObject({ storage: "sqlite" }),
    },
  },
});
