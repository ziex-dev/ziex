import { Suspending } from "./jspi";
import type { Handlers } from "./host";
import { type WasmAllocRef, concatBytes, guestIO, textEncoder } from "./mem";
import { createStreams } from "./streams";

/** Request headers arrive as JSON `[[name, value], ...]` (older builds sent an object). */
export function parseRequestHeaders(json: string): [string, string][] {
    if (!json) return [];
    try {
        const parsed = JSON.parse(json);
        return Array.isArray(parsed) ? parsed : Object.entries(parsed);
    } catch {
        return [];
    }
}

/** Resolves `""` to the current page, as `fetch("")` would in a document. */
export function resolveFetchUrl(url: string): string {
    return url === "" && typeof location !== "undefined" ? location.href : url;
}

/** A host binding that serves the app's own static files (Cloudflare's `ASSETS`). */
export type AssetsFetcher = { fetch(request: Request): Promise<Response> };

/** The app's own origin and its static files, for fetches the app makes to itself. */
export type LocalAssets = { origin: string; assets: AssetsFetcher };

/**
 * `fetch`, except that a GET to the app's own origin is answered by its assets
 * binding when that has the file. A Worker can't reach its own Custom Domain
 * like another site, and this way it isn't a subrequest at all. Anything the
 * binding doesn't have (404) goes out to the network as before.
 */
async function fetchVia(url: string, init: RequestInit, local?: LocalAssets): Promise<Response> {
    if (local && (init.method ?? "GET") === "GET") {
        let own = false;
        try {
            own = new URL(url).origin === local.origin;
        } catch {}
        if (own) {
            const res = await local.assets.fetch(new Request(url, init));
            if (res.status !== 404) return res;
        }
    }
    return fetch(url, init);
}

export type FetchRequest = {
    url: string;
    method: string;
    headersJson: string;
    body: Uint8Array | undefined;
    timeoutMs: number;
    /** 0 follows redirects, 1 returns them as is. */
    redirect: number;
};

export type EncodedResponse = {
    status: number;
    /** HTTP/1.1 response head followed by the body. */
    bytes: Uint8Array;
    headLen: number;
};

function requestInit(req: FetchRequest): RequestInit {
    return {
        method: req.method,
        headers: parseRequestHeaders(req.headersJson),
        body: req.method !== "GET" && req.method !== "HEAD" ? req.body as BodyInit | undefined : undefined,
        redirect: req.redirect === 1 ? "manual" : "follow",
    };
}

/** Performs the request and encodes the response for `Client.Result.parse`. Rejects with `"timeout"` on abort. */
export async function performFetch(req: FetchRequest, local?: LocalAssets): Promise<EncodedResponse> {
    const controller = new AbortController();
    const timeout = req.timeoutMs > 0 ? setTimeout(() => controller.abort(), req.timeoutMs) : null;
    try {
        const response = await fetchVia(resolveFetchUrl(req.url), { ...requestInit(req), signal: controller.signal }, local);
        const body = new Uint8Array(await response.arrayBuffer());
        return encodeResponse(response.status, response.statusText, response.headers, body);
    } catch (err) {
        if (err instanceof Error && err.name === "AbortError") throw "timeout";
        throw err;
    } finally {
        if (timeout) clearTimeout(timeout);
    }
}

export function encodeResponse(status: number, statusText: string, headers: Headers, body: Uint8Array): EncodedResponse {
    let head = `HTTP/1.1 ${status} ${statusText}\r\n`;
    headers.forEach((value, name) => {
        head += `${name}: ${value}\r\n`;
    });
    head += "\r\n";
    const headBytes = textEncoder.encode(head);
    return { status, bytes: concatBytes([headBytes, body]), headLen: headBytes.length };
}

/** `__zx_cb` packs the status into the low 16 bits and the head length above it. */
export function fetchMeta(status: number, headLen: number): bigint {
    return BigInt(status) | (BigInt(headLen) << 16n);
}

/**
 * Host ops for blocking wasm fetch via JSPI: `net_fetch` holds the response and
 * returns its length, `net_take` copies it into wasm memory. `net_open`/`net_read`/
 * `net_close` stream a body chunk by chunk instead. Without JSPI `net_fetch` and
 * `net_open` return -1 (network error).
 */
export function createFetchHandlers(
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef = [null],
    /** Read per call: a reused instance serves a new request (and env) each time. */
    getLocal?: () => LocalAssets | undefined,
): Handlers {
    const mem = guestIO(getMemory, allocRef);
    const streams = createStreams(mem);
    const held = new Map<number, Uint8Array>();
    let nextHandle = 1;

    // Reads the guest's `Request` extern struct before suspending: the guest may
    // reuse this memory once it resumes.
    function readRequest(ptr: number): FetchRequest {
        const [urlPtr, urlLen, methodPtr, methodLen, headersPtr, headersLen, bodyPtr, bodyLen, timeoutMs, redirect] =
            new Uint32Array(getMemory().buffer, ptr >>> 0, 10);
        const method = methodLen! > 0 ? mem.readString(methodPtr!, methodLen!) : "GET";
        return {
            url: mem.readString(urlPtr!, urlLen!),
            method,
            headersJson: mem.readString(headersPtr!, headersLen!),
            body: bodyLen! > 0 ? mem.copy(bodyPtr!, bodyLen!) : undefined,
            timeoutMs: timeoutMs!,
            redirect: redirect!,
        };
    }

    function report(url: string, err: unknown): number {
        const msg = err instanceof Error ? err.message : String(err);
        console.error(`wasm fetch failed: ${url} (${msg})`);
        return -1;
    }

    async function doFetch(req: FetchRequest, statusOut: number, headLenOut: number, handleOut: number): Promise<number> {
        try {
            const res = await performFetch(req, getLocal?.());
            const handle = nextHandle++;
            held.set(handle, res.bytes);
            mem.data().setUint16(statusOut >>> 0, res.status, true);
            mem.setU32(headLenOut, res.headLen);
            mem.setU32(handleOut, handle);
            return res.bytes.length;
        } catch (err) {
            if (err === "timeout") return -3;
            return report(req.url, err);
        }
    }

    // Resolves once the head arrives; the body is then pulled with `net_read`.
    // With `headOut` set, the response head is written there and its length returned.
    async function open(req: FetchRequest, statusOut: number, handleOut: number, headOut: number): Promise<number> {
        try {
            const response = await fetchVia(resolveFetchUrl(req.url), requestInit(req), getLocal?.());
            mem.data().setUint16(statusOut >>> 0, response.status, true);
            mem.setU32(handleOut, streams.open(response.body ?? new Blob().stream()));
            if (!headOut) return 0;
            const head = encodeResponse(response.status, response.statusText, response.headers, new Uint8Array(0));
            return Math.max(0, mem.writeOut(headOut, head.bytes));
        } catch (err) {
            return report(req.url, err);
        }
    }

    return {
        net_fetch: (req, statusOut, headLenOut, handleOut) =>
            Suspending ? doFetch(readRequest(req), statusOut, headLenOut, handleOut) : -1,
        net_take: (handle, bufPtr) => {
            const bytes = held.get(handle);
            if (!bytes) return;
            held.delete(handle);
            mem.writeBytes(bufPtr, bytes);
        },
        net_open: (req, statusOut, handleOut, headOut) =>
            Suspending ? open(readRequest(req), statusOut, handleOut, headOut) : -1,
        net_read: (handle, bufPtr, bufLen) =>
            (Suspending ? streams.read(handle, bufPtr, bufLen)?.catch(() => -1) : undefined) ?? -1,
        net_close: (handle) => streams.close(handle),
    };
}
