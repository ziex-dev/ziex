import { newHttpState, toResponse } from "./http";
import { attachWebSocket, deliverToWasm, newWsState, stickyBroadcast, waitForUpgrade, type StickyNamespace, type WsState } from "./ws";
import { instantiate, type Bindings, type ImportsFactory, type Instance } from "./instance";
import { serveReused, supportsReuse } from "./reuse";
import { hasJspi } from "./jspi";

export type { StickyNamespace } from "./ws";

export type RunOptions = Bindings & {
    request: Request;
    ctx?: { waitUntil(promise: Promise<unknown>): void };
    module: WebAssembly.Module;
    imports?: ImportsFactory;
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
export async function run({ ctx, sticky, reuse = true, ...app }: RunOptions): Promise<Response> {
    const { request, module } = app;
    const isUpgrade = request.headers.get("upgrade")?.toLowerCase() === "websocket";

    // Route WebSocket upgrades to the sticky handler so pub/sub works
    // across all connected clients sharing the same instance.
    if (sticky && isUpgrade) {
        const id = sticky.idFromName(new URL(request.url).pathname);
        return sticky.get(id).fetch(request);
    }

    const body = request.body
        ? new Uint8Array(await request.arrayBuffer())
        : undefined;
    // `zx.websocket.broadcast` reaches the sockets through the sticky handler that holds them.
    const broadcast = sticky ? stickyBroadcast(sticky) : undefined;

    if (reuse && hasJspi && !isUpgrade && supportsReuse(module)) {
        return serveReused({ ...app, body, broadcast });
    }

    const http = newHttpState();
    const ws = newWsState();
    ws.broadcast = broadcast;
    const inst = instantiate({ module, request, body, imports: app.imports, bindings: app, http, ws });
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
        entry();
        return Promise.resolve();
    }

    return promising(entry)()
        .then(() => {})
        // Unblock a pending `ws_recv`.
        .finally(() => deliverToWasm(ws, null));
}
