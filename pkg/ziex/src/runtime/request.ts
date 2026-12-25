import { type WasmAllocRef, guestIO, textEncoder } from "./mem";
import type { Handlers } from "./host";

export type CurrentRequest = { request: Request; body?: Uint8Array };

/** Host ops `req_head` and `req_body`: the request the instance is serving. */
export function createRequestHandlers(
    getCurrent: () => CurrentRequest,
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
): Handlers {
    const { writeOut } = guestIO(getMemory, allocRef);
    return {
        req_head: (out) => writeOut(out, encodeHead(getCurrent().request)),
        req_body: (out) => writeOut(out, getCurrent().body ?? new Uint8Array(0)),
    };
}

/** NUL-terminated method, pathname, search and url, then a name and a value per header. */
export function encodeHead(request: Request): Uint8Array {
    const url = new URL(request.url);
    const parts = [request.method, url.pathname, url.search, url.href];
    request.headers.forEach((value, name) => {
        if (value) parts.push(name, value);
    });
    return textEncoder.encode(parts.join("\0") + "\0");
}
