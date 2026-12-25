import type { MemoryIO } from "./mem";

type Open = { reader: ReadableStreamDefaultReader<Uint8Array>; pending: Uint8Array };

/** Bodies the guest reads chunk by chunk, by handle. */
export function createStreams(mem: MemoryIO) {
    const streams = new Map<number, Open>();
    let nextHandle = 1;

    async function pull(s: Open, ptr: number, len: number): Promise<number> {
        while (s.pending.length === 0) {
            const { done, value } = await s.reader.read();
            if (done) return 0;
            s.pending = value;
        }
        const n = Math.min(len >>> 0, s.pending.length);
        mem.bytes(ptr, n).set(s.pending.subarray(0, n));
        s.pending = s.pending.subarray(n);
        return n;
    }

    return {
        open(body: ReadableStream<Uint8Array>): number {
            const handle = nextHandle++;
            streams.set(handle, { reader: body.getReader(), pending: new Uint8Array(0) });
            return handle;
        },
        /** Copies up to `len` bytes; 0 at the end. Undefined for an unknown handle. */
        read(handle: number, ptr: number, len: number): Promise<number> | undefined {
            const s = streams.get(handle);
            return s && pull(s, ptr, len);
        },
        close(handle: number): void {
            const s = streams.get(handle);
            if (!s) return;
            streams.delete(handle);
            s.reader.cancel().catch(() => {});
        },
    };
}
