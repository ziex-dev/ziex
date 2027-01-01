import { Suspending } from "./jspi";
import { unsupported, type Handlers } from "./host";
import { memoryIO, textEncoder } from "./mem";
import type { Instance } from "./instance";

export type WsState = {
    upgraded: boolean;
    server: WebSocket | null;
    // Written before `server` exists (e.g. in `socket_open`). Strings are text frames.
    pendingWrites: (string | Uint8Array)[];
    /** Closed before `server` exists, like `pendingWrites`. */
    pendingClose: { code: number; reason: string } | null;
    messageQueue: Uint8Array[];
    // `null` means closed.
    recvResolve: ((bytes: Uint8Array | null) => void) | null;
    /** Fired when the guest calls `ws_upgrade` (may be after earlier JSPI suspensions). */
    upgradeResolve: (() => void) | null;
    // Pub/sub, set by sticky handlers (Cloudflare DO / edge host).
    subscribe?: (topic: string) => void;
    unsubscribe?: (topic: string) => void;
    publish?: (topic: string, data: Uint8Array) => number;
    isSubscribed?: (topic: string) => boolean;
    setPublishToSelf?: (value: boolean) => void;
    /**
     * `zx.websocket.broadcast` from any handler: to the sockets upgraded at `path`.
     * Set by `run` (forwarded to the sticky handler) and by sticky handlers themselves.
     */
    broadcast?: (path: string, topic: string, data: Uint8Array) => number | Promise<number>;
    /** The host then delivers the socket's events through `__zx_ws_event`. */
    accept?: (data: Uint8Array) => void;
    /** The socket that `server` and the pub/sub calls act on. */
    select?: (id: number) => void;
};

/** Marks a request to a sticky handler as a broadcast, carrying the (URI-encoded) topic. */
export const BROADCAST_HEADER = "x-ziex-broadcast";

/** Minimal sticky namespace shape (e.g. a Cloudflare Durable Object binding). */
export type StickyNamespace = {
    idFromName(name: string): unknown;
    // Host stubs take a concrete id type; `any` keeps Env key inference workable.
    get(id: any): { fetch(request: Request): Promise<Response> };
};

/**
 * Broadcasts through the sticky handler that holds the sockets upgraded at `path`
 * (upgrades are routed there by `idFromName(pathname)`). Resolves to how many it reached.
 */
export function stickyBroadcast(sticky: StickyNamespace) {
    return async (path: string, topic: string, data: Uint8Array): Promise<number> => {
        try {
            const stub = sticky.get(sticky.idFromName(path));
            const res = await stub.fetch(new Request(`https://ziex.internal${path}`, {
                method: "POST",
                headers: { [BROADCAST_HEADER]: encodeURIComponent(topic) },
                body: data as Uint8Array<ArrayBuffer>,
            }));
            return res.ok ? Number(await res.text()) || 0 : 0;
        } catch (e) {
            console.error("[ziex] broadcast failed:", e);
            return 0;
        }
    };
}

export function newWsState(): WsState {
    return {
        upgraded: false,
        server: null,
        pendingWrites: [],
        pendingClose: null,
        messageQueue: [],
        recvResolve: null,
        upgradeResolve: null,
    };
}

/**
 * Resolves when the guest upgrades to WebSocket, or when `done` settles without
 * upgrading. Needed because JSPI may suspend on KV/IO *before* `ws_upgrade`.
 */
export function waitForUpgrade(ws: WsState, done: Promise<unknown>): Promise<void> {
    if (ws.upgraded) return Promise.resolve();
    return new Promise<void>((resolve) => {
        let settled = false;
        const finish = () => {
            if (settled) return;
            settled = true;
            if (ws.upgradeResolve === finish) ws.upgradeResolve = null;
            resolve();
        };
        ws.upgradeResolve = finish;
        done.then(finish, finish);
    });
}

export function deliverToWasm(ws: WsState, data: Uint8Array | null): void {
    if (ws.recvResolve) {
        const resolve = ws.recvResolve;
        ws.recvResolve = null;
        resolve(data);
        return;
    }
    if (data) ws.messageQueue.push(data);
}

export function createWsHandlers(getMemory: () => WebAssembly.Memory, ws: WsState): Handlers {
    const { bytes: view, copy, readString: str } = memoryIO(getMemory);

    const recv = async (buf_ptr: number, buf_max: number): Promise<number> => {
        const deliver = (bytes: Uint8Array | null): number => {
            if (bytes === null) return -1;
            const n = Math.min(bytes.length, buf_max);
            view(buf_ptr, n).set(bytes.subarray(0, n));
            return n;
        };
        if (ws.messageQueue.length > 0) return deliver(ws.messageQueue.shift()!);
        return new Promise<number>((resolve) => {
            ws.recvResolve = (bytes) => resolve(deliver(bytes));
        });
    };

    return {
        ws_upgrade: () => {
            ws.upgraded = true;
            const resolve = ws.upgradeResolve;
            ws.upgradeResolve = null;
            resolve?.();
        },
        ws_write: (ptr, len, binary) => {
            const data = binary ? copy(ptr, len) : str(ptr, len);
            // Sending on a closed socket throws, which would trap the guest.
            if (!ws.server) ws.pendingWrites.push(data);
            else try { ws.server.send(data); } catch {}
        },
        ws_close: (code, reason_ptr, reason_len) => {
            const reason = str(reason_ptr, reason_len);
            if (!ws.server) ws.pendingClose ??= { code, reason };
            else try { ws.server.close(code, reason); } catch {}
        },
        // Without JSPI the guest cannot wait: report closed.
        ws_recv: (buf_ptr, buf_max) => Suspending ? recv(buf_ptr, buf_max) : -1,
        ws_subscribe: (ptr, len) => { ws.subscribe?.(str(ptr, len)); },
        ws_unsubscribe: (ptr, len) => { ws.unsubscribe?.(str(ptr, len)); },
        ws_publish: (topic_ptr, topic_len, data_ptr, data_len) =>
            ws.publish?.(str(topic_ptr, topic_len), copy(data_ptr, data_len)) ?? 0,
        ws_is_subscribed: (ptr, len) => ws.isSubscribed?.(str(ptr, len)) ? 1 : 0,
        // Read before any await: the guest's memory may move while it waits.
        ws_broadcast: (path_ptr, path_len, topic_ptr, topic_len, data_ptr, data_len) =>
            ws.broadcast?.(str(path_ptr, path_len), str(topic_ptr, topic_len), copy(data_ptr, data_len)) ?? 0,
        ws_accept: (ptr, len) => {
            if (!ws.accept) return unsupported;
            ws.accept(copy(ptr, len));
            return 1;
        },
        ws_select: (id) => { ws.select?.(id >>> 0); },
        ws_set_publish_to_self: (value) => { ws.setPublishToSelf?.(value !== 0); },
    };
}

/** `SocketEvent` in `src/runtime/core/App/Server/Wasm.zig`. */
export const EventKind = { open: 0, text: 1, binary: 2, close: 3 } as const;
export type EventKind = (typeof EventKind)[keyof typeof EventKind];

export type SocketEvents = (kind: EventKind, id: number, path: string, data: Uint8Array, message: Uint8Array) => Promise<unknown>;

/** Delivers the events of accepted sockets to `inst`; `path` and `data` are from the upgrade. */
export function socketEvents(inst: Instance): SocketEvents {
    const exports = inst.instance.exports;
    if (!exports.__zx_ws_event) throw new Error("this wasm was built with an older Ziex: rebuild it with the version of the JS package");
    const event = inst.promising(exports.__zx_ws_event as (...args: number[]) => void);
    const alloc = exports.__zx_alloc as (size: number) => number;
    return async (kind, id, path, data, message) => {
        const name = textEncoder.encode(path);
        const ptr = alloc(name.length + data.length + message.length) >>> 0;
        if (!ptr) throw new Error("out of memory for a socket message");
        const at = new Uint8Array(inst.memory().buffer, ptr);
        at.set(name);
        at.set(data, name.length);
        at.set(message, name.length + data.length);
        return event(kind, id, ptr, name.length, data.length, message.length);
    };
}

const utf8 = new TextDecoder("utf-8", { fatal: true });

/** Text frame when payload is valid UTF-8; otherwise a binary frame. */
export function frameFor(data: Uint8Array): string | Uint8Array {
    try {
        return utf8.decode(data);
    } catch {
        return data;
    }
}

export const MAX_TOPICS = 128;
const MAX_TOPIC_LENGTH = 256;

export function validTopic(topic: string): boolean {
    return topic.length > 0 && topic.length <= MAX_TOPIC_LENGTH;
}

type WebSocketPair = { 0: WebSocket; 1: WebSocket & { accept(): void } };

export function acceptWebSocketPair(ws: WsState): { client: WebSocket; server: WebSocket } {
    const WebSocketPair = (globalThis as any).WebSocketPair as new () => WebSocketPair;
    const { 0: client, 1: server } = new WebSocketPair();
    ws.server = server;
    server.accept();

    server.addEventListener("message", (event: MessageEvent) => {
        const data = typeof event.data === "string"
            ? textEncoder.encode(event.data)
            : new Uint8Array(event.data as ArrayBuffer);
        deliverToWasm(ws, data);
    });
    server.addEventListener("close", () => deliverToWasm(ws, null));

    return { client, server };
}

export function attachWebSocket(ws: WsState): { client: WebSocket } {
    const pending = ws.pendingWrites;
    ws.pendingWrites = [];
    const { client, server } = acceptWebSocketPair(ws);
    for (const data of pending) server.send(data as string | BufferSource);
    if (ws.pendingClose) server.close(ws.pendingClose.code, ws.pendingClose.reason);
    return { client };
}
