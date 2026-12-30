import { guestIO, memoryIO, type WasmAllocRef } from "../runtime/mem";
import { createFsHandlers, mountFs } from "../runtime/io/fs";
import { hasJspi } from "../runtime/jspi";
import { unsupported, type Handlers } from "../runtime/host";
import { ZxBridgeCore, wrapPromisingExport } from "./core";
import { compileResponse, createWebImports, loadGlue, webImportsOf } from "./glue";
import { bindCallbacks, fn as jsFunction, webHelpers } from "./js";

// `zx.worker(M)` calls: the page sends encoded arguments to a Worker running M's wasm
// (`zx.Worker.serve`) and suspends until it replies. One Worker per wasm URL, started on
// first call or by `zx.Worker.preload`, and shared by every page; the Worker runs this same
// script. With `instances: .one`, one Worker serves every tab of the origin (`TabsClient`).

type Request = { id: number; fn: number; args: ArrayBuffer };
type Reply = { id: number; reply?: ArrayBuffer; error?: string };
type Init = { init: string };
// Sent once when the wasm couldn't start, right before the Worker closes itself.
type Dead = { dead: string };

type Client = {
    /** Starts the Worker now rather than on the first call. */
    start(): void;
    call(fn: number, args: Uint8Array): Promise<Uint8Array | number>;
    terminate(): void;
};

class WorkerClient implements Client {
    private worker: Worker;
    private entry: string;
    private pending = new Map<number, (reply: Uint8Array | number) => void>();
    private nextId = 1;

    constructor(scriptUrl: string, wasmUrl: string, onDead: () => void) {
        // The bindings start `runWorker` themselves. From another origin they need a blob entry,
        // in which relative URLs don't resolve. Browser extensions only allow their own files.
        const source = `importScripts(${JSON.stringify(scriptUrl)});`;
        const isDirect = /^[a-z-]+-extension:/.test(scriptUrl) || new URL(scriptUrl, location.href).origin === location.origin;
        this.entry = isDirect
            ? scriptUrl
            : URL.createObjectURL(new Blob([source], { type: "text/javascript" }));
        this.worker = new Worker(this.entry);
        this.worker.onmessage = ({ data }: MessageEvent<Reply | Dead>) => {
            // Its init failed and it closed, letting go of what it held (OPFS files):
            // the next call starts a new one.
            if ("dead" in data) {
                this.terminate();
                onDead();
                return;
            }
            const resolve = this.pending.get(data.id);
            if (!resolve) return;
            this.pending.delete(data.id);
            if (data.error) console.error(`zx: worker ${wasmUrl}: ${data.error}`);
            resolve(data.reply ? new Uint8Array(data.reply) : -1);
        };
        this.worker.onerror = (event) => {
            console.error(`zx: worker ${wasmUrl} failed:`, event.message);
            this.failPending();
        };
        this.worker.postMessage({ init: wasmUrl } satisfies Init);
    }

    start(): void {}

    terminate(): void {
        this.worker.terminate();
        URL.revokeObjectURL(this.entry);
        this.failPending();
    }

    private failPending(): void {
        for (const resolve of this.pending.values()) resolve(unsupported);
        this.pending.clear();
    }

    call(fn: number, args: Uint8Array): Promise<Uint8Array | number> {
        const id = this.nextId++;
        const copy = args.slice();
        return new Promise((resolve) => {
            this.pending.set(id, resolve);
            this.worker.postMessage({ id, fn, args: copy.buffer } satisfies Request, [copy.buffer]);
        });
    }
}

// `instances: .one` (`zx.Worker.Options`) across tabs: one worker for the origin, run by
// the tab that holds a Web Lock. Other tabs send it their calls over BroadcastChannels and
// it replies on each tab's own channel. Closing that tab frees the lock; the next tab in
// line starts a Worker, says so, and every tab resends what it's still waiting on.
type TabCall = { from: string; id: number; fn: number; args: ArrayBuffer };
type TabReply = { id: number; reply?: ArrayBuffer; failed?: number };
type TabNews = { leader: string };

class TabsClient implements Client {
    private tab = crypto.randomUUID();
    private base: string;
    private local: WorkerClient | null = null;
    private leading = false;
    private eager = false;
    private pending = new Map<number, { fn: number; args: Uint8Array; resolve: (reply: Uint8Array | number) => void }>();
    private nextId = 1;
    private news: BroadcastChannel;
    private inbox: BroadcastChannel;
    private calls: BroadcastChannel | null = null;
    private stop = new AbortController();
    private release: () => void = () => {};
    private scriptUrl: string;
    private wasmUrl: string;

    constructor(scriptUrl: string, wasmUrl: string) {
        this.scriptUrl = scriptUrl;
        this.wasmUrl = wasmUrl;
        this.base = `zx:worker:${wasmUrl}`;
        this.news = new BroadcastChannel(this.base);
        this.news.onmessage = ({ data }: MessageEvent<TabNews>) => {
            if (!this.leading && data.leader !== this.tab) this.resend();
        };
        this.inbox = new BroadcastChannel(`${this.base}:${this.tab}`);
        this.inbox.onmessage = ({ data }: MessageEvent<TabReply>) =>
            this.settle(data.id, data.reply ? new Uint8Array(data.reply) : data.failed ?? -1);
        // Waits in line for the lock; aborted by `terminate`.
        navigator.locks
            .request(this.base, { signal: this.stop.signal }, () => this.lead())
            .catch((err) => {
                if ((err as DOMException)?.name !== "AbortError") console.error(`zx: worker ${wasmUrl}: lock:`, err);
            });
    }

    // Holds the lock until `terminate` (or the tab closes, which frees it).
    private lead(): Promise<void> {
        this.leading = true;
        // Listening before saying so: tabs resend on the news, and nothing must be lost.
        this.calls = new BroadcastChannel(`${this.base}:calls`);
        this.calls.onmessage = ({ data }: MessageEvent<TabCall>) => void this.serve(data);
        this.news.postMessage({ leader: this.tab } satisfies TabNews);
        if (this.eager) this.worker();
        // This tab's own calls went to the tab that led before; run them here now.
        this.resend();
        return new Promise((resolve) => (this.release = resolve));
    }

    // Only the leading tab has a Worker to start.
    start(): void {
        this.eager = true;
        if (this.leading) this.worker();
    }

    private worker(): WorkerClient {
        if (!this.local) {
            const created: WorkerClient = new WorkerClient(this.scriptUrl, this.wasmUrl, () => {
                if (this.local === created) this.local = null;
            });
            this.local = created;
        }
        return this.local;
    }

    private async serve({ from, id, fn, args }: TabCall): Promise<void> {
        const reply = await this.worker().call(fn, new Uint8Array(args));
        // The destination is fixed when posting, so closing right after still delivers.
        const out = new BroadcastChannel(`${this.base}:${from}`);
        if (typeof reply === "number") out.postMessage({ id, failed: reply } satisfies TabReply);
        else out.postMessage({ id, reply: reply.buffer as ArrayBuffer } satisfies TabReply);
        out.close();
    }

    private send(id: number, fn: number, args: Uint8Array): void {
        if (this.leading) {
            void this.worker().call(fn, args).then((reply) => this.settle(id, reply));
            return;
        }
        // Lost if no tab leads right now; the next leader's news has it sent again.
        const calls = new BroadcastChannel(`${this.base}:calls`);
        calls.postMessage({ from: this.tab, id, fn, args: args.slice().buffer } satisfies TabCall);
        calls.close();
    }

    private resend(): void {
        for (const [id, call] of this.pending) this.send(id, call.fn, call.args);
    }

    private settle(id: number, reply: Uint8Array | number): void {
        const call = this.pending.get(id);
        if (!call) return;
        this.pending.delete(id);
        call.resolve(reply);
    }

    call(fn: number, args: Uint8Array): Promise<Uint8Array | number> {
        const id = this.nextId++;
        const copy = args.slice();
        return new Promise((resolve) => {
            this.pending.set(id, { fn, args: copy, resolve });
            this.send(id, fn, copy);
        });
    }

    terminate(): void {
        this.stop.abort();
        this.release();
        this.leading = false;
        this.calls?.close();
        this.news.close();
        this.inbox.close();
        this.local?.terminate();
        this.local = null;
        for (const call of this.pending.values()) call.resolve(unsupported);
        this.pending.clear();
    }
}

const hasTabLocks = () => typeof navigator !== "undefined" && "locks" in navigator && typeof BroadcastChannel !== "undefined";

/** `dispose` terminates the workers, whose wasm would otherwise outlive the page's instance. */
export function createWorkerHandlers(
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
    scriptUrl: string | undefined,
): { handlers: Handlers; startPreloaded(): void; dispose(): void } {
    const workers = new Map<string, Client>();
    const mem = guestIO(getMemory, allocRef);
    // `instances` is `zx.Worker.Options.Instances`: 1 shares one worker across tabs.
    const clientFor = (href: string, instances: number): Client | null => {
        if (!scriptUrl) {
            console.error("zx: zx.worker needs the bindings script URL (InitOptions.workerScript)");
            return null;
        }
        const url = new URL(href, location.href).href;
        let client = workers.get(url);
        if (!client) {
            if (instances === 1 && hasTabLocks()) {
                client = new TabsClient(scriptUrl, url);
            } else {
                const created: WorkerClient = new WorkerClient(scriptUrl, url, () => {
                    if (workers.get(url) === created) workers.delete(url);
                });
                client = created;
            }
            workers.set(url, client);
        }
        return client;
    };
    const handlers: Handlers = {
        worker_call: (urlPtr, urlLen, fn, argsPtr, argsLen, out, instances) => {
            if (!hasJspi || typeof Worker === "undefined") return unsupported;
            const client = clientFor(mem.readString(urlPtr, urlLen), instances);
            if (!client) return unsupported;
            return client.call(fn, mem.bytes(argsPtr, argsLen)).then((reply) =>
                typeof reply === "number" ? reply : mem.writeOut(out, reply));
        },
        // `zx.workerPost`: returns at once; the Zig callback gets the reply bytes (or an error code).
        worker_post: (urlPtr, urlLen, fn, argsPtr, argsLen, callback, instances) => {
            if (typeof Worker === "undefined") return unsupported;
            const client = clientFor(mem.readString(urlPtr, urlLen), instances);
            if (!client) return unsupported;
            void client.call(fn, mem.bytes(argsPtr, argsLen)).then((reply) => jsFunction(callback)?.(reply));
            return 0;
        },
    };
    return {
        handlers,
        // The page's `zx.Worker.preload` links.
        startPreloaded() {
            if (typeof Worker === "undefined") return;
            for (const link of document.querySelectorAll<HTMLLinkElement>('link[rel="zx-worker"]')) {
                // Without JSPI the page can't call it.
                if (!hasJspi && link.dataset.calls !== "post") continue;
                clientFor(link.href, link.dataset.instances === "one" ? 1 : 0)?.start();
            }
        },
        dispose() {
            for (const client of workers.values()) client.terminate();
            workers.clear();
        },
    };
}

type WorkerExports = {
    memory: WebAssembly.Memory;
    __zx_alloc(size: number): number;
    __zx_free(ptr: number, size: number): void;
    __zx_worker_init(): number | Promise<number>;
    __zx_worker_call(fn: number, ptr: number, len: number, out: number): number | Promise<number>;
};

// Worker side: instantiate the wasm from the first message, then serve calls in order.
type WorkerScope = {
    onmessage: ((event: MessageEvent<Init | Request>) => void) | null;
    postMessage(message: Reply | Dead, transfer?: Transferable[]): void;
    close(): void;
};

export function runWorker(scope: WorkerScope): void {
    let ready: Promise<WorkerExports> | null = null;
    let queue: Promise<unknown> = Promise.resolve();

    scope.onmessage = ({ data }: MessageEvent<Init | Request>) => {
        if ("init" in data) {
            ready = start(data.init);
            ready.catch((err) => {
                setTimeout(() => { throw err; });
                // A failed init can leave files open (its database); closing frees them.
                // Calls already queued answer with the error first.
                queue = queue.then(() => {
                    scope.postMessage({ dead: String(err) } satisfies Dead);
                    scope.close();
                });
            });
            return;
        }
        const request = data;
        queue = queue.then(async () => {
            try {
                const ex = await ready!;
                scope.postMessage(...reply(request.id, await serveCall(ex, request)));
            } catch (err) {
                scope.postMessage({ id: request.id, error: String(err) } satisfies Reply);
            }
        });
    };
}

function reply(id: number, bytes: Uint8Array | null): [Reply, Transferable[]] {
    if (!bytes) return [{ id }, []];
    return [{ id, reply: bytes.buffer as ArrayBuffer }, [bytes.buffer as ArrayBuffer]];
}

async function start(url: string): Promise<WorkerExports> {
    let memory: WebAssembly.Memory;
    const getMemory = () => memory;
    const handlers: Handlers = createFsHandlers(await mountFs(), getMemory);
    const response = await fetch(url);
    if (!response.ok) throw new Error(`zx: worker wasm ${url}: HTTP ${response.status}`);
    const module = await compileResponse(response);

    const bridgeRef: [ZxBridgeCore | null] = [null];
    const imports = ZxBridgeCore.createImportObject(bridgeRef, handlers) as unknown as WebAssembly.Imports;
    let raw: WorkerExports | null = null;
    // What a worker has (OffscreenCanvas, WebCodecs, fetch, ...) works; DOM bindings throw when called.
    imports.__zx_web = createWebImports(
        module,
        webImportsOf(module).length > 0 && await loadGlue(url),
        webHelpers(memoryIO(getMemory), () => raw && ((size: number) => raw!.__zx_alloc(size))),
        (name) => `zx: "${name}" is not available in a worker`,
    );

    const instance = await WebAssembly.instantiate(module, imports);
    raw = instance.exports as unknown as WorkerExports;
    // JS → Zig callbacks (`js.Callback`): decoder outputs, promise executors, events.
    bindCallbacks(wrapPromisingExport(instance.exports.__zx_js_cb as Parameters<typeof bindCallbacks>[0]));
    memory = raw.memory;
    bridgeRef[0] = new ZxBridgeCore(instance.exports);
    const ex: WorkerExports = {
        ...raw,
        __zx_worker_init: wrapPromisingExport(raw.__zx_worker_init)!,
        __zx_worker_call: wrapPromisingExport(raw.__zx_worker_call)!,
    };
    if ((await ex.__zx_worker_init()) < 0) throw new Error(`zx: worker ${url}: init failed`);
    return ex;
}

async function serveCall(ex: WorkerExports, request: Request): Promise<Uint8Array | null> {
    const len = request.args.byteLength;
    const argsPtr = len > 0 ? ex.__zx_alloc(len) >>> 0 : 0;
    if (len > 0) new Uint8Array(ex.memory.buffer, argsPtr, len).set(new Uint8Array(request.args));
    const outPtr = ex.__zx_alloc(4) >>> 0;
    try {
        const n = await ex.__zx_worker_call(request.fn, argsPtr, len, outPtr);
        if (n < 0) return null;
        const replyPtr = new DataView(ex.memory.buffer).getUint32(outPtr, true);
        const bytes = new Uint8Array(ex.memory.buffer, replyPtr, n).slice();
        ex.__zx_free(replyPtr, n);
        return bytes;
    } finally {
        if (len > 0) ex.__zx_free(argsPtr, len);
        ex.__zx_free(outPtr, 4);
    }
}
