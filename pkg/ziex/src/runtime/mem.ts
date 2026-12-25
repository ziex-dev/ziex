/** Shared encoder/decoder - avoids allocating new instances on every call. */
export const textDecoder = new TextDecoder();
export const textEncoder = new TextEncoder();

const SHORT_STRING = 64;

export type MemoryIO = {
    view(): Uint8Array;
    data(): DataView;
    readString(ptr: number, len: number): string;
    /** A live view: take it after any await, since the memory may have grown. */
    bytes(ptr: number, len: number): Uint8Array<ArrayBuffer>;
    /** A copy, for bytes used after the guest resumes. */
    copy(ptr: number, len: number): Uint8Array<ArrayBuffer>;
    writeBytes(ptr: number, data: Uint8Array): void;
    setU32(ptr: number, value: number): void;
};

/** Cached views over a wasm memory; refreshed when the buffer grows. */
export function memoryIO(getMemory: () => WebAssembly.Memory | null | undefined): MemoryIO {
    let buffer: ArrayBufferLike | null = null;
    let u8: Uint8Array = new Uint8Array(0);
    let dv: DataView = new DataView(new ArrayBuffer(0));

    const refresh = () => {
        const buf = getMemory()?.buffer;
        if (!buf) throw new Error("WASM memory is not ready");
        if (buf !== buffer) {
            buffer = buf;
            u8 = new Uint8Array(buf);
            dv = new DataView(buf);
        }
    };

    const bytes = (ptr: number, len: number): Uint8Array<ArrayBuffer> => {
        refresh();
        return u8.subarray(ptr >>> 0, (ptr >>> 0) + (len >>> 0)) as Uint8Array<ArrayBuffer>;
    };

    return {
        bytes,
        copy: (ptr, len) => bytes(ptr, len).slice(),
        setU32(ptr, value) {
            refresh();
            dv.setUint32(ptr >>> 0, value, true);
        },
        view() {
            refresh();
            return u8;
        },
        data() {
            refresh();
            return dv;
        },
        // ptr/len are u32; wasm i32 arrives signed.
        readString(ptr, len) {
            const start = ptr >>> 0;
            const length = len >>> 0;
            if (length === 0) return "";
            refresh();
            const end = start + length;
            if (end > u8.byteLength) return "";
            // TextDecoder has a high fixed cost; short ASCII (most DOM/canvas
            // strings) is faster to build directly.
            if (length <= SHORT_STRING) {
                let out = "";
                for (let i = start; i < end; i++) {
                    const c = u8[i]!;
                    if (c >= 0x80) return textDecoder.decode(u8.subarray(start, end));
                    out += String.fromCharCode(c);
                }
                return out;
            }
            return textDecoder.decode(u8.subarray(start, end));
        },
        writeBytes(ptr, data) {
            const start = ptr >>> 0;
            refresh();
            if (start + data.length > u8.byteLength) return;
            u8.set(data, start);
        },
    };
}

export function logMessage(level: number, msg: string): void {
    switch (level) {
        case 0: console.error(msg); break;
        case 1: console.warn(msg); break;
        case 3: console.debug(msg); break;
        default: console.log(msg); break;
    }
}

/** Mutable slot for `__zx_alloc` - array so the slot name itself can minify. */
export type WasmAllocRef = [((size: number) => number) | null];

export function writeBytesOut(
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
    outPtrAddr: number,
    data: Uint8Array,
): number {
    if (data.length === 0) {
        new DataView(getMemory().buffer).setUint32(outPtrAddr >>> 0, 0, true);
        return 0;
    }
    const alloc = allocRef[0];
    if (!alloc) return -1;
    const ptr = alloc(data.length) >>> 0;
    if (!ptr) return -1;
    const buffer = getMemory().buffer;
    if (ptr + data.length > buffer.byteLength) return -1;
    new Uint8Array(buffer, ptr, data.length).set(data);
    new DataView(buffer).setUint32(outPtrAddr >>> 0, ptr, true);
    return data.length;
}

export function writeJsonOut(
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
    outPtrAddr: number,
    value: unknown,
): number {
    return writeBytesOut(getMemory, allocRef, outPtrAddr, textEncoder.encode(JSON.stringify(value)));
}

export function bindWasmAlloc(allocRef: WasmAllocRef, exports: WebAssembly.Exports): void {
    allocRef[0] = exports.__zx_alloc as (size: number) => number;
}

export type GuestIO = MemoryIO & {
    /** Hands `data` to the guest: its pointer goes to `out`, its length is returned (-1 when out of memory). */
    writeOut(out: number, data: Uint8Array): number;
};

/** What a binding's host ops need: the guest's memory and its allocator. */
export function guestIO(getMemory: () => WebAssembly.Memory, allocRef: WasmAllocRef): GuestIO {
    return {
        ...memoryIO(getMemory),
        writeOut: (out, data) => writeBytesOut(getMemory, allocRef, out, data),
    };
}

export function concatBytes(chunks: Uint8Array[]): Uint8Array {
    const out = new Uint8Array(chunks.reduce((n, c) => n + c.length, 0));
    let offset = 0;
    for (const c of chunks) {
        out.set(c, offset);
        offset += c.length;
    }
    return out;
}
