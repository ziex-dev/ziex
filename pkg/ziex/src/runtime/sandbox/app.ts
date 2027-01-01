import { park, isHealthy, supportsReuse } from "../reuse";
import { instantiate, type Bindings, type Instance } from "../instance";
import { newHttpState, whenCommitted, type HttpState } from "../http";
import { concatBytes, textEncoder } from "../mem";
import { EventKind, MAX_TOPICS, frameFor, newWsState, socketEvents, validTopic, type SocketEvents, type WsState } from "../ws";
import { jobRunner, type JobRunner } from "../queue";
import { createMemoryBucket, type BucketBinding } from "../bucket";
import type { EmailAddress, EmailMessage } from "../email";
import { hasJspi } from "../jspi";
import { DirKv } from "./kv";
import { CookieJar } from "./cookies";
import { SqlDatabase, type Query } from "./sql";
import type { FromApp, ToApp } from "./protocol";

/** One response: header lines are `Name: value\n`. */
export type Served = { status: number; headers: string; body: Uint8Array; log: string; error?: string };

/** What outlives a build. */
export class Data {
    readonly kv: DirKv;
    readonly bucket: BucketBinding = createMemoryBucket();
    readonly cookies = new CookieJar();
    readonly db: SqlDatabase;

    /** `dir` is the project's data directory under the file system root; empty keeps all in memory. */
    constructor(dir: string, query: Query) {
        this.kv = new DirKv(dir && `${dir}/kv`);
        this.db = new SqlDatabase(query);
    }
}

type Guest = Instance & {
    serve: () => Promise<unknown>;
    event: SocketEvents;
    job: JobRunner;
    http: HttpState;
    served: number;
    busy: boolean;
    /** The upgrade data of the socket that the last request opened. */
    accepted: Uint8Array | null;
};

type Connection = {
    id: number;
    path: string;
    data: Uint8Array;
    topics: Set<string>;
    publishToSelf: boolean;
    open: boolean;
    /** Runs its events in order. */
    idle: Promise<void>;
};

type Job = { id: string; body: string; attempts: number };

const ORIGIN = "https://playground.local";
// Cloudflare's default `max_retries`.
const MAX_JOB_RETRIES = 3;
// An event stream may never end, so a page that is one shows what came by then.
const STREAM_CUTOFF_MS = 2000;
const HANG_UP_GRACE_MS = 10_000;
const nothing = new Uint8Array();

/** A build of an app, serving the preview as an edge host would. */
export class App {
    readonly module: WebAssembly.Module;
    readonly data: Data;
    private post: (message: FromApp) => void;
    private bindings: Bindings;
    // Runs the socket events and jobs too, so they share the app's memory with requests.
    private main: Promise<Guest> | null = null;
    private spare: Guest[] = [];
    private sockets = new Map<number, Connection>();
    // Closed, with a handler that still has to hear of it.
    private closing = new Map<number, Connection>();
    private selected: Connection | undefined;
    private fetches = new Map<number, () => void>();
    private timers = new Set<ReturnType<typeof setTimeout>>();
    // Lines of the request that `serve` is answering.
    private lines: string[] | null = null;

    constructor(module: WebAssembly.Module, data: Data, env: Record<string, string>, post: (message: FromApp) => void) {
        this.module = module;
        this.data = data;
        this.post = post;
        const queue = { send: (body: unknown, options?: { delaySeconds?: number }) => this.enqueue(body, options?.delaySeconds) };
        const vars = { ...env, DATABASE_URL: "binding://DB", QUEUE_URL: "binding://QUEUE" };
        this.bindings = {
            // Queue files can name a binding of their own.
            env: new Proxy(vars, { get: (target, name) => Reflect.get(target, name) ?? queue }),
            kv: data.kv.bindings,
            bucket: { default: data.bucket },
            db: { DB: data.db },
            email: { default: { send: (message) => this.email(message) } },
        };
    }

    dispose(): void {
        this.reset();
        for (const timer of this.timers) clearTimeout(timer);
        this.timers.clear();
    }

    /** Answers a navigation in full, with what the server logged meanwhile. */
    serve(method: string, url: string, headers: string, body: Uint8Array): Served | Promise<Served> {
        const request = this.request(method, url, headers);
        if (!hasJspi) return this.serveSync(request, body);
        return this.data.kv.ready.then(() => this.serveWhole(request, body));
    }

    receive(message: ToApp): void {
        switch (message.type) {
            case "fetch": void this.fetch(message); break;
            case "abort": this.fetches.get(message.id)?.(); break;
            case "connect": void this.connect(message); break;
            case "message": this.socketMessage(message.id, message.data); break;
            case "close": this.socketClose(message.id, message.code, message.reason); break;
            case "reset": this.reset(); break;
        }
    }

    private reset(): void {
        for (const hangUp of this.fetches.values()) hangUp();
        for (const id of [...this.sockets.keys()]) this.socketClose(id, 1001, "");
    }

    // --- Requests ---

    private async serveWhole(request: Request, body: Uint8Array): Promise<Served> {
        const lines: string[] = (this.lines = []);
        let guest: Guest | undefined;
        let http = newHttpState();
        let error: unknown;
        try {
            guest = await this.borrow(request, body);
            http = guest.http;
            const done = guest.serve();
            if (await Promise.race([done.then(() => true), cutoff(http)])) {
                if (guest.accepted) refuseUpgrade(http);
                http = { ...http };
                this.giveBack(guest);
            } else {
                const cut = guest;
                http = { ...http, bodyChunks: [...http.bodyChunks] };
                hangUp(cut.http);
                done.then(() => this.giveBack(cut), () => this.drop(cut));
            }
        } catch (e) {
            error = e ?? new Error("The server stopped");
            if (guest) this.drop(guest);
        }
        await this.data.kv.flush();
        if (this.lines === lines) this.lines = null;
        this.data.cookies.store(http.headers);
        return result(http, lines, error);
    }

    // Without JSPI nothing can wait: sleeps are busy, and there are no sockets or databases.
    private serveSync(request: Request, body: Uint8Array): Served {
        const lines: string[] = [];
        const http = newHttpState();
        const ws = newWsState();
        let error: unknown;
        try {
            const { instance } = instantiate({
                module: this.module, request, body, bindings: this.bindings, http, ws, log: (line) => lines.push(line),
            });
            (instance.exports._start as () => void)();
            if (ws.upgraded) refuseUpgrade(http);
        } catch (e) {
            error = e ?? new Error("The server stopped");
        }
        this.data.cookies.store(http.headers);
        return result(http, lines, error);
    }

    private async fetch({ id, method, path, headers, body }: Extract<ToApp, { type: "fetch" }>): Promise<void> {
        const started = performance.now();
        const request = this.request(method, ORIGIN + path, headers);
        const head = (status: number, lines: string) => {
            this.post({ type: "head", id, status, headers: lines });
            this.post({ type: "access", method, path, status, ms: performance.now() - started });
        };
        if (!hasJspi) {
            const served = this.serveSync(request, body ?? nothing);
            if (served.log) this.log(served.log.trimEnd());
            if (served.error !== undefined) this.crashed("The server crashed", served.error);
            head(served.error === undefined ? served.status : 500, served.headers);
            this.post({ type: "chunk", id, data: served.body });
            return this.post({ type: "end", id });
        }

        let guest: Guest | undefined;
        let hasHead = false;
        let gone = false;
        this.fetches.set(id, () => {
            gone = true;
            if (guest?.busy) hangUp(guest.http);
        });
        try {
            await this.data.kv.ready;
            guest = await this.borrow(request, body ?? nothing);
            const { http } = guest;
            const done = guest.serve();
            await Promise.race([done, whenCommitted(http)]);
            if (gone) hangUp(http);
            else if (http.streaming && !http.ended) {
                this.data.cookies.store(http.headers);
                hasHead = true;
                head(http.status, headerLines(http.headers));
                for (const data of http.bodyChunks.splice(0)) this.post({ type: "chunk", id, data });
                http.streamWriter = writer((data) => this.post({ type: "chunk", id, data }));
            }
            await done;
            if (guest.accepted) refuseUpgrade(http);
            if (!hasHead && !gone) {
                this.data.cookies.store(http.headers);
                if (!http.committed && !http.ended) throw new Error("The server sent no response");
                hasHead = true;
                head(http.status, headerLines(http.headers));
                this.post({ type: "chunk", id, data: concatBytes(http.bodyChunks) });
            }
            this.giveBack(guest);
        } catch (e) {
            if (guest) this.drop(guest);
            if (!gone) {
                this.crashed("The server crashed", e);
                if (!hasHead) head(500, "");
            }
        } finally {
            this.fetches.delete(id);
            this.post({ type: "end", id });
        }
    }

    private request(method: string, url: string, lines: string): Request {
        const headers = parseHeaders(lines);
        const cookies = this.data.cookies.header(new URL(url).pathname);
        if (cookies && !headers.has("cookie")) headers.set("cookie", cookies);
        // A plain `Headers` keeps the names a `Request` would drop (Cookie, Host, ...).
        return { url, method, headers } as unknown as Request;
    }

    // --- Instances ---

    private primary(request?: Request): Promise<Guest> {
        if (this.main) return this.main;
        const starting = this.boot(request ?? this.request("GET", `${ORIGIN}/`, ""));
        this.main = starting;
        starting.catch(() => { if (this.main === starting) this.main = null; });
        return starting;
    }

    private async borrow(request: Request, body: Uint8Array): Promise<Guest> {
        const main = await this.primary(request);
        // Claimed without waiting in between: another request may be after it.
        let guest = main.busy ? this.spare.pop() : main;
        guest ??= await this.boot(request);
        guest.busy = true;
        guest.accepted = null;
        Object.assign(guest.http, newHttpState());
        guest.setRequest(request, body);
        return guest;
    }

    private giveBack(guest: Guest): void {
        guest.served++;
        guest.busy = false;
        void this.main?.then((main) => {
            if (guest !== main) {
                if (isHealthy(guest)) this.spare.push(guest);
            } else if (!isHealthy(guest)) this.main = null;
        });
    }

    /** A trapped instance can't be trusted, so what comes next starts another. */
    private drop(guest: Guest): void {
        void this.main?.then((main) => { if (main === guest) this.main = null; }, () => {});
    }

    private async boot(request: Request): Promise<Guest> {
        if (!supportsReuse(this.module)) throw new Error("this server was built with an older Ziex");
        const http = newHttpState();
        const ws: WsState = Object.assign(newWsState(), this.socketCalls(), {
            accept: (data: Uint8Array) => { guest.accepted = data; },
        });
        const inst = await park({
            module: this.module, request, bindings: this.bindings, http, ws, log: (line) => this.log(line),
        });
        const guest: Guest = { ...inst, event: socketEvents(inst), job: jobRunner(inst), http, served: 0, busy: false, accepted: null };
        return guest;
    }

    // --- Sockets ---

    private async connect({ id, path, protocols }: Extract<ToApp, { type: "connect" }>): Promise<void> {
        const started = performance.now();
        const conn: Connection = {
            id, path: new URL(ORIGIN + path).pathname, data: nothing, topics: new Set(), publishToSelf: false, open: false, idle: Promise.resolve(),
        };
        this.sockets.set(id, conn);
        const refuse = () => {
            if (this.sockets.delete(id)) this.post({ type: "close", id, code: 1006, reason: "", clean: false });
        };
        if (!hasJspi) {
            this.crashed("WebSockets", "this browser lacks WebAssembly JSPI");
            return refuse();
        }

        const request = this.request("GET", ORIGIN + path, [
            "connection: Upgrade",
            "upgrade: websocket",
            "sec-websocket-version: 13",
            `sec-websocket-key: ${btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(16))))}`,
            ...(protocols ? [`sec-websocket-protocol: ${protocols}`] : []),
        ].join("\n"));
        let guest: Guest | undefined;
        let accepted: Uint8Array | null;
        try {
            await this.data.kv.ready;
            guest = await this.borrow(request, nothing);
            await guest.serve();
            accepted = guest.accepted;
            this.data.cookies.store(guest.http.headers);
            const status = accepted ? 101 : guest.http.status;
            this.giveBack(guest);
            this.post({ type: "access", method: "GET", path, status, ms: performance.now() - started });
        } catch (e) {
            if (guest) this.drop(guest);
            this.crashed("The server crashed", e);
            return refuse();
        }
        if (!accepted) return refuse();
        // The preview may have closed it meanwhile.
        if (!this.sockets.has(id)) return;
        conn.data = accepted;
        conn.open = true;
        this.post({ type: "open", id });
        void this.dispatch(conn, EventKind.open, nothing);
    }

    private socketMessage(id: number, data: string | Uint8Array): void {
        const conn = this.sockets.get(id);
        if (!conn?.open) return;
        const text = typeof data === "string";
        void this.dispatch(conn, text ? EventKind.text : EventKind.binary, text ? textEncoder.encode(data) : data);
    }

    /** From either side: the app's `socket.close` and the preview's both end here. */
    private socketClose(id: number, code: number, reason: string): void {
        const conn = this.sockets.get(id);
        if (!conn) return;
        this.sockets.delete(id);
        this.post({ type: "close", id, code, reason, clean: true });
        if (!conn.open) return;
        this.closing.set(id, conn);
        void this.dispatch(conn, EventKind.close, nothing);
    }

    private dispatch(conn: Connection, kind: EventKind, message: Uint8Array): Promise<void> {
        return conn.idle = conn.idle.then(async () => {
            let guest: Guest | undefined;
            try {
                guest = await this.primary();
                await guest.event(kind, conn.id, conn.path, conn.data, message);
            } catch (e) {
                if (guest) this.drop(guest);
                this.crashed("The socket handler crashed", e);
            } finally {
                if (kind === EventKind.close) this.closing.delete(conn.id);
            }
        });
    }

    private socketCalls(): Partial<WsState> {
        const server = {
            send: (data: string | Uint8Array) => {
                if (this.selected && this.sockets.has(this.selected.id)) this.post({ type: "message", id: this.selected.id, data });
            },
            close: (code = 1000, reason = "") => { if (this.selected) this.socketClose(this.selected.id, code, reason); },
        } as unknown as WebSocket;
        return {
            server,
            select: (id) => { this.selected = this.sockets.get(id) ?? this.closing.get(id); },
            subscribe: (topic) => {
                const conn = this.selected;
                if (conn && validTopic(topic) && conn.topics.size < MAX_TOPICS) conn.topics.add(topic);
            },
            unsubscribe: (topic) => { this.selected?.topics.delete(topic); },
            isSubscribed: (topic) => this.selected?.topics.has(topic) ?? false,
            setPublishToSelf: (value) => { if (this.selected) this.selected.publishToSelf = value; },
            publish: (topic, data) => {
                const conn = this.selected;
                return conn ? this.fanOut(conn.path, topic, data, conn.publishToSelf ? null : conn) : 0;
            },
            broadcast: (path, topic, data) => this.fanOut(path, topic, data, null),
        };
    }

    private fanOut(path: string, topic: string, data: Uint8Array, skip: Connection | null): number {
        if (!validTopic(topic)) return 0;
        const payload = frameFor(data);
        let count = 0;
        for (const conn of this.sockets.values()) {
            if (conn === skip || !conn.open || conn.path !== path || !conn.topics.has(topic)) continue;
            this.post({ type: "message", id: conn.id, data: payload });
            count++;
        }
        return count;
    }

    // --- Jobs and emails ---

    private enqueue(body: unknown, delaySeconds = 0): void {
        const text = typeof body === "string" ? body : JSON.stringify(body) ?? "";
        this.schedule({ id: crypto.randomUUID(), body: text, attempts: 1 }, delaySeconds);
    }

    private schedule(job: Job, delaySeconds: number): void {
        const timer = setTimeout(() => {
            this.timers.delete(timer);
            void this.runJob(job);
        }, delaySeconds * 1000);
        this.timers.add(timer);
    }

    private async runJob(job: Job): Promise<void> {
        let wait = 0;
        let guest: Guest | undefined;
        try {
            guest = await this.primary();
            wait = await guest.job(job);
        } catch (e) {
            if (guest) this.drop(guest);
            this.crashed("A job crashed", e);
        }
        if (wait < 0) return;
        if (job.attempts > MAX_JOB_RETRIES) return this.log(`warning: a job failed ${job.attempts} times and was dropped`);
        this.schedule({ ...job, attempts: job.attempts + 1 }, wait);
    }

    private email(message: EmailMessage): { messageId: string } {
        const to = [...message.to ?? [], ...message.cc ?? [], ...message.bcc ?? []].map(address).join(", ");
        this.log(`info: email to ${to}: ${message.subject}\n${message.text ?? message.html ?? ""}`.trimEnd());
        return { messageId: crypto.randomUUID() };
    }

    // --- Output ---

    private log(line: string, failed = false): void {
        if (this.lines) this.lines.push(line);
        else this.post({ type: "log", text: line, failed });
    }

    private crashed(what: string, error: unknown): void {
        this.post({ type: "log", text: `error: ${what}: ${messageOf(error)}`, failed: true });
    }
}

// A socket route opened as a page; the native server's answer.
function refuseUpgrade(http: HttpState): void {
    http.status = 400;
    http.headers = new Headers({ "content-type": "text/plain" });
    http.bodyChunks = [textEncoder.encode("Invalid WebSocket handshake")];
    http.committed = true;
}

function address(to: EmailAddress): string {
    return typeof to === "string" ? to : `${to.name} <${to.email}>`;
}

function messageOf(error: unknown): string {
    return error instanceof Error ? error.message : String(error);
}

function writer(write: (chunk: Uint8Array) => void): WritableStreamDefaultWriter<Uint8Array> {
    return {
        write: async (chunk: Uint8Array) => write(chunk),
        close: async () => {},
    } as unknown as WritableStreamDefaultWriter<Uint8Array>;
}

// Nobody reads the response anymore. A handler can't be told, so one that goes on writing is
// stopped: throwing here traps it.
function hangUp(http: HttpState): void {
    const until = Date.now() + HANG_UP_GRACE_MS;
    http.bodyChunks = [];
    http.streamWriter = {
        write: () => {
            if (Date.now() > until) throw new Error("the client is gone");
        },
        close: () => {},
    } as unknown as WritableStreamDefaultWriter<Uint8Array>;
}

async function cutoff(http: HttpState): Promise<false> {
    await whenCommitted(http);
    if (!http.streaming || !http.headers.get("content-type")?.includes("event-stream")) return new Promise(() => {});
    await new Promise((resolve) => setTimeout(resolve, STREAM_CUTOFF_MS));
    return false;
}

function result(http: HttpState, lines: string[], error?: unknown): Served {
    const log = lines.length ? lines.join("\n") + "\n" : "";
    const served: Served = { status: http.status, headers: headerLines(http.headers), body: concatBytes(http.bodyChunks), log };
    if (error !== undefined) served.error = messageOf(error);
    else if (!http.committed && !http.ended) served.error = "The server sent no response";
    return served;
}

function headerLines(headers: Headers): string {
    let lines = "";
    headers.forEach((value, name) => {
        if (name !== "set-cookie") lines += `${name}: ${value}\n`;
    });
    for (const cookie of headers.getSetCookie?.() ?? []) lines += `set-cookie: ${cookie}\n`;
    return lines;
}

function parseHeaders(text: string): Headers {
    const headers = new Headers();
    for (const line of text.split("\n")) {
        const colon = line.indexOf(":");
        if (colon <= 0) continue;
        try {
            headers.append(line.slice(0, colon).trim(), line.slice(colon + 1).trim());
        } catch {
            // Invalid name or value.
        }
    }
    return headers;
}
