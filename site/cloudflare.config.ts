import { bindings, defineConfig, exports } from "cf/config";

export default defineConfig({
	worker: {
		name: "site",
		entrypoint: "app/main.ts",
		compatibilityDate: "2026-03-10",
		compatibilityFlags: ["nodejs_compat"],
		observability: { enabled: true },
		env: {
			DATABASE_URL: bindings.text("binding://DB"),
			// No ids: deploys keep the resources already bound to the live worker
			DB: bindings.d1({}),
			DB_STUDIO: bindings.d1({}),
			KV: bindings.kv({}),
			CHAT_ROOM: bindings.durableObject({ worker: "site", exportName: "ChatRoom" }),
			ASSETS: bindings.assets(),
		},
		exports: {
			ChatRoom: exports.durableObject({ storage: "sqlite" }),
		},
	},
});
