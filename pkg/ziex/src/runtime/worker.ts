import { writeBytesOut, type WasmAllocRef } from "../wasm/mem";
import { ZxBridgeCore, wrapPromisingExport } from "../wasm/core";
import { createFsHandlers, mountFs } from "./io/fs";
import { hasJspi } from "./jspi";
import { unsupported, type Handlers } from "./host";
import { bindCallbacks, fn as jsFunction, webHelpers } from "../wasm/js";
import { memoryIO } from "../wasm/mem";

// `zx.worker(M)` calls: the page sends encoded arguments to a Worker running M's wasm
// (`zx.Worker.serve`) and suspends until it replies. One Worker per wasm URL, started
// on first call and shared by every page; the Worker runs this same script.

type Request = { id: number; fn: number; args: ArrayBuffer };
type Reply = { id: number; reply?: ArrayBuffer; error?: string };
type Init = { init: string };
// Sent once when the wasm couldn't start, right before the Worker closes itself.
type Dead = { dead: string };

class WorkerClient {
    private worker: Worker;
    private entry: string;
    private pending = new Map<number, (reply: Uint8Array | number) => void>();
    private nextId = 1;

    constructor(scriptUrl: string, wasmUrl: string, onDead: () => void) {
        // A blob entry lets the bindings come from another origin; they start `runWorker` themselves.
        const source = `importScripts(${JSON.stringify(scriptUrl)});`;
        this.entry = URL.createObjectURL(new Blob([source], { type: "text/javascript" }));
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

/** `dispose` terminates the workers, whose wasm would otherwise outlive the page's instance. */
export function createWorkerHandlers(
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
    scriptUrl: string | undefined,
): { handlers: Handlers; dispose(): void } {
    const workers = new Map<string, WorkerClient>();
    const decoder = new TextDecoder();
    const clientFor = (urlPtr: number, urlLen: number): WorkerClient | null => {
        if (!scriptUrl) {
            console.error("zx: zx.worker needs the bindings script URL (InitOptions.workerScript)");
            return null;
        }
        const url = new URL(decoder.decode(new Uint8Array(getMemory().buffer, urlPtr >>> 0, urlLen >>> 0)), location.href).href;
        let client = workers.get(url);
        if (!client) {
            const created: WorkerClient = new WorkerClient(scriptUrl, url, () => {
                if (workers.get(url) === created) workers.delete(url);
            });
            client = created;
            workers.set(url, client);
        }
        return client;
    };
    const handlers: Handlers = {
        worker_call: (urlPtr, urlLen, fn, argsPtr, argsLen, out) => {
            if (!hasJspi || typeof Worker === "undefined") return unsupported;
            const client = clientFor(urlPtr, urlLen);
            if (!client) return unsupported;
            const args = new Uint8Array(getMemory().buffer, argsPtr >>> 0, argsLen >>> 0);
            return client.call(fn, args).then((reply) =>
                typeof reply === "number" ? reply : writeBytesOut(getMemory, allocRef, out, reply));
        },
        // `zx.workerPost`: returns at once; the Zig callback gets the reply bytes (or an error code).
        worker_post: (urlPtr, urlLen, fn, argsPtr, argsLen, callback) => {
            if (typeof Worker === "undefined") return unsupported;
            const client = clientFor(urlPtr, urlLen);
            if (!client) return unsupported;
            const args = new Uint8Array(getMemory().buffer, argsPtr >>> 0, argsLen >>> 0);
            void client.call(fn, args).then((reply) => jsFunction(callback)?.(reply));
            return 0;
        },
    };
    return {
        handlers,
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
    const module = response.headers.get("content-type")?.startsWith("application/wasm")
        ? await WebAssembly.compileStreaming(response)
        : await WebAssembly.compile(await response.arrayBuffer());

    const bridgeRef: [ZxBridgeCore | null] = [null];
    const imports = ZxBridgeCore.createImportObject(bridgeRef, handlers) as unknown as WebAssembly.Imports;
    let raw: WorkerExports | null = null;
    imports.__zx_web = await workerWebImports(url, module, getMemory, () => raw && ((size: number) => raw!.__zx_alloc(size)));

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

type WebGlobal = { __zx_web?: ((helpers: ReturnType<typeof webHelpers>) => Record<string, Function>) | false };

/**
 * Browser bindings for the worker's wasm, from the `<wasm>.web.js` glue built beside it:
 * what a worker has (OffscreenCanvas, WebCodecs, fetch, …) works; DOM bindings throw
 * when called, as the APIs behind them don't exist here.
 */
async function workerWebImports(
    url: string,
    module: WebAssembly.Module,
    getMemory: () => WebAssembly.Memory,
    alloc: () => ((size: number) => number) | null,
): Promise<Record<string, Function>> {
    const wanted = WebAssembly.Module.imports(module).filter((imp) => imp.module === "__zx_web");
    let shims: Record<string, Function> = {};
    const glue = new URL(url, location.href);
    if (wanted.length > 0 && glue.pathname.endsWith(".wasm")) {
        glue.pathname = glue.pathname.replace(/\.wasm$/, ".web.js");
        try {
            await import(/* @vite-ignore */ glue.href);
            const factory = (globalThis as WebGlobal).__zx_web;
            if (factory) shims = factory(webHelpers(memoryIO(getMemory), alloc));
        } catch (error) {
            console.error(`zx: failed to load worker bindings from ${glue.href}`, error);
        }
    }
    for (const imp of wanted) {
        if (imp.name in shims) continue;
        shims[imp.name] = () => {
            throw new Error(`zx: "${imp.name}" is not available in a worker`);
        };
    }
    return shims;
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
