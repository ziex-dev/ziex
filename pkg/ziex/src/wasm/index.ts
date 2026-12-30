import { ZxBridgeCore, wasm, mem, wrapPromisingExport, invokeWasmExport, readString } from "./core";
import { bindWasmAlloc, textEncoder, type WasmAllocRef } from "../runtime/mem";
import { deref, resetRefs, webHelpers, bindCallbacks } from "./js";
import {
    CallbackType_Event,
    CallbackType_WebSocketOpen,
    CallbackType_WebSocketMessage,
    CallbackType_WebSocketError,
    CallbackType_WebSocketClose,
} from "../runtime/constants";
import { addHandler, cleanupDomNodes, defineEvent, domNodes, initEventDelegation, removeHandlers, resetHandlers } from "./delegation";
import { flushDomCmds } from "./dom_cmd";
import { compileResponse, createWebImports, loadDevModule, loadedGlue, loadGlue } from "./glue";
import { createWorkerHandlers } from "./worker";
import type { Handlers } from "../runtime/host";
import { createBrowserKVBindings, createKvHandlers, type KVNamespace } from "../runtime/kv";
import { createFsHandlers, mountFs, type FileSystem, type Store } from "../runtime/io/fs";
import { keepAlive } from "../runtime/keepalive";

export {
    CallbackType_Event,
    CallbackType_FetchSuccess,
    CallbackType_FetchError,
    CallbackType_WebSocketOpen,
    CallbackType_WebSocketMessage,
    CallbackType_WebSocketError,
    CallbackType_WebSocketClose,
} from "../runtime/constants";
export { textDecoder, textEncoder, writeBytesOut, writeJsonOut, bindWasmAlloc, type WasmAllocRef } from "../runtime/mem";
export type { CallbackHandler } from "../runtime/bridge";
export { wasm, getMemoryView, readString, writeBytes, ZxBridgeCore } from "./core";
export { R, ref, deref, unref } from "./js";
export { initEventDelegation } from "./delegation";
export { runWorker } from "./worker";

/**
 * Browser Ziex Bridge - extends ZxBridgeCore with DOM, WebSocket, and form-action support.
 * Import this from environments that have access to browser globals.
 * Servers use `runtime/instance.ts`.
 */
export class ZxBridge extends ZxBridgeCore {
    #websockets: Map<bigint, WebSocket> = new Map();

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
        requestPtr: number,
        requestLen: number,
        responsePtr: number,
        responseLen: number
    ): void {
        const url = readString(urlPtr, urlLen);
        const request = requestLen > 0 ? readString(requestPtr, requestLen) : '';
        const response = responseLen > 0 ? readString(responsePtr, responseLen) : '';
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
                if (!request) return;
                alive = keepAlive(ws, request, response, () => {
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
        ws.send(isBinary ? mem.copy(dataPtr, dataLen) : readString(dataPtr, dataLen));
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
        resetHandlers();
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
                wsConnect: (...args: Parameters<ZxBridge["wsConnect"]>) => bridgeRef[0]?.wsConnect(...args),
                wsSend: (...args: Parameters<ZxBridge["wsSend"]>) => bridgeRef[0]?.wsSend(...args),
                wsClose: (...args: Parameters<ZxBridge["wsClose"]>) => bridgeRef[0]?.wsClose(...args),
                flushDom: (ptr: number, len: number): void => {
                    flushDomCmds(ptr, len, {
                        domNodes,
                        cleanupDomNodes,
                        listen: (id, eventTypeId, namePtr, nameLen, flags) => {
                            defineEvent(eventTypeId, () => readString(namePtr, nameLen), flags);
                            addHandler(id, eventTypeId);
                        },
                        unlisten: removeHandlers,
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
                    new FormData(form).forEach((v, k) => entries.push(k, String(v)));
                    const bytes = textEncoder.encode(JSON.stringify(entries));
                    const [ptr, len] = bridgeRef[0]!.writeBytesToWasm(bytes);
                    mem.setU32(outPtrAddr, ptr);
                    return len;
                },
                submitForm: (vnodeId: bigint, idPtr: number, idLen: number, statesPtr: number, statesLen: number, fetchId: bigint): void => {
                    const form = domNodes.get(Number(vnodeId));
                    if (!(form instanceof HTMLFormElement)) return;
                    const states = statesLen > 0 ? readString(statesPtr, statesLen) : null;
                    bridgeRef[0]?.submitForm(form, readString(idPtr, idLen), states, fetchId);
                },
            },
        };
    }
}

export type InitOptions = {
    url?: string;
    eventDelegationRoot?: string;
    importObject?: WebAssembly.Imports;
    kv?: Record<string, KVNamespace>;
    /** Classic script that runs `zx.client.Worker` Workers: these bindings' URL (set by `init.js`). */
    workerScript?: string;
    /** Store behind the client's `std.Io.Dir.cwd()` (OPFS by default); `false` disables files. */
    fs?: Store | false;
};

// Mounted once per page, so a dev reinit keeps unflushed writes.
let browserFs: Promise<FileSystem> | null = null;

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

let disposeActive: (() => void) | null = null;

/** Dev-only `window.__zx$dev`: dev server reinit, the devtools, leak checks. */
function registerDev(options: InitOptions, exports: WebAssembly.Exports): void {
    if (typeof window === 'undefined') return;
    window.__zx$dev = {
        location: {
            href: window.location.href,
            origin: window.location.origin,
            host: window.location.host,
            pathname: window.location.pathname,
        },
        reinit: () => init(options),
        // Logs the client's live allocations (Debug wasm builds export it).
        leaks: exports.__zx_detect_leaks as (() => number) | undefined,
    };
}

/** Initialize WASM with the Ziex Bridge */
export async function init(options: InitOptions = {}): Promise<{ source: WebAssembly.WebAssemblyInstantiatedSource; bridge: ZxBridge }> {
    disposeActive?.();
    disposeActive = null;

    const url = options.url ?? (document.getElementById("__$app-wasm") as HTMLLinkElement | null)?.href;
    if (!url) throw new Error("WASM URL is not set");
    const bridgeRef: [ZxBridge | null] = [null];
    const allocRef: WasmAllocRef = [null];
    // This instance's own: after a dev reinit, `wasm.memory` is the next one's.
    let memory: WebAssembly.Memory | null = null;
    const getMemory = () => {
        if (!memory) throw new Error("WASM memory is not ready");
        return memory;
    };

    // Before anything is awaited, so they load beside the client wasm.
    const workers = createWorkerHandlers(getMemory, allocRef, options.workerScript);
    disposeActive = workers.dispose;
    workers.startPreloaded();

    const handlers: Handlers = typeof __FEAT_KV__ === "undefined" || __FEAT_KV__
        ? createKvHandlers(options.kv ?? createBrowserKVBindings(), getMemory, allocRef, { writes: "background" })
        : {};
    // Before the wasm fetch, so both download in parallel. The build may have prepended the glue
    // to this script, which then always defines it.
    const glue = loadedGlue();
    const glueLoaded = glue === undefined ? loadGlue(url) : Promise.resolve(glue);
    const module = typeof __DEV__ !== "undefined" && __DEV__
        ? await loadDevModule(url)
        : await compileResponse(await fetch(url));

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
        __zx_web: createWebImports(module, await glueLoaded, webHelpers(mem, () => wasm.alloc), (name) => {
            console.warn(`ziex: no JS glue for browser binding "${name}"; rebuild the client assets`);
            return `ziex: browser binding "${name}" is missing from the JS glue`;
        }),
        ...options.importObject,
    };
    const instance = await WebAssembly.instantiate(module, importObject);
    const source: WebAssembly.WebAssemblyInstantiatedSource = { module, instance };

    memory = instance.exports.memory as WebAssembly.Memory;
    wasm.memory = memory;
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
    const onSwap = () => {
        workers.startPreloaded();
        invokeWasmExport(sync);
    };
    document.addEventListener("zx:swap", onSwap);

    disposeActive = () => {
        document.removeEventListener("zx:swap", onSwap);
        disposeDelegation();
        bridge.dispose();
        workers.dispose();
        domNodes.clear();
    };

    if (typeof __DEV__ !== "undefined" && __DEV__) registerDev(options, instance.exports);

    return { source, bridge };
}

// Global type declarations
declare global {
    interface HTMLElement {
        __zx$ref?: number;
    }

    interface Window {
        __zx$dev?: ZiexDev;
    }
}
