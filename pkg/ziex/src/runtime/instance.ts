import { ZxWasiBridge } from "../wasm/wasi";
import { bindWasmAlloc, type WasmAllocRef } from "../wasm/mem";
import { createFetchHandlers, type AssetsFetcher } from "./fetch";
import { createIoHandlers } from "./io";
import { createKvHandlers } from "./kv/extern";
import { createDbHandlers } from "./db/extern";
import { createEnvHandlers } from "./env";
import { createEmailHandlers, type EmailBinding } from "./email";
import { createBucketHandlers, type BucketBinding } from "./bucket";
import { createHostImports, type Handlers } from "./host";
import { createWasiImports, ProcExit, type WASI } from "./wasi";
import { createHttpHandlers, type HttpState } from "./http";
import { createWsHandlers, type WsState } from "./ws";
import { Suspending, createSuspendGate, promising } from "./jspi";
import { CallbackType_Task } from "../wasm/constants";
import { get, put, del, list } from "./kv/memory";
import type { KVNamespace } from "./kv";
import type { Database } from "./db";

export type ImportsFactory = (mem: () => WebAssembly.Memory) => WebAssembly.Imports;

export type Bindings = {
    env?: unknown;
    kv: Record<string, KVNamespace>;
    db: Record<string, Database>;
    email?: Record<string, EmailBinding>;
    bucket?: Record<string, BucketBinding>;
    /** Serves the app's own static files to its fetches (Cloudflare `ASSETS`). */
    assets?: AssetsFetcher;
    imports?: ImportsFactory;
    wasi?: WASI;
};

export function defaultKV(): Record<string, KVNamespace> {
    return { default: { get, put, del, list } };
}

// proc_exit is a normal guest exit.
export function isProcExit(e: unknown): boolean {
    return e instanceof ProcExit || (e instanceof Error && e.message.startsWith("proc_exit"));
}

function createSysHandlers(onPark?: () => void): Handlers {
    return {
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
    const decoder = new TextDecoder();
    return {
        log: (level: number, ptr: number, len: number) => {
            const msg = decoder.decode(new Uint8Array(memory().buffer, ptr >>> 0, len >>> 0));
            log(`${levelNames[level] ?? "info"}: ${msg}`);
        },
    };
}

export type InstantiateOptions = Bindings & {
    module: WebAssembly.Module;
    request: Request;
    stdinData?: Uint8Array;
    http: HttpState;
    ws: WsState;
    extraArgs?: string[];
    onPark?: () => void;
    // Read per call so a reused instance sees the current request's env.
    getEnv?: () => unknown;
    // Read per call, as `getEnv`.
    getAssets?: () => AssetsFetcher | undefined;
    /** Receives the guest's log lines and stderr instead of the console. */
    log?: (line: string) => void;
};

export type Instance = {
    instance: WebAssembly.Instance;
    memory: () => WebAssembly.Memory;
    setRequest: (request: Request, stdin?: Uint8Array) => void;
    /** Enters an export that may suspend; every such call goes through it (needs JSPI). */
    promising: <F extends (...args: any[]) => any>(fn: F) => (...args: Parameters<F>) => Promise<unknown>;
};

// Each unfinished task may hold a 1 MiB wasm stack; a Worker has 128 MB in all.
const MAX_SERVER_TASKS = 16;

export function instantiate(opts: InstantiateOptions): Instance {
    const { wasiImport, setMemory, setRequest: setWasiRequest } = createWasiImports({
        request: opts.request,
        stdinData: opts.stdinData,
        extraArgs: opts.extraArgs,
        env: opts.env,
        log: opts.log,
    });
    // The app's own origin, for fetches it makes to itself (fetch.ts `fetchVia`).
    let origin = new URL(opts.request.url).origin;
    const setRequest = (request: Request, stdin?: Uint8Array) => {
        origin = new URL(request.url).origin;
        setWasiRequest(request, stdin);
    };
    const getLocal = () => {
        const assets = opts.getAssets ? opts.getAssets() : opts.assets;
        return assets ? { origin, assets } : undefined;
    };

    let wasmMemory: WebAssembly.Memory = null!;
    const memory = () => wasmMemory;
    const bridgeRef: [ZxWasiBridge | null] = [null];
    const allocRef: WasmAllocRef = [null];
    // Calls that suspend at once (the request, its tasks) each need their own stack.
    const gate = createSuspendGate();
    const enter = <F extends (...args: any[]) => any>(fn: F) => gate ? gate.promising(fn) : promising!(fn);
    let runTask: ((id: number) => void) | undefined;

    const handlers: Handlers = {
        ...createSysHandlers(opts.onPark),
        ...createIoHandlers(memory, (id) => runTask?.(id), { maxTasks: MAX_SERVER_TASKS }),
        ...createWsHandlers(memory, opts.ws),
        ...createHttpHandlers(memory, opts.http),
        ...createFetchHandlers(memory, allocRef, getLocal),
        ...createEnvHandlers(opts.getEnv ?? (() => opts.env), memory, allocRef),
        ...createEmailHandlers(opts.email, memory, allocRef),
        ...createBucketHandlers(opts.bucket, memory, allocRef),
    };
    if (typeof __FEAT_KV_SERVER__ === "undefined" || __FEAT_KV_SERVER__) {
        Object.assign(handlers, createKvHandlers(opts.kv, memory, allocRef));
    }
    if (typeof __FEAT_DB__ === "undefined" || __FEAT_DB__) {
        Object.assign(handlers, createDbHandlers(opts.db, memory, allocRef));
    }

    const bridge = ZxWasiBridge.createImportObject(bridgeRef);
    const importObject: WebAssembly.Imports = {
        wasi_snapshot_preview1: { ...opts.wasi?.wasiImport, ...wasiImport },
        ...opts.imports?.(memory),
        ...bridge,
        __zx: { ...bridge.__zx, ...(opts.log && logImport(memory, opts.log)), ...createHostImports(handlers, gate) },
    };

    const instance = new WebAssembly.Instance(opts.module, importObject);
    wasmMemory = instance.exports.memory as WebAssembly.Memory;
    setMemory(wasmMemory);
    bridgeRef[0] = new ZxWasiBridge(instance.exports);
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
