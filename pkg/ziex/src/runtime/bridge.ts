// Callback fetch and logging shared by the browser and server bridges.
import { CallbackType_FetchSuccess, CallbackType_FetchError } from "./constants";
import { fetchMeta, performFetch } from "./fetch";
import { logMessage, memoryIO, textEncoder, type MemoryIO } from "./mem";

/** Unified host→guest callback: (type, id, a, b, c). Extra args are msg-specific. */
export type CallbackHandler = (callbackType: number, id: bigint, a: bigint, b: bigint, c: bigint) => unknown;

export class BaseBridge {
    readonly #cb: CallbackHandler | undefined;
    protected readonly mem: MemoryIO;
    protected readonly _alloc: (size: number) => number;

    constructor(mem: MemoryIO, alloc: (size: number) => number, cb: CallbackHandler | undefined) {
        this.mem = mem;
        this._alloc = alloc;
        this.#cb = cb;
        if (!cb) console.warn("__zx_cb not exported from WASM");
    }

    /** Returns the pending promise when the callback suspended (JSPI). */
    protected _invoke(type: number, id: bigint, a: bigint = 0n, b: bigint = 0n, c: bigint = 0n): PromiseLike<unknown> | undefined {
        const result = this.#cb?.(type, id, a, b, c);
        if (result && typeof (result as PromiseLike<unknown>).then === "function") {
            return (result as PromiseLike<unknown>).then(undefined, (error) => console.error(error));
        }
    }

    log(level: number, ptr: number, len: number): void {
        logMessage(level, this.mem.readString(ptr, len));
    }

    /** Completes via `__zx_cb(fetch_success|fetch_error, ...)`. */
    fetchAsync(
        urlPtr: number, urlLen: number,
        methodPtr: number, methodLen: number,
        headersPtr: number, headersLen: number,
        bodyPtr: number, bodyLen: number,
        timeoutMs: number,
        redirect: number,
        fetchId: bigint,
    ): void {
        const { readString } = this.mem;
        performFetch({
            url: readString(urlPtr, urlLen),
            method: methodLen > 0 ? readString(methodPtr, methodLen) : "GET",
            headersJson: readString(headersPtr, headersLen),
            body: bodyLen > 0 ? this.mem.copy(bodyPtr, bodyLen) : undefined,
            timeoutMs,
            redirect,
        })
            .then((res) => this._notifyFetchComplete(fetchId, res.status, res.bytes, false, res.headLen))
            .catch((error) => {
                const msg = error === "timeout" ? "Request timeout" : (error?.message ?? "Fetch failed");
                this._notifyFetchComplete(fetchId, 0, msg, true);
            });
    }

    /** `body` is raw bytes on success, text on error. */
    protected _notifyFetchComplete(
        fetchId: bigint,
        statusCode: number,
        body: string | Uint8Array,
        isError: boolean,
        headLen = 0,
    ): void {
        const encoded = typeof body === "string" ? textEncoder.encode(body) : body;
        const ptr = this._alloc(encoded.length) >>> 0;
        if (!ptr && encoded.length > 0) return;
        this.mem.writeBytes(ptr, encoded);
        const type = isError ? CallbackType_FetchError : CallbackType_FetchSuccess;
        this._invoke(type, fetchId, fetchMeta(statusCode, headLen), BigInt(ptr), BigInt(encoded.length));
    }

    dispose(): void {}

    /** Copies `data` into a fresh `__zx_alloc` buffer, returning `[ptr, len]`. */
    writeBytesToWasm(data: Uint8Array): [number, number] {
        if (data.length === 0) return [0, 0];
        const ptr = this._alloc(data.length) >>> 0;
        if (!ptr) return [0, 0];
        this.mem.writeBytes(ptr, data);
        return [ptr, data.length];
    }

    protected _writeStringToWasm(str: string): [number, number] {
        return this.writeBytesToWasm(textEncoder.encode(str));
    }
}

/** The `__zx` imports every bridge provides. */
export function baseImports(bridgeRef: [BaseBridge | null]) {
    return {
        log: (level: number, ptr: number, len: number) => bridgeRef[0]?.log(level, ptr, len),
        fetch: (...args: Parameters<BaseBridge["fetchAsync"]>) => bridgeRef[0]?.fetchAsync(...args),
    };
}

/**
 * Server bridge: no browser globals and no `__zx_js` interop.
 * Each instance owns its memory, so several can run side by side.
 */
export class ServerBridge extends BaseBridge {
    constructor(exports: WebAssembly.Exports) {
        const memory = exports.memory as WebAssembly.Memory;
        super(
            memoryIO(() => memory),
            exports.__zx_alloc as (size: number) => number,
            exports.__zx_cb as CallbackHandler | undefined,
        );
    }
}
