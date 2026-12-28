// Only the build step and the folder of static files, which cloudflare.config.ts can't
// express. `cf` runs the build before every dev, build and deploy. Everything else
// belongs in cloudflare.config.ts. The format is experimental, so package.json pins
// exact cf and wrangler versions.
import { defineWranglerConfig } from "wrangler/experimental-config";

export default defineWranglerConfig({
  build: {
    command: "../scripts/build-site.sh && worker-build --release",
    watchDir: ["src", "../core/rolltop-wire/src", "index.template.html"],
  },
  assetsDirectory: "public",
});
