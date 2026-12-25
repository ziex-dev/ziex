// Kept free of imports, as `wasm/constants.ts`, so esbuild inlines these.

// --- Host→guest `__zx_cb` type ids (must match `Message` in src/runtime/wasm/host.zig) ---
export const CallbackType_Event = 0;
export const CallbackType_FetchSuccess = 1;
export const CallbackType_FetchError = 2;
export const CallbackType_WebSocketOpen = 3;
export const CallbackType_WebSocketMessage = 4;
export const CallbackType_WebSocketError = 5;
export const CallbackType_WebSocketClose = 6;
/** Runs an `io.Web.concurrent` task on its own JSPI stack. */
export const CallbackType_Task = 7;
