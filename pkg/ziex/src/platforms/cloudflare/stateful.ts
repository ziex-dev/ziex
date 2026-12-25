import { PING, PONG } from "../../keepalive";
import { newHttpState, toResponse } from "../../runtime/http";
import { BROADCAST_HEADER, stickyBroadcast, type StickyStubs, type WsState } from "../../runtime/ws";
import { defaultKV, type ImportsFactory } from "../../runtime/instance";
import { createReusable } from "../../runtime/reuse";
import { hasJspi } from "../../runtime/jspi";
import type { KVNamespace } from "../../runtime/kv";
import type { Database } from "../../runtime/db";
import type { EmailBinding } from "../../runtime/email";
import type { BucketBinding } from "../../runtime/bucket";
import { objectDatabase, type ObjectStorage } from "./storage";

export type SocketOptions = {
    /**
     * Let an idle object leave memory, and stop being billed for time, while its sockets stay
     * connected. Zig variables start over when it wakes. Default `true`.
     */
    hibernate?: boolean;
};

export type StatefulFetchOptions = SocketOptions & {
    /** The class's own binding, which names its SQLite for `binding://`. */
    binding?: string;
    kv?: (env: any) => Record<string, KVNamespace>;
    db?: (env: any) => Record<string, Database>;
    email?: (env: any) => Record<string, EmailBinding> | undefined;
    bucket?: (env: any) => Record<string, BucketBinding> | undefined;
    imports?: ImportsFactory;
    sticky?: (env: any) => StickyStubs | undefined;
    /** Replaced by tests. */
    boot?: (request: Request, env: any, ws: Partial<WsState>, storage: ObjectStorage) => Promise<Guest>;
};

/** `SocketEvent` in `src/runtime/core/App/Server/Wasm.zig`. */
export const EventKind = { open: 0, text: 1, binary: 2, close: 3 } as const;
type EventKind = (typeof EventKind)[keyof typeof EventKind];

export type Guest = {
    /** Not reentrant: call one at a time. */
    upgrade(request: Request): Promise<{ accepted: Uint8Array | null; response: () => Promise<Response> }>;
    event(kind: EventKind, id: number, path: string, data: Uint8Array, message: Uint8Array): Promise<unknown>;
    memoryBytes(): number;
};

type Connection = {
    id: number;
    socket: WebSocket;
    data: Uint8Array;
    topics: Set<string>;
    publishToSelf: boolean;
    idle: Promise<void>;
};

/** At most 16 KiB. */
type Attachment = { path: string; data: Uint8Array; topics: string[]; publishToSelf: boolean };

const MAX_TOPICS = 128;
const MAX_TOPIC_LENGTH = 256;
// Each suspended handler holds a 1 MiB wasm stack, of the isolate's 128 MB.
const MAX_RUNNING_EVENTS = 16;
// Wasm memory never shrinks, so an idle instance past this is replaced.
const MAX_INSTANCE_MEMORY = 64 * 1024 * 1024;
const MAX_MESSAGE_SIZE = 1024 * 1024;

const encoder = new TextEncoder();
const textDecoder = new TextDecoder("utf-8", { fatal: true });
const nothing = new Uint8Array();

/** Text frame when payload is valid UTF-8; otherwise a binary frame. */
function frameFor(data: Uint8Array): string | Uint8Array {
    try {
        return textDecoder.decode(data);
    } catch {
        return data;
    }
}

function send(socket: WebSocket, payload: string | Uint8Array): boolean {
    try {
        socket.send(payload as string | Uint8Array<ArrayBuffer>);
        return true;
    } catch {
        return false;
    }
}

function validTopic(topic: string): boolean {
    return topic.length > 0 && topic.length <= MAX_TOPIC_LENGTH;
}

export function broadcastFrom(
    path: string,
    here: (topic: string, data: Uint8Array) => number,
    sticky: StickyStubs | undefined,
): NonNullable<WsState["broadcast"]> {
    const elsewhere = sticky ? stickyBroadcast(sticky) : undefined;
    return (to, topic, data) => to === path || !elsewhere ? here(topic, data) : elsewhere(to, topic, data);
}

/** @internal Prefer {@link stateful}. */
export function createStatefulFetch(module: WebAssembly.Module, options: StatefulFetchOptions = {}) {
    const hibernate = options.hibernate ?? true;
    const boot = options.boot ?? ((request, env, ws, storage) => bootGuest(module, options, request, env, ws, storage));

    return class StatefulFetch {
        readonly state: any;
        readonly env: any;
        readonly connections = new Map<WebSocket, Connection>();
        readonly byId = new Map<number, Connection>();
        path = "";
        lastId = 0;
        guest: Promise<Guest> | null = null;
        selected: Connection | undefined;
        upgrades: Promise<unknown> = Promise.resolve();
        running = 0;
        waiting: (() => void)[] = [];

        constructor(state: any, env: any) {
            this.state = state;
            this.env = env;
            if (!hibernate) return;
            // The platform answers, without waking the object.
            const Pair = (globalThis as any).WebSocketRequestResponsePair;
            state.setWebSocketAutoResponse(new Pair(PING, PONG));
            for (const socket of state.getWebSockets() as WebSocket[]) this.known(socket);
        }

        known(socket: WebSocket): Connection | undefined {
            const conn = this.connections.get(socket);
            if (conn || !hibernate) return conn;
            const kept = (socket as any).deserializeAttachment() as Attachment | null;
            if (!kept) return undefined;
            this.path = kept.path;
            return this.add(socket, kept.data, kept.topics, kept.publishToSelf);
        }

        async fetch(request: Request): Promise<Response> {
            const isUpgrade = request.headers.get("upgrade")?.toLowerCase() === "websocket";

            // Trusted: `run` forwards nothing but upgrades from outside.
            const broadcastTopic = request.headers.get(BROADCAST_HEADER);
            if (broadcastTopic !== null && !isUpgrade) {
                const data = new Uint8Array(await request.arrayBuffer());
                return new Response(String(this.fanOut(decodeURIComponent(broadcastTopic), data, null)));
            }
            if (!isUpgrade) return new Response("WebSocket upgrade expected", { status: 426 });
            if (!hasJspi && !options.boot) return new Response("Stateful sockets require WebAssembly JSPI", { status: 501 });

            this.path = new URL(request.url).pathname;
            const turn = this.upgrades.then(() => this.upgrade(request));
            this.upgrades = turn.catch(() => {});
            return turn;
        }

        async upgrade(request: Request): Promise<Response> {
            const starting = this.start(request);
            let result: Awaited<ReturnType<Guest["upgrade"]>>;
            try {
                result = await (await starting).upgrade(request);
            } catch (e) {
                this.discard(starting, e);
                return new Response("Internal Server Error", { status: 500 });
            }
            if (!result.accepted) return result.response();

            const { 0: client, 1: socket } = new (globalThis as any).WebSocketPair() as { 0: WebSocket; 1: WebSocket };
            if (hibernate) {
                this.state.acceptWebSocket(socket);
            } else {
                (socket as any).accept();
                socket.addEventListener("message", (e: MessageEvent) => this.state.waitUntil(this.webSocketMessage(socket, e.data)));
                socket.addEventListener("close", (e: CloseEvent) => this.state.waitUntil(this.webSocketClose(socket, e.code, e.reason)));
            }
            const conn = this.add(socket, result.accepted, [], false);
            this.keep(conn);
            this.state.waitUntil(this.dispatch(conn, EventKind.open, nothing));
            return new Response(null, { status: 101, webSocket: client } as ResponseInit);
        }

        webSocketMessage(socket: WebSocket, message: string | ArrayBuffer): Promise<void> {
            const conn = this.known(socket);
            if (!conn) return Promise.resolve();
            const text = typeof message === "string";
            const bytes = text ? encoder.encode(message) : new Uint8Array(message);
            if (bytes.length > MAX_MESSAGE_SIZE) {
                socket.close(1009, "message too big");
                return Promise.resolve();
            }
            return this.dispatch(conn, text ? EventKind.text : EventKind.binary, bytes);
        }

        async webSocketClose(socket: WebSocket, code: number, reason: string): Promise<void> {
            // 1005 and 1006 can't be sent.
            try { socket.close(code === 1005 || code === 1006 ? 1000 : code, reason); } catch {}
            const conn = this.known(socket);
            if (!conn) return;
            this.connections.delete(socket);
            // An error is followed by a close, which then finds nothing.
            if (hibernate) (socket as any).serializeAttachment(null);
            await this.dispatch(conn, EventKind.close, nothing);
            this.byId.delete(conn.id);
        }

        webSocketError(socket: WebSocket): Promise<void> {
            return this.webSocketClose(socket, 1006, "");
        }

        add(socket: WebSocket, data: Uint8Array, topics: string[], publishToSelf: boolean): Connection {
            const conn: Connection = { id: ++this.lastId, socket, data, topics: new Set(topics), publishToSelf, idle: Promise.resolve() };
            this.connections.set(socket, conn);
            this.byId.set(conn.id, conn);
            return conn;
        }

        /** False when it doesn't fit in the attachment. */
        keep(conn: Connection): boolean {
            if (!hibernate) return true;
            const kept: Attachment = { path: this.path, data: conn.data, topics: [...conn.topics], publishToSelf: conn.publishToSelf };
            try {
                (conn.socket as any).serializeAttachment(kept);
                return true;
            } catch (e) {
                console.error("[ziex] a socket's upgrade data and topics must fit in 16 KiB to hibernate:", e);
                return false;
            }
        }

        fanOut(topic: string, data: Uint8Array, skip: Connection | null): number {
            if (!validTopic(topic)) return 0;
            const payload = frameFor(data);
            let count = 0;
            for (const conn of this.connections.values()) {
                if (conn === skip || !conn.topics.has(topic)) continue;
                if (send(conn.socket, payload)) count++;
            }
            return count;
        }

        dispatch(conn: Connection, kind: EventKind, message: Uint8Array): Promise<void> {
            conn.idle = conn.idle.then(async () => {
                await this.acquire();
                const starting = this.start();
                try {
                    const guest = await starting;
                    await guest.event(kind, conn.id, this.path, conn.data, message);
                    const last = this.running === 1 && this.waiting.length === 0;
                    if (last && guest.memoryBytes() > MAX_INSTANCE_MEMORY && this.guest === starting) this.guest = null;
                } catch (e) {
                    this.discard(starting, e);
                } finally {
                    this.release();
                }
            });
            return conn.idle;
        }

        async acquire(): Promise<void> {
            if (this.running < MAX_RUNNING_EVENTS) this.running++;
            else await new Promise<void>((resolve) => this.waiting.push(resolve));
        }

        release(): void {
            const next = this.waiting.shift();
            if (next) next();
            else this.running--;
        }

        start(request?: Request): Promise<Guest> {
            return this.guest ??= boot(request ?? new Request(`https://ziex.internal${this.path}`), this.env, this.calls(), this.state.storage);
        }

        /** A trapped instance can't be trusted, so the next event starts another. */
        discard(guest: Promise<Guest>, error: unknown): void {
            console.error("[ziex] stateful wasm failed:", error);
            if (this.guest === guest) this.guest = null;
        }

        calls(): Partial<WsState> {
            const self = this;
            const server = {
                send: (data: string | Uint8Array<ArrayBuffer>) => self.selected?.socket.send(data),
                close: (code?: number, reason?: string) => self.selected?.socket.close(code, reason),
            } as unknown as WebSocket;
            return {
                server,
                select: (id) => { self.selected = self.byId.get(id); },
                subscribe: (topic) => {
                    const conn = self.selected;
                    if (!conn || !validTopic(topic) || conn.topics.has(topic) || conn.topics.size >= MAX_TOPICS) return;
                    conn.topics.add(topic);
                    if (!self.keep(conn)) conn.topics.delete(topic);
                },
                unsubscribe: (topic) => {
                    const conn = self.selected;
                    if (conn?.topics.delete(topic)) self.keep(conn);
                },
                isSubscribed: (topic) => self.selected?.topics.has(topic) ?? false,
                setPublishToSelf: (value) => {
                    const conn = self.selected;
                    if (!conn || conn.publishToSelf === value) return;
                    conn.publishToSelf = value;
                    self.keep(conn);
                },
                publish: (topic, data) => {
                    const conn = self.selected;
                    return self.fanOut(topic, data, !conn || conn.publishToSelf ? null : conn);
                },
                broadcast: broadcastFrom(this.path, (topic, data) => self.fanOut(topic, data, null), options.sticky?.(this.env)),
            };
        }
    };
}

async function bootGuest(
    module: WebAssembly.Module,
    options: StatefulFetchOptions,
    request: Request,
    env: any,
    ws: Partial<WsState>,
    storage: ObjectStorage,
): Promise<Guest> {
    const inst = await createReusable({
        module,
        request,
        env,
        kv: options.kv?.(env) ?? defaultKV(),
        db: { ...options.db?.(env), ...(options.binding && { [options.binding]: objectDatabase(storage) }) },
        email: options.email?.(env),
        bucket: options.bucket?.(env),
        imports: options.imports,
    });
    const exports = inst.instance.exports;
    if (!exports.__zx_ws_event) throw new Error("this wasm was built with an older Ziex: rebuild it with the version of the JS package");
    const event = inst.promising(exports.__zx_ws_event as (...args: number[]) => void);
    const alloc = exports.__zx_alloc as (size: number) => number;

    let accepted: Uint8Array | null = null;
    Object.assign(inst.ws, ws, { accept: (data: Uint8Array) => { accepted = data; } });

    return {
        async upgrade(next) {
            accepted = null;
            Object.assign(inst.http, newHttpState());
            inst.setRequest(next);
            const done = inst.serve().then(() => {});
            await done;
            return { accepted, response: () => toResponse(inst.http, done) };
        },
        event(kind, id, path, data, message) {
            const name = encoder.encode(path);
            const ptr = alloc(name.length + data.length + message.length) >>> 0;
            if (!ptr) throw new Error("out of memory for a socket message");
            const at = new Uint8Array(inst.memory().buffer, ptr);
            at.set(name);
            at.set(data, name.length);
            at.set(message, name.length + data.length);
            return event(kind, id, ptr, name.length, data.length, message.length);
        },
        memoryBytes: () => inst.memory().buffer.byteLength,
    };
}
