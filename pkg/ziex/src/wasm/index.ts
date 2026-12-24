export {
    CallbackType_Event,
    CallbackType_FetchSuccess,
    CallbackType_FetchError,
    CallbackType_WebSocketOpen,
    CallbackType_WebSocketMessage,
    CallbackType_WebSocketError,
    CallbackType_WebSocketClose,
} from "./constants";
export {
    wasm,
    textDecoder,
    textEncoder,
    getMemoryView,
    readString,
    writeBytes,
    writeBytesOut,
    writeJsonOut,
    bindWasmAlloc,
    ZxBridgeCore,
} from "./core";
export type { CallbackHandler, WasmAllocRef } from "./core";
export { R, ref, deref, unref } from "./js";

import {
    ZxBridgeCore,
    wasm,
    mem,
    wrapPromisingExport,
    invokeWasmExport,
    readString,
    textDecoder,
    textEncoder,
    getMemoryView,
} from "./core";
import { bindWasmAlloc, type WasmAllocRef } from "./core";
import { ref, deref, unref, resetRefs, webHelpers, bindCallbacks, type WebHelpers } from "./js";
import {
    CallbackType_Event,
    CallbackType_WebSocketOpen,
    CallbackType_WebSocketMessage,
    CallbackType_WebSocketError,
    CallbackType_WebSocketClose,
} from "./constants";
import { flushDomCmds } from "./dom_cmd";
import { createKvHandlers } from "../runtime/kv/extern";
import type { Handlers } from "../runtime/host";
import { createBrowserKVBindings, type KVNamespace } from "../runtime/kv";
import { createFsHandlers, mountFs, type FileSystem, type Store } from "../runtime/io/fs";
import { keepAlive, ownServer } from "../keepalive";
import { createWorkerHandlers } from "../runtime/worker";

export { runWorker } from "../runtime/worker";

/**
 * Browser Ziex Bridge - extends ZxBridgeCore with DOM, WebSocket, and form-action support.
 * Import this from environments that have access to browser globals.
 * For edge runtimes, import ZxBridgeCore from ./core instead.
 */
export class ZxBridge extends ZxBridgeCore {
    #websockets: Map<bigint, WebSocket> = new Map();

    hasEventHandler(velementId: number, eventTypeId: number): boolean {
        return hasBit(eventHandlersPresent.get(velementId), eventTypeId);
    }

    registerEventHandler(velementId: number, eventTypeId: number): void {
        let present = eventHandlersPresent.get(velementId);
        if (!present) eventHandlersPresent.set(velementId, present = new Uint32Array(EVENT_WORDS));
        const bit = 1 << (eventTypeId & 31);
        if (present[eventTypeId >>> 5]! & bit) return;
        present[eventTypeId >>> 5]! |= bit;
        handlerCounts[eventTypeId]!++;
        ensureDelegatedListener(eventTypeId);
    }

    clearEventHandlers(velementId: number): void {
        const present = eventHandlersPresent.get(velementId);
        if (!present) return;
        eventHandlersPresent.delete(velementId);
        releaseHandlers(present);
    }

    /**
     * POSTs `form` to server action `actionId`, with the bound `states` as `__$states`
     * when there are any; the reply completes `fetchId` through `__zx_cb`.
     */
    submitForm(form: HTMLFormElement, actionId: string, states: string | null, fetchId: bigint): void {
        const formData = new FormData(form);
        // The id goes in the header; the server-rendered field is for native posts only.
        formData.delete('__$handler-id');
        if (states !== null) formData.append('__$states', states);
        fetch(window.location.href, {
            method: 'POST',
            headers: { 'handler-id': actionId },
            body: formData,
        })
        .then(async (response) => {
            const text = await response.text();
            this._notifyFetchComplete(fetchId, response.status, text, false);
        })
        .catch((error: unknown) => {
            const msg = error instanceof Error ? error.message : 'Fetch failed';
            this._notifyFetchComplete(fetchId, 0, msg, true);
        });
    }

    /**
     * Create and connect a WebSocket.
     * Completes via `__zx_cb(ws_open|ws_message|ws_error|ws_close, ...)`.
     */
    wsConnect(
        wsId: bigint,
        urlPtr: number,
        urlLen: number,
        protocolsPtr: number,
        protocolsLen: number,
        /** `Keepalive` in `src/runtime/wasm/browser.zig`. */
        keepalive: number
    ): void {
        const url = readString(urlPtr, urlLen);
        const protocolsStr = protocolsLen > 0 ? readString(protocolsPtr, protocolsLen) : '';
        const protocols = protocolsStr ? protocolsStr.split(',').map(p => p.trim()).filter(Boolean) : undefined;

        try {
            const ws = protocols && protocols.length > 0
                ? new WebSocket(url, protocols)
                : new WebSocket(url);

            ws.binaryType = 'arraybuffer';
            let alive: ReturnType<typeof keepAlive> | undefined;

            const closed = (code: number, reason: string, wasClean: boolean) => {
                alive?.stop();
                const [ptr, len] = this._writeStringToWasm(reason);
                const c = BigInt(len) | (BigInt(wasClean ? 1 : 0) << 32n);
                this._invoke(CallbackType_WebSocketClose, wsId, BigInt(code), BigInt(ptr), c);
                this.#websockets.delete(wsId);
            };

            ws.onopen = () => {
                const protocol = ws.protocol || '';
                const [ptr, len] = this._writeStringToWasm(protocol);
                this._invoke(CallbackType_WebSocketOpen, wsId, BigInt(ptr), BigInt(len));
                const enabled = keepalive === 2 ? ownServer(ws, protocols, globalThis.location?.host) : keepalive === 1;
                if (!enabled) return;
                alive = keepAlive(ws, () => {
                    // `onclose` would wait for a closing handshake nobody answers.
                    ws.onopen = ws.onmessage = ws.onerror = ws.onclose = null;
                    ws.close();
                    closed(1006, '', false);
                });
            };

            ws.onmessage = (event: MessageEvent) => {
                if (alive?.received(event.data)) return;
                const isBinary = event.data instanceof ArrayBuffer;
                const data: Uint8Array = isBinary
                    ? new Uint8Array(event.data as ArrayBuffer)
                    : textEncoder.encode(event.data as string);
                const [ptr, len] = this.writeBytesToWasm(data);
                this._invoke(CallbackType_WebSocketMessage, wsId, BigInt(ptr), BigInt(len), BigInt(isBinary ? 1 : 0));
            };

            ws.onerror = (_event: Event) => {
                const [ptr, len] = this._writeStringToWasm('WebSocket error');
                this._invoke(CallbackType_WebSocketError, wsId, BigInt(ptr), BigInt(len));
            };

            ws.onclose = (event: CloseEvent) => closed(event.code, event.reason || '', event.wasClean);

            this.#websockets.set(wsId, ws);
        } catch (error) {
            const msg = error instanceof Error ? error.message : 'WebSocket connection failed';
            const [ptr, len] = this._writeStringToWasm(msg);
            this._invoke(CallbackType_WebSocketError, wsId, BigInt(ptr), BigInt(len));
        }
    }

    /** Send data over WebSocket */
    wsSend(wsId: bigint, dataPtr: number, dataLen: number, isBinary: number): void {
        const ws = this.#websockets.get(wsId);
        if (!ws || ws.readyState !== WebSocket.OPEN) return;
        const memory = getMemoryView();
        const start = dataPtr >>> 0;
        const length = dataLen >>> 0;
        if (start + length > memory.byteLength) return;
        if (isBinary) {
            ws.send(memory.slice(start, start + length));
        } else {
            ws.send(textDecoder.decode(memory.subarray(start, start + length)));
        }
    }

    /** Close WebSocket connection */
    wsClose(wsId: bigint, code: number, reasonPtr: number, reasonLen: number): void {
        const ws = this.#websockets.get(wsId);
        if (!ws) return;
        const reason = reasonLen > 0 ? readString(reasonPtr, reasonLen) : undefined;
        try {
            if (reason) ws.close(code, reason);
            else ws.close(code);
        } catch {
            ws.close();
        }
    }

    override dispose(): void {
        super.dispose();
        eventHandlersPresent.clear();
        handlerCounts.fill(0);
        for (const ws of this.#websockets.values()) {
            try {
                ws.close();
            } catch {
                // Ignore shutdown races during hot-reinit.
            }
        }
        this.#websockets.clear();
    }

    /**
     * Dispatch to WASM for one vnode. Caller owns `eventRef` lifetime
     * (store once per bubble, release after sync/async work completes).
     */
    dispatchEvent(velementId: number, eventTypeId: number, eventRef: number): PromiseLike<unknown> | undefined {
        // Returned so the caller keeps `eventRef` alive until a suspended handler finishes.
        return this._invoke(CallbackType_Event, BigInt(velementId >>> 0), BigInt(eventTypeId), BigInt(eventRef));
    }

    /** Create the full browser import object for WASM instantiation (includes DOM + WebSocket). */
    static override createImportObject(bridgeRef: [ZxBridge | null], handlers: Handlers = {}) {
        const base = ZxBridgeCore.createImportObject(bridgeRef, handlers);
        return {
            ...base,
            __zx: {
                ...base.__zx,
                wsConnect: (
                    wsId: bigint,
                    urlPtr: number,
                    urlLen: number,
                    protocolsPtr: number,
                    protocolsLen: number,
                    keepalive: number
                ) => {
                    bridgeRef[0]?.wsConnect(wsId, urlPtr, urlLen, protocolsPtr, protocolsLen, keepalive);
                },
                wsSend: (wsId: bigint, dataPtr: number, dataLen: number, isBinary: number) => {
                    bridgeRef[0]?.wsSend(wsId, dataPtr, dataLen, isBinary);
                },
                wsClose: (wsId: bigint, code: number, reasonPtr: number, reasonLen: number) => {
                    bridgeRef[0]?.wsClose(wsId, code, reasonPtr, reasonLen);
                },
                flushDom: (ptr: number, len: number): void => {
                    flushDomCmds(ptr, len, {
                        domNodes,
                        cleanupDomNodes,
                        listen: (id, eventTypeId, namePtr, nameLen, flags) => {
                            if (eventNames[eventTypeId] === undefined) defineEvent(eventTypeId, readString(namePtr, nameLen), flags);
                            bridgeRef[0]?.registerEventHandler(id, eventTypeId);
                        },
                        unlisten: (id) => bridgeRef[0]?.clearEventHandlers(id),
                    });
                },
                formData: (eventRef: number, outPtrAddr: number): number => {
                    const event = deref(eventRef) as Event | undefined;
                    const el = event?.target as Element | null | undefined;
                    const form = el instanceof HTMLFormElement
                        ? el
                        : el?.closest?.('form') ?? null;
                    if (!form) return 0;

                    // Flat ZXON/JSON array: [k1, v1, k2, v2, ...]
                    const entries: string[] = [];
                    for (const [k, v] of new FormData(form).entries()) {
                        entries.push(k, String(v));
                    }
                    const bytes = textEncoder.encode(JSON.stringify(entries));
                    const [ptr, len] = bridgeRef[0]!.writeBytesToWasm(bytes);
                    mem.data().setUint32(outPtrAddr >>> 0, ptr, true);
                    return len;
                },
                submitForm: (vnodeId: bigint, idPtr: number, idLen: number, statesPtr: number, statesLen: number, fetchId: bigint): void => {
                    const form = domNodes.get(Number(vnodeId));
                    if (!(form instanceof HTMLFormElement)) return;
                    const states = statesLen > 0 ? readString(statesPtr, statesLen) : null;
                    bridgeRef[0]?.submitForm(form, readString(idPtr, idLen), states, fetchId);
                },
                resetForm: (vnodeId: bigint): void => {
                    const form = domNodes.get(Number(vnodeId));
                    if (form instanceof HTMLFormElement) form.reset();
                },
            },
        };
    }
}

/** JS-side DOM node registry: vnode_id → Node. Number keys avoid BigInt allocs. */
const domNodes = new Map<number, Node>();

// Delegated events, by `u8` id: wasm sends each one's DOM name and flags (`delegation.zig`) with its listens.
const F_HIGH_FREQ = 1, F_CAPTURE = 2, F_PASSIVE = 4;
const EVENT_WORDS = 256 / 32;
const eventNames: string[] = [];
const eventFlags = new Uint8Array(256);
const HIGH_FREQ_WORDS = new Uint32Array(EVENT_WORDS);

function defineEvent(id: number, name: string, flags: number): void {
    eventNames[id] = name;
    eventFlags[id] = flags;
    if (flags & F_HIGH_FREQ) HIGH_FREQ_WORDS[id >>> 5]! |= 1 << (id & 31);
}

function hasBit(set: Uint32Array | undefined, id: number): boolean {
    return set !== undefined && (set[id >>> 5]! & (1 << (id & 31))) !== 0;
}

/** Bitset per vnode: which event types have a handler. */
const eventHandlersPresent = new Map<number, Uint32Array>();
/** Vnodes with a handler, per event type. */
const handlerCounts = new Uint32Array(256);

/** Uncount the handlers in `set`; detach high-freq listeners no vnode needs any more. */
function releaseHandlers(set: Uint32Array): void {
    for (let w = 0; w < EVENT_WORDS; w++) {
        for (let bits = set[w]!; bits !== 0; bits &= bits - 1) {
            const id = w * 32 + 31 - Math.clz32(bits & -bits);
            if (--handlerCounts[id]! === 0 && (HIGH_FREQ_WORDS[w]! & (1 << (id & 31)))) detachListener(id);
        }
    }
}

/** Remove a detached DOM subtree from domNodes + handler bitsets */
function cleanupDomNodes(node: Node): void {
    // Pre-order walk via sibling links: no stack array or NodeList access.
    let n: Node | null = node;
    while (n !== null) {
        const ref = (n as any).__zx$ref;
        if (typeof ref === "number") {
            const present = eventHandlersPresent.get(ref);
            if (present !== undefined) {
                eventHandlersPresent.delete(ref);
                releaseHandlers(present);
            }
            domNodes.delete(ref);
        }
        if (n.firstChild !== null) {
            n = n.firstChild;
            continue;
        }
        while (n !== node && n!.nextSibling === null) n = n!.parentNode;
        n = n === node ? null : n!.nextSibling;
    }
}

type DelegatedListenerState = {
    root: Element;
    bridge: ZxBridge;
    attached: Map<number, { listener: EventListener; options: AddEventListenerOptions }>;
};

let delegationState: DelegatedListenerState | null = null;

function makeDelegatedListener(bridge: ZxBridge, eventTypeId: number, targetOnly: boolean): EventListener {
    return (event: Event) => {
        let eventRef: number | undefined;
        const pending: Promise<unknown>[] = [];
        let target = event.target as HTMLElement | null;
        while (target && target !== document.body) {
            const zxRef = (target as any).__zx$ref;
            if (typeof zxRef === "number" && bridge.hasEventHandler(zxRef, eventTypeId)) {
                if (eventRef === undefined) eventRef = ref(event);
                // `currentTarget` is the delegation root; handlers mean the element they're on.
                (event as { __zx_currentTarget?: Element }).__zx_currentTarget = target;
                const result = bridge.dispatchEvent(zxRef, eventTypeId, eventRef);
                if (result && typeof (result as Promise<unknown>).then === "function") {
                    pending.push(result as Promise<unknown>);
                }
                if (event.cancelBubble) break;
            }
            // Non-bubbling events fire separately on each element that wants them.
            if (targetOnly) break;
            target = target.parentElement;
        }
        if (eventRef !== undefined) {
            const handle = eventRef;
            if (pending.length > 0) {
                Promise.all(pending).finally(() => unref(handle));
            } else {
                unref(handle);
            }
        }
    };
}

function ensureDelegatedListener(eventTypeId: number): void {
    const state = delegationState;
    if (!state || state.attached.has(eventTypeId)) return;
    const domType = eventNames[eventTypeId];
    if (!domType) return;
    const flags = eventFlags[eventTypeId]!;
    const capture = (flags & F_CAPTURE) !== 0;
    const options: AddEventListenerOptions = { passive: (flags & F_PASSIVE) !== 0, capture };
    const listener = makeDelegatedListener(state.bridge, eventTypeId, capture);
    state.root.addEventListener(domType, listener, options);
    state.attached.set(eventTypeId, { listener, options });
}

function detachListener(eventTypeId: number): void {
    const entry = delegationState?.attached.get(eventTypeId);
    if (!entry) return;
    delegationState!.root.removeEventListener(eventNames[eventTypeId]!, entry.listener, entry.options);
    delegationState!.attached.delete(eventTypeId);
}

/** Initialize event delegation */
export function initEventDelegation(bridge: ZxBridge, rootSelector: string = 'body'): () => void {
    const root = document.querySelector(rootSelector);
    if (!root) return () => {};

    // Listeners attach on the first handler of each type (`registerEventHandler`).
    delegationState = { root, bridge, attached: new Map() };

    return () => {
        if (!delegationState) return;
        for (const [eventTypeId, entry] of delegationState.attached) {
            const domType = eventNames[eventTypeId]!;
            delegationState.root.removeEventListener(domType, entry.listener, entry.options);
        }
        delegationState.attached.clear();
        delegationState = null;
    };
}

export type InitOptions = {
    url?: string;
    eventDelegationRoot?: string;
    importObject?: WebAssembly.Imports;
    kv?: Record<string, KVNamespace>;
    /** Store behind the client's `std.Io.Dir.cwd()` (OPFS by default); `false` disables files. */
    /** Classic script that runs `zx.worker` Workers: these bindings' URL (set by `init.js`). */
    workerScript?: string;
    fs?: Store | false;
};

// Mounted once per page, so a dev reinit keeps unflushed writes.
let browserFs: Promise<FileSystem> | null = null;

type ActiveRuntime = {
    dispose: () => void;
    options: InitOptions;
};

type ZiexDev = {
    location: {
        href: string;
        origin: string;
        host: string;
        pathname: string;
    };
    reinit: () => Promise<{ source: WebAssembly.WebAssemblyInstantiatedSource; bridge: ZxBridge }>;
    leaks?: () => number;
};

let activeRuntime: ActiveRuntime | null = null;

function buildDevtoolsLocation(): ZiexDev["location"] {
    return {
        href: window.location.href,
        origin: window.location.origin,
        host: window.location.host,
        pathname: window.location.pathname,
    };
}

function normalizeOptions(options: InitOptions = {}): InitOptions {
    return {
        url: options.url,
        eventDelegationRoot: options.eventDelegationRoot,
        importObject: options.importObject,
        kv: options.kv,
        fs: options.fs,
        workerScript: options.workerScript,
    };
}

/** Dev-only `window.__zx$dev`: dev server reinit, the devtools, leak checks. */
function registerDev(options: InitOptions, exports: WebAssembly.Exports): void {
    if (typeof window === 'undefined') return;
    window.__zx$dev = {
        location: buildDevtoolsLocation(),
        reinit: () => init(options),
        // Logs the client's live allocations (Debug wasm builds export it).
        leaks: exports.__zx_detect_leaks as (() => number) | undefined,
    };
}

type WebShims = (helpers: WebHelpers) => Record<string, Function>;
type WebGlobal = { __zx_web?: WebShims | false };

/**
 * Loads `<wasm>.web.js` (written beside the wasm) unless the build prepended
 * the glue to this script, which always defines `globalThis.__zx_web`.
 * Started before the wasm fetch so both download in parallel.
 */
function loadWebGlue(wasmUrl: string): Promise<void> {
    if ((globalThis as WebGlobal).__zx_web !== undefined) return Promise.resolve();
    const glue = new URL(wasmUrl, location.href);
    if (!glue.pathname.endsWith(".wasm")) return Promise.resolve();
    glue.pathname = glue.pathname.replace(/\.wasm$/, ".web.js");
    return import(/* @vite-ignore */ glue.href).then(
        () => {},
        (error) => console.error(`ziex: failed to load browser bindings from ${glue.href}`, error),
    );
}

/** `__zx_web` imports from the loaded glue; missing ones throw a descriptive error when called. */
function createWebImports(module: WebAssembly.Module): Record<string, Function> {
    const imports = WebAssembly.Module.imports(module).filter((imp) => imp.module === "__zx_web");
    const factory = (globalThis as WebGlobal).__zx_web;
    const shims = factory ? factory(webHelpers(mem, () => wasm.alloc)) : {};
    for (const imp of imports) {
        if (imp.name in shims) continue;
        console.warn(`ziex: no JS glue for browser binding "${imp.name}"; rebuild the client assets`);
        shims[imp.name] = () => {
            throw new Error(`ziex: browser binding "${imp.name}" is missing from the JS glue`);
        };
    }
    return shims;
}

/** Initialize WASM with the Ziex Bridge */
export async function init(options: InitOptions = {}): Promise<{ source: WebAssembly.WebAssemblyInstantiatedSource; bridge: ZxBridge }> {
    const normalizedOptions = normalizeOptions(options);
    if (activeRuntime) {
        activeRuntime.dispose();
        activeRuntime = null;
    }

    const url = options.url ?? (document.getElementById("__$app-wasm") as HTMLLinkElement | null)?.href;
    if (!url) throw new Error("WASM URL is not set");
    const bridgeRef: [ZxBridge | null] = [null];
    let wasmMemory: WebAssembly.Memory | null = null;

    const allocRef: WasmAllocRef = [null];
    const getMemory = () => {
        if (wasmMemory) return wasmMemory;
        if (wasm.memory) return wasm.memory;
        throw new Error("WASM memory is not ready");
    };

    const handlers: Handlers = typeof __FEAT_KV__ === "undefined" || __FEAT_KV__
        ? createKvHandlers(options.kv ?? createBrowserKVBindings(), getMemory, allocRef, { writes: "background" })
        : {};
    const glueLoaded = loadWebGlue(url);
    // Streaming requires `application/wasm`, which some hosts (e.g. Safari extension pages) don't send
    const response = await fetch(url);
    const module = response.headers.get("content-type")?.startsWith("application/wasm")
        ? await WebAssembly.compileStreaming(response)
        : await WebAssembly.compile(await response.arrayBuffer());

    const workers = createWorkerHandlers(getMemory, allocRef, options.workerScript);
    Object.assign(handlers, workers.handlers);

    // Only for wasm built with the `fs` feature (it exports `__zx_fs`).
    const fsEnabled = (typeof __FEAT_FS__ === "undefined" || __FEAT_FS__) && options.fs !== false
        && WebAssembly.Module.exports(module).some((e) => e.name === "__zx_fs");
    if (fsEnabled) {
        browserFs ??= mountFs(options.fs || undefined);
        Object.assign(handlers, createFsHandlers(await browserFs, getMemory));
    }

    const importObject: WebAssembly.Imports = {
        ...ZxBridge.createImportObject(bridgeRef, handlers),
        __zx_web: (await glueLoaded, createWebImports(module)),
        ...options.importObject,
    };
    const instance = await WebAssembly.instantiate(module, importObject);
    const source: WebAssembly.WebAssemblyInstantiatedSource = { module, instance };

    wasmMemory = instance.exports.memory as WebAssembly.Memory;
    wasm.memory = wasmMemory;
    bindWasmAlloc(allocRef, instance.exports);
    resetRefs();

    const bridge = new ZxBridge(instance.exports);
    bridgeRef[0] = bridge;
    bindCallbacks(wrapPromisingExport(instance.exports.__zx_js_cb as Parameters<typeof bindCallbacks>[0]));

    domNodes.clear();

    const disposeDelegation = initEventDelegation(bridge, options.eventDelegationRoot ?? 'body');

    const main = wrapPromisingExport(instance.exports.__zx_main as (() => void) | undefined);
    invokeWasmExport(main);

    // Called by the router whenever it swapped content: unmounts islands that left,
    // mounts the ones that arrived.
    const sync = wrapPromisingExport(instance.exports.__zx_sync as (() => void) | undefined);
    if (sync) window.__zx_sync = () => invokeWasmExport(sync);

    activeRuntime = {
        options: normalizedOptions,
        dispose: () => {
            delete window.__zx_sync;
            disposeDelegation();
            bridge.dispose();
            workers.dispose();
            domNodes.clear();
        },
    };

    if (typeof __DEV__ !== "undefined" && __DEV__) registerDev(normalizedOptions, instance.exports);

    return { source, bridge };
}

// Global type declarations
declare global {
    interface HTMLElement {
        __zx$ref?: number;
    }

    interface Window {
        __zx$dev?: ZiexDev;
        __zx_sync?: () => void;
    }
}
