import { mkdirSync } from "node:fs";
import { defineWranglerConfig } from "wrangler/experimental-config";

// CI sets SITE_PREBUILT when zig-out is already built
const prebuilt = !!process.env.SITE_PREBUILT;
// cf runs `cf-wrangler dev` or `cf-wrangler build`
const dev = process.argv[2] === "dev";

// cf checks that this exists before it runs the build
const assetsDirectory = "./zig-out/static";
mkdirSync(new URL(assetsDirectory, import.meta.url), { recursive: true });

export default defineWranglerConfig({
	build: prebuilt ? undefined : {
		watchDir: "./app",
		command: `zig build -Dtarget=wasm32-freestanding${dev ? "" : " --release=safe"}`,
	},
	assetsDirectory,
});
