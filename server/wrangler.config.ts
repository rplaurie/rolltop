// Only the Rust build step, which cloudflare.config.ts can't express. `cf` runs it
// before every dev, build and deploy. Everything else belongs in cloudflare.config.ts.
// The format is experimental, so package.json pins exact cf and wrangler versions.
import { defineWranglerConfig } from "wrangler/experimental-config";

export default defineWranglerConfig({
  build: { command: "worker-build --release" },
});
