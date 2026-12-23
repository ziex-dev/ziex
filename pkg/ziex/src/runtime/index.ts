import { newHttpState, toResponse } from "./http";
import { attachWebSocket, deliverToWasm, newWsState, stickyBroadcast, waitForUpgrade, type WsState } from "./ws";
import { defaultKV, instantiate, isProcExit, type ImportsFactory, type Instance } from "./instance";
import { serveReused, supportsReuse } from "./reuse";
import { hasJspi } from "./jspi";
import type { WASI } from "./wasi";
import type { KVNamespace } from "./kv";
import type { Database } from "./db";
import type { EmailBinding } from "./email";
import type { BucketBinding } from "./bucket";
import type { AssetsFetcher } from "./fetch";

export { createHttpHandlers } from "./http";
export { createWsHandlers, attachWebSocket } from "./ws";
export type { WsState } from "./ws";

/** Minimal sticky long-lived fetch namespace shape (e.g. Cloudflare Durable Object binding). */
export type StickyNamespace = {
    idFromName(name: string): unknown;
    // Host stubs take a concrete id type; `any` keeps Env key inference workable.
    get(id: any): { fetch(request: Request): Promise<Response> };
};

export type RunOptions = {
    request: Request;
    env?: unknown;
    ctx?: { waitUntil(promise: Promise<unknown>): void };
    module: WebAssembly.Module;
    /** KV namespace bindings - `{ default: env.KV, otherName: env.OTHER_KV }` */
    kv?: Record<string, KVNamespace>;
    /** DB bindings - `{ default: env.DB, analytics: env.ANALYTICS_DB }` */
    db?: Record<string, Database>;
    /** Email bindings - `{ default: env.EMAIL }` */
    email?: Record<string, EmailBinding>;
    /** Bucket bindings - `{ default: env.BUCKET }` */
    bucket?: Record<string, BucketBinding>;
    /** Serves the app's own static files to its fetches - `env.ASSETS` on Cloudflare. */
    assets?: AssetsFetcher;
    imports?: ImportsFactory;
    wasi?: WASI;
    /**
     * Sticky namespace for long-lived fetch (WebSocket upgrades).
     * When provided, upgrade requests are forwarded so pub/sub works across clients.
     */
    sticky?: StickyNamespace;
    /**
     * Reuse initialized instances across requests when the module supports it
     * (exports `__zx_serve`). Each instance serves one request at a time.
     */
    reuse?: boolean;
};

/**
 * Run a WASM module for a single request using JSPI.
 *
 * Pass `kv` as a map of binding names → KV namespaces. The Zig side selects
 * a binding via `zx.kv.scoped("name")`; the top-level `zx.kv.*` functions use
 * `"default"`.
 *
 * @example
 * ```ts
 * return run({
 *   request, env, ctx, module,
 *   kv: { default: env.KV, users: env.USERS_KV },
 * });
 * ```
 */
export async function run({
    request,
    env,
    ctx,
    module,
    kv = defaultKV(),
    db = {},
    email,
    bucket,
    assets,
    imports,
    wasi,
    sticky,
    reuse = true,
}: RunOptions): Promise<Response> {
    const isUpgrade = request.headers.get("upgrade")?.toLowerCase() === "websocket";

    // Route WebSocket upgrades to the sticky handler so pub/sub works
    // across all connected clients sharing the same instance.
    if (sticky && isUpgrade) {
        const id = sticky.idFromName(new URL(request.url).pathname);
        return sticky.get(id).fetch(request);
    }

    const stdinData = request.body
        ? new Uint8Array(await request.arrayBuffer())
        : undefined;
    // `zx.websocket.broadcast` reaches the sockets through the sticky handler that holds them.
    const broadcast = sticky ? stickyBroadcast(sticky) : undefined;

    if (reuse && hasJspi && !isUpgrade && supportsReuse(module)) {
        return serveReused({ module, request, stdinData, env, kv, db, email, bucket, assets, imports, wasi, broadcast });
    }

    const http = newHttpState();
    const ws = newWsState();
    ws.broadcast = broadcast;
    const inst = instantiate({ module, request, stdinData, env, kv, db, email, bucket, assets, imports, wasi, http, ws });
    const done = start(inst, ws);

    // JSPI may suspend on KV/IO before `ws_upgrade`; wait for the upgrade signal.
    await waitForUpgrade(ws, done);
    if (ws.upgraded) {
        const { client } = attachWebSocket(ws);
        ctx?.waitUntil(done);
        return new Response(null, { status: 101, webSocket: client } as ResponseInit);
    }

    return toResponse(http, done);
}

function start({ instance, promising }: Instance, ws: WsState): Promise<void> {
    const entry = instance.exports._start as () => void;
    if (!hasJspi) {
        try {
            entry();
        } catch (e) {
            if (!isProcExit(e)) throw e;
        }
        return Promise.resolve();
    }

    return promising(entry)()
        .then(() => {}, (e: unknown) => {
            if (!isProcExit(e)) throw e;
        })
        // Unblock a pending `ws_recv`.
        .finally(() => deliverToWasm(ws, null));
}
