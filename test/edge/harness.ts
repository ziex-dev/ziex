// Runs test/edge/fixture's sockets in node: the real wasm and Cloudflare adapter, with
// just enough of a Durable Object and its sockets around them.
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { fileURLToPath } from "node:url";
import { Ziex } from "../../pkg/ziex/src/index.ts";
import { stateful } from "../../pkg/ziex/src/platforms/cloudflare/index.ts";
import { objectDatabase, type ObjectStorage } from "../../pkg/ziex/src/platforms/cloudflare/storage.ts";

export const skip = "Suspending" in WebAssembly ? false : "needs JSPI (node 26)";

const wasm = new WebAssembly.Module(readFileSync(fileURLToPath(new URL("../../zig-out/test/edge.wasm", import.meta.url))));

let instances = 0;
const RealInstance = WebAssembly.Instance;
(WebAssembly as any).Instance = function (module: WebAssembly.Module, imports: WebAssembly.Imports) {
    instances++;
    return new RealInstance(module, imports);
};

// Node's refuses 101, which Workers answers an upgrade with.
const RealResponse = Response;
(globalThis as any).Response = class extends RealResponse {
    webSocket?: Client;
    constructor(body?: BodyInit | null, init?: ResponseInit & { webSocket?: Client }) {
        const upgraded = init?.status === 101;
        super(body, upgraded ? {} : init);
        if (!upgraded) return;
        Object.defineProperty(this, "status", { value: 101 });
        this.webSocket = init!.webSocket;
    }
};

export class Client {
    received: (string | Uint8Array)[] = [];
    closed: number | null = null;
    deliver!: (message: string | ArrayBuffer) => void;
    hangUp!: () => void;
    #waiting: (() => void)[] = [];

    push(message: string | Uint8Array): void {
        this.received.push(message);
        this.#waiting.shift()?.();
    }
    send(message: string | Uint8Array): void {
        this.deliver(typeof message === "string" ? message : message.slice().buffer);
    }
    async next(): Promise<string | Uint8Array> {
        const deadline = Date.now() + 5000;
        while (this.received.length === 0) {
            if (Date.now() > deadline) throw new Error("no message came");
            await new Promise<void>((resolve) => { this.#waiting.push(resolve); setTimeout(resolve, 100); });
        }
        return this.received.shift()!;
    }
    ask(message: string | Uint8Array): Promise<string | Uint8Array> {
        this.send(message);
        return this.next();
    }
}

class ServerSocket {
    attachment: unknown = null;
    client: Client;
    constructor(client: Client) { this.client = client; }
    send(data: string | Uint8Array) {
        if (this.client.closed !== null) throw new TypeError("Can't call WebSocket send() after close()");
        this.client.push(typeof data === "string" ? data : data.slice());
    }
    close(code = 1005) { this.client.closed ??= code; }
    serializeAttachment(value: unknown) { this.attachment = structuredClone(value); }
    deserializeAttachment() { return structuredClone(this.attachment); }
}

(globalThis as any).WebSocketPair = class {
    0 = new Client();
    1 = new ServerSocket(this[0]);
};
(globalThis as any).WebSocketRequestResponsePair = class {};

function objectStorage(): ObjectStorage {
    const db = new DatabaseSync(":memory:");
    return {
        sql: {
            exec(query, ...bindings) {
                const statement = db.prepare(query);
                const columnNames = statement.columns().map((column) => column.name);
                const rows = statement.all(...bindings as any[]) as Record<string, unknown>[];
                return { columnNames, toArray: () => rows, raw: () => rows.map((row) => Object.values(row)) };
            },
        },
        transactionSync(run) {
            db.exec("BEGIN");
            try {
                const result = run();
                db.exec("COMMIT");
                return result;
            } catch (e) {
                db.exec("ROLLBACK");
                throw e;
            }
        },
    };
}

function database(name: string) {
    const storage = objectStorage();
    storage.sql.exec(`CREATE TABLE source AS SELECT '${name}' AS name`);
    return objectDatabase(storage);
}

type Sent = { body: string; options?: { contentType?: string; delaySeconds?: number } };

export function deploy(vars: { DATABASE_URL?: string; QUEUE_URL?: string | null } = { DATABASE_URL: "binding://DB" }) {
    const app = new Ziex<any>({ module: wasm, reuse: false });
    const Room = stateful(app, { binding: "CHAT_ROOM" });
    const objects = new Map<string, { current: InstanceType<typeof Room>; state: any }>();
    const sent: Sent[] = [];
    const env: any = {
        QUEUE_URL: "binding://JOBS",
        JOBS: { send: async (body: string, options?: Sent["options"]) => void sent.push({ body, options }) },
        ...vars,
        DB: database("DB"),
        REPORTS: database("REPORTS"),
        SECRET: "text",
        CHAT_ROOM: {
            idFromName: (name: string) => name,
            get: (name: string) => {
                let object = objects.get(name);
                if (!object) {
                    const sockets: ServerSocket[] = [];
                    const state = {
                        sockets,
                        storage: objectStorage(),
                        getWebSockets: () => sockets.filter((s) => s.client.closed === null),
                        waitUntil() {},
                        acceptWebSocket(socket: ServerSocket) {
                            sockets.push(socket);
                            socket.client.deliver = (message) => { void object!.current.webSocketMessage(socket as any, message as any); };
                            socket.client.hangUp = () => { socket.client.closed = 1000; void object!.current.webSocketClose(socket as any, 1000, ""); };
                        },
                    };
                    object = { state, current: new Room(state, env) };
                    objects.set(name, object);
                }
                return { fetch: (request: Request) => object!.current.fetch(request) };
            },
        },
    };
    const before = instances;
    const fetch = (path: string, init?: RequestInit) => app.fetch(new Request(`https://edge.test${path}`, init), env, { waitUntil() {} } as any);
    return {
        fetch,
        sent,
        /** Delivers `bodies` as one batch; each message's outcome, in order. */
        async consume(bodies: unknown[], attempts = 1): Promise<string[]> {
            const outcomes: string[] = [];
            const messages = bodies.map((body, i) => ({
                id: `m${i}`,
                body,
                attempts,
                ack: () => { outcomes[i] = "done"; },
                retry: (options?: { delaySeconds?: number }) => { outcomes[i] = `again in ${options?.delaySeconds ?? 0}`; },
            }));
            await app.queue({ queue: "jobs", messages }, env);
            return outcomes;
        },
        upgrade: (path: string) => fetch(path, { headers: { upgrade: "websocket" } }) as Promise<Response & { webSocket?: Client }>,
        async connect(path: string): Promise<Client> {
            const { webSocket } = await this.upgrade(path);
            if (!webSocket) throw new Error("not upgraded");
            const greeting = await webSocket.next();
            if (greeting !== "open") throw new Error(`greeted with ${greeting}`);
            return webSocket;
        },
        /** What hibernation does: a new object, with the same sockets. */
        evict(path: string): void {
            const object = objects.get(path)!;
            object.current = new Room(object.state, env);
        },
        instances: () => instances - before,
    };
}
