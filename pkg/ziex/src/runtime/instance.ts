import { ServerBridge, baseImports } from "./bridge";
import { createRequestHandlers } from "./request";
import { bindWasmAlloc, memoryIO, type WasmAllocRef } from "./mem";
import { createFetchHandlers, type AssetsFetcher } from "./fetch";
import { createIoHandlers } from "./io";
import { createKvHandlers } from "./kv/handlers";
import { createEnvHandlers } from "./env";
import { createEmailHandlers, type EmailBinding } from "./email";
import { createBucketHandlers, type BucketBinding } from "./bucket";
import { createHostImports, type Handlers } from "./host";
import { createHttpHandlers, type HttpState } from "./http";
import { createWsHandlers, type WsState } from "./ws";
import { Suspending, createSuspendGate, promising } from "./jspi";
import { CallbackType_Task } from "./constants";
import * as memoryKV from "./kv/memory";
import type { KVNamespace } from "./kv";
import { createDbHandlers, type Database } from "./db";

export type ImportsFactory = (mem: () => WebAssembly.Memory) => WebAssembly.Imports;

/** What an app's host ops reach, by binding name. */
export type Bindings = {
    env?: unknown;
    /** `{ default: env.KV, otherName: env.OTHER_KV }`; in memory when left out. */
    kv?: Record<string, KVNamespace>;
    /** `{ default: env.DB, analytics: env.ANALYTICS_DB }` */
    db?: Record<string, Database>;
    /** `{ default: env.EMAIL }` */
    email?: Record<string, EmailBinding>;
    /** `{ default: env.BUCKET }` */
    bucket?: Record<string, BucketBinding>;
    /** Serves the app's own static files to its fetches (Cloudflare `ASSETS`). */
    assets?: AssetsFetcher;
};

export function defaultKV(): Record<string, KVNamespace> {
    return { default: memoryKV };
}

function createSysHandlers(onPark?: () => void): Handlers {
    return {
        sys_reuse: () => (onPark ? 1 : 0),
        // Never resolves: the parked instance serves via `__zx_serve`.
        sys_park: () => {
            if (!Suspending) throw new Error("park requires WebAssembly JSPI");
            onPark?.();
            return new Promise<void>(() => {});
        },
    };
}

const levelNames = ["error", "warning", "info", "debug"];

// `std.log`'s default format, `level: message`.
function logImport(memory: () => WebAssembly.Memory, log: (line: string) => void) {
    const { readString } = memoryIO(memory);
    return {
        log: (level: number, ptr: number, len: number) => log(`${levelNames[level] ?? "info"}: ${readString(ptr, len)}`),
    };
}

export type InstantiateOptions = {
    /** Read live, so a reused instance sees the current request's. */
    bindings: Bindings;
    module: WebAssembly.Module;
    request: Request;
    body?: Uint8Array;
    imports?: ImportsFactory;
    http: HttpState;
    ws: WsState;
    onPark?: () => void;
    /** Receives the guest's log lines instead of the console. */
    log?: (line: string) => void;
};

export type Instance = {
    instance: WebAssembly.Instance;
    memory: () => WebAssembly.Memory;
    setRequest: (request: Request, body?: Uint8Array) => void;
    /** Enters an export that may suspend; every such call goes through it (needs JSPI). */
    promising: <F extends (...args: any[]) => any>(fn: F) => (...args: Parameters<F>) => Promise<unknown>;
};

// Each unfinished task may hold a 1 MiB wasm stack; a Worker has 128 MB in all.
const MAX_SERVER_TASKS = 16;

export function instantiate(opts: InstantiateOptions): Instance {
    const { bindings } = opts;
    // The app's own origin, for fetches it makes to itself (fetch.ts `fetchVia`).
    let origin = new URL(opts.request.url).origin;
    let current = { request: opts.request, body: opts.body };
    const setRequest = (request: Request, body?: Uint8Array) => {
        origin = new URL(request.url).origin;
        current = { request, body };
    };
    const getLocal = () => bindings.assets && { origin, assets: bindings.assets };

    let wasmMemory: WebAssembly.Memory = null!;
    const memory = () => wasmMemory;
    const bridgeRef: [ServerBridge | null] = [null];
    const allocRef: WasmAllocRef = [null];
    // Calls that suspend at once (the request, its tasks) each need their own stack.
    const gate = createSuspendGate();
    const enter = <F extends (...args: any[]) => any>(fn: F) => gate ? gate.promising(fn) : promising!(fn);
    let runTask: ((id: number) => void) | undefined;

    const handlers: Handlers = {
        ...createSysHandlers(opts.onPark),
        ...createRequestHandlers(() => current, memory, allocRef),
        ...createIoHandlers(memory, (id) => runTask?.(id), { maxTasks: MAX_SERVER_TASKS }),
        ...createWsHandlers(memory, opts.ws),
        ...createHttpHandlers(memory, opts.http),
        ...createFetchHandlers(memory, allocRef, getLocal),
        ...createEnvHandlers(() => bindings.env, memory, allocRef),
        ...createEmailHandlers(bindings.email, memory, allocRef),
        ...createBucketHandlers(bindings.bucket, memory, allocRef),
    };
    if (typeof __FEAT_KV_SERVER__ === "undefined" || __FEAT_KV_SERVER__) {
        Object.assign(handlers, createKvHandlers(bindings.kv ?? defaultKV(), memory, allocRef));
    }
    if (typeof __FEAT_DB__ === "undefined" || __FEAT_DB__) {
        Object.assign(handlers, createDbHandlers(bindings.db ?? {}, memory, allocRef));
    }

    const importObject: WebAssembly.Imports = {
        ...opts.imports?.(memory),
        __zx: { ...baseImports(bridgeRef), ...(opts.log && logImport(memory, opts.log)), ...createHostImports(handlers, gate) },
    };

    const instance = new WebAssembly.Instance(opts.module, importObject);
    wasmMemory = instance.exports.memory as WebAssembly.Memory;
    bridgeRef[0] = new ServerBridge(instance.exports);
    bindWasmAlloc(allocRef, instance.exports);
    const callback = instance.exports.__zx_cb as ((...args: any[]) => void) | undefined;
    if (gate && callback) {
        gate.attach(
            instance.exports.__stack_pointer as WebAssembly.Global | undefined,
            allocRef[0]!,
            instance.exports.__zx_free as (ptr: number, size: number) => void,
        );
        const cb = gate.promising(callback);
        runTask = (id) => void cb(CallbackType_Task, BigInt(id), 0n, 0n, 0n).catch((e) => console.error(e));
    }
    return { instance, memory, setRequest, promising: enter };
}
