import { Ziex, type StickyKey } from "../../app";
import type { StickyNamespace } from "../../runtime";
import { createStatefulFetch, type SocketOptions } from "./stateful";

export { Ziex, resolveModule } from "../../app";
export type { WasmInput, ZiexOptions, StickyKey } from "../../app";

export type StatefulOptions<Env> = {
    /** Env binding for sticky long-lived fetch (must match wrangler `durable_objects.bindings`). */
    binding: StickyKey<Env>;
} & SocketOptions;

/**
 * Sticky long-lived fetch class for Cloudflare (WebSocket upgrades + pub/sub).
 *
 * Each path has its own object, whose sockets share one wasm instance and its Zig variables.
 * Those are a cache: they start over when the object hibernates, is evicted or is redeployed.
 * What must last goes in the object's own SQLite, which its sockets open as `binding://<binding>`.
 *
 * Reuses the app's module/kv/db/imports and registers the env binding for upgrade forwarding.
 *
 * @example
 * ```ts
 * import { Ziex } from "ziex";
 * import { stateful } from "ziex/cloudflare";
 *
 * const app = new Ziex<Env>({ module, kv: "KV" });
 * export const ChatRoom = stateful(app, { binding: "CHAT_ROOM" });
 * export default app;
 * ```
 *
 * It is a class to extend, for example to answer a client's keepalive without waking the object:
 *
 * ```ts
 * export class ChatRoom extends stateful(app, { binding: "CHAT_ROOM" }) {
 *     constructor(state: DurableObjectState, env: Env) {
 *         super(state, env);
 *         state.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
 *     }
 * }
 * ```
 */
export function stateful<Env>(app: Ziex<Env>, options: StatefulOptions<Env>) {
    const host = app.stickyHost(options.binding);
    return createStatefulFetch(host.module, {
        bindings: (env) => host.bindings(env as Env),
        imports: host.imports,
        binding: options.binding as string,
        hibernate: options.hibernate,
        sticky: (env) => (env as Env)[options.binding] as unknown as StickyNamespace | undefined,
    });
}
