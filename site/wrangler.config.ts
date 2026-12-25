import { defineWranglerConfig } from "wrangler/experimental-config";

// CI sets SITE_PREBUILT when zig-out is already built
const prebuilt = !!process.env.SITE_PREBUILT;
// cf runs `cf-wrangler dev` or `cf-wrangler build`
const dev = process.argv[2] === "dev";

export default defineWranglerConfig({
	build: prebuilt ? undefined : {
		watchDir: "./app",
		command: `zig build -Dtarget=wasm32-freestanding${dev ? "" : " --release=safe"}`,
	},
	assetsDirectory: "./zig-out/static",
});
