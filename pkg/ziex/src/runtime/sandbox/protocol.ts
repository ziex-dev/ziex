// What the preview (`site/app/pages/playground/preview/preview.ts`) and the sandbox say to each
// other over a BroadcastChannel. `id` is the preview's, one per request or socket.

export type ToApp =
    | { type: "fetch"; id: number; method: string; path: string; headers: string; body: Uint8Array | null }
    | { type: "abort"; id: number }
    | { type: "connect"; id: number; path: string; protocols: string }
    | { type: "message"; id: number; data: string | Uint8Array }
    | { type: "close"; id: number; code: number; reason: string }
    /** Another document: what the last one had open is gone. */
    | { type: "reset" };

export type FromApp =
    | { type: "head"; id: number; status: number; headers: string }
    | { type: "chunk"; id: number; data: Uint8Array }
    | { type: "end"; id: number }
    | { type: "open"; id: number }
    | { type: "message"; id: number; data: string | Uint8Array }
    | { type: "close"; id: number; code: number; reason: string; clean: boolean }
    /** Lines the server logged outside the requests `serve` answers. */
    | { type: "log"; text: string; failed: boolean }
    | { type: "access"; method: string; path: string; status: number; ms: number };
