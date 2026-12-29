// The Rolltop Worker: https://developers.cloudflare.com/cf/projects/cloudflare-config/
import { bindings, defineConfig, exports } from "cf/config";

const name = "rolltop";
const dbId = "54597c5b-c770-414e-986a-e326f0ba1b3f";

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
      // Accounts, devices, prekeys and vault records.
      DB: bindings.d1({ name, id: dbId }),
      // One Mailbox per account.
      MAILBOX: bindings.durableObject({ worker: name, exportName: "Mailbox" }),
      // How large the database may get, in bytes, before the Worker stops storing more. It
      // must not be more than the Cloudflare plan allows: 500 MB for one database on the
      // free plan, 10 GB ("10000000000") on the paid one. See src/space.rs.
      DATABASE_MAX_BYTES: bindings.text("500000000"),
    },
    exports: {
      Mailbox: exports.durableObject({ storage: "sqlite" }),
    },
  },
});
