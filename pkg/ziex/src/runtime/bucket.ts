import { type WasmAllocRef, textDecoder, writeBytesOut } from "../wasm/core";
import type { Handlers } from "./host";
import { type Scalar, decodeArgs, encodeArgsList, encodeRows } from "./wire";

export type { WasmAllocRef };

/** Object metadata, as Cloudflare R2 reports it. */
export interface BucketObject {
    key: string;
    size: number;
    etag: string;
    uploaded?: Date;
    httpMetadata?: {
        contentType?: string;
        contentDisposition?: string;
        contentEncoding?: string;
        cacheControl?: string;
    } | Headers;
    customMetadata?: Record<string, string>;
}

export interface BucketObjectBody extends BucketObject {
    body: ReadableStream<Uint8Array>;
    arrayBuffer(): Promise<ArrayBuffer>;
}

export type BucketPutOptions = {
    httpMetadata?: {
        contentType?: string;
        contentDisposition?: string;
        contentEncoding?: string;
        cacheControl?: string;
    };
    customMetadata?: Record<string, string>;
};

export type BucketListOptions = {
    prefix?: string;
    delimiter?: string;
    cursor?: string;
    limit?: number;
    include?: ("httpMetadata" | "customMetadata")[];
};

export type BucketListResult = {
    objects: BucketObject[];
    delimitedPrefixes: string[];
    truncated: boolean;
    cursor?: string;
};

export interface BucketMultipartUpload {
    uploadPart(partNumber: number, value: Uint8Array): Promise<{ partNumber: number; etag: string }>;
    complete(parts: { partNumber: number; etag: string }[]): Promise<BucketObject>;
    abort(): Promise<void>;
}

/**
 * Bucket binding behind `zx.bucket` with the wasm provider. A Cloudflare R2
 * binding is one as is; on other runtimes provide an object with these methods.
 * Without `createMultipartUpload`, uploads are buffered and sent with one `put`.
 */
export interface BucketBinding {
    head(key: string): Promise<BucketObject | null>;
    get(key: string, options?: { range?: { offset: number; length?: number } }): Promise<BucketObjectBody | null>;
    put(key: string, value: Uint8Array, options?: BucketPutOptions): Promise<BucketObject | null>;
    delete(key: string): Promise<void>;
    list(options?: BucketListOptions): Promise<BucketListResult>;
    createMultipartUpload?(key: string, options?: BucketPutOptions): Promise<BucketMultipartUpload>;
}

/**
 * Flat `Wire` args, mirrored in `Bucket.Wasm`:
 * meta: [key, size, etag, lastModified, contentType, contentDisposition, contentEncoding, cacheControl, (name, value)*]
 * put:  [key, contentType, contentDisposition, contentEncoding, cacheControl, (name, value)*]
 * get:  [key, offset, length]
 * list: [prefix, delimiter, cursor, limit]; the reply is rows: [cursor, prefix*], then one meta per object.
 */
type PutRequest = { key: string; options: BucketPutOptions };

type GetRequest = { key: string; range?: { offset: number; length?: number } };

const str = (v: Scalar | undefined): string | undefined => (typeof v === "string" ? v : undefined);
const num = (v: Scalar | undefined): number | undefined => (typeof v === "number" ? v : undefined);

function pairs(values: Scalar[], from: number): Record<string, string> {
    const out: Record<string, string> = {};
    for (let i = from; i + 1 < values.length; i += 2) out[String(values[i])] = String(values[i + 1]);
    return out;
}

export function decodePut(bytes: Uint8Array): PutRequest {
    const v = decodeArgs(bytes);
    const httpMetadata: NonNullable<BucketPutOptions["httpMetadata"]> = {};
    const fields = ["contentType", "contentDisposition", "contentEncoding", "cacheControl"] as const;
    fields.forEach((f, i) => {
        const s = str(v[1 + i]);
        if (s !== undefined) httpMetadata[f] = s;
    });
    return { key: String(v[0]), options: { httpMetadata, customMetadata: pairs(v, 5) } };
}

export function decodeGet(bytes: Uint8Array): GetRequest {
    const [key, offset, length] = decodeArgs(bytes);
    const off = num(offset);
    if (off === undefined) return { key: String(key) };
    const len = num(length);
    return { key: String(key), range: len === undefined ? { offset: off } : { offset: off, length: len } };
}

const notFound = -1;
const missing = -2;
const failed = -3;

function httpField(m: BucketObject["httpMetadata"], name: "contentType" | "contentDisposition" | "contentEncoding" | "cacheControl"): string | undefined {
    if (!m) return undefined;
    if (typeof (m as Headers).get === "function") {
        const header = name.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);
        return (m as Headers).get(header) ?? undefined;
    }
    return (m as Record<string, string | undefined>)[name];
}

export function metaValues(o: BucketObject): Scalar[] {
    const out: Scalar[] = [
        o.key,
        o.size,
        o.etag.replace(/^"|"$/g, ""),
        o.uploaded ? o.uploaded.getTime() : 0,
        httpField(o.httpMetadata, "contentType") ?? null,
        httpField(o.httpMetadata, "contentDisposition") ?? null,
        httpField(o.httpMetadata, "contentEncoding") ?? null,
        httpField(o.httpMetadata, "cacheControl") ?? null,
    ];
    for (const [k, v] of Object.entries(o.customMetadata ?? {})) out.push(k, v);
    return out;
}

function concat(chunks: Uint8Array[]): Uint8Array {
    const out = new Uint8Array(chunks.reduce((n, c) => n + c.length, 0));
    let offset = 0;
    for (const c of chunks) {
        out.set(c, offset);
        offset += c.length;
    }
    return out;
}

/** An upload in progress; the multipart upload starts with the first part. */
type Upload = {
    binding: BucketBinding;
    req: PutRequest;
    multipart?: BucketMultipartUpload;
    parts: { partNumber: number; etag: string }[];
    // Parts held back when the binding can't do multipart.
    buffered: Uint8Array[];
};

type Stream = { reader: ReadableStreamDefaultReader<Uint8Array>; pending: Uint8Array };

/** Host ops for bucket bindings (`bucket_*`). */
export function createBucketHandlers(
    bindings: Record<string, BucketBinding> | undefined,
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
): Handlers {
    const streams = new Map<number, Stream>();
    const uploads = new Map<number, Upload>();
    let nextHandle = 1;

    const readStr = (ptr: number, len: number): string =>
        len === 0 ? "" : textDecoder.decode(new Uint8Array(getMemory().buffer, ptr >>> 0, len >>> 0));
    // Copied: the guest may reuse its memory once it resumes.
    const readBytes = (ptr: number, len: number): Uint8Array =>
        len === 0 ? new Uint8Array(0) : new Uint8Array(getMemory().buffer, ptr >>> 0, len >>> 0).slice();
    const setU32 = (ptr: number, value: number) => new DataView(getMemory().buffer).setUint32(ptr >>> 0, value, true);
    const writeMeta = (out: number, o: BucketObject) => writeBytesOut(getMemory, allocRef, out, encodeArgsList(metaValues(o)));

    const resolve = (ptr: number, len: number): BucketBinding | undefined => {
        const name = readStr(ptr, len);
        const b = bindings?.[name] ?? bindings?.["default"];
        return typeof b?.head === "function" ? b : undefined;
    };

    // Runs `f` against the binding; failures are logged and reported as `failed`.
    const run = (namePtr: number, nameLen: number, op: string, f: (b: BucketBinding) => Promise<number>): number | Promise<number> => {
        const b = resolve(namePtr, nameLen);
        if (!b) return missing;
        try {
            return f(b).catch((err) => report(op, err));
        } catch (err) {
            return report(op, err);
        }
    };

    function report(op: string, err: unknown): number {
        console.error(`zx.bucket ${op} failed:`, err);
        return failed;
    }

    async function sendPart(u: Upload, bytes: Uint8Array): Promise<void> {
        if (!u.binding.createMultipartUpload) {
            u.buffered.push(bytes);
            return;
        }
        u.multipart ??= await u.binding.createMultipartUpload(u.req.key, u.req.options);
        u.parts.push(await u.multipart.uploadPart(u.parts.length + 1, bytes));
    }

    return {
        bucket_head: (np, nl, kp, kl, out) =>
            run(np, nl, "head", async (b) => {
                const o = await b.head(readStr(kp, kl));
                return o ? writeMeta(out, o) : notFound;
            }),

        bucket_get: (np, nl, rp, rl, out) => {
            const req = decodeGet(readBytes(rp, rl));
            return run(np, nl, "get", async (b) => {
                const o = await b.get(req.key, req.range ? { range: req.range } : undefined);
                if (!o) return notFound;
                const meta = encodeArgsList(metaValues(o));
                const body = new Uint8Array(await o.arrayBuffer());
                const bytes = new Uint8Array(4 + meta.length + body.length);
                new DataView(bytes.buffer).setUint32(0, meta.length, true);
                bytes.set(meta, 4);
                bytes.set(body, 4 + meta.length);
                return writeBytesOut(getMemory, allocRef, out, bytes);
            });
        },

        bucket_put: (np, nl, rp, rl, bp, bl) => {
            const req = decodePut(readBytes(rp, rl));
            const body = readBytes(bp, bl);
            return run(np, nl, "put", async (b) => {
                await b.put(req.key, body, req.options);
                return 0;
            });
        },

        bucket_delete: (np, nl, kp, kl) => {
            const key = readStr(kp, kl);
            return run(np, nl, "delete", async (b) => {
                await b.delete(key);
                return 0;
            });
        },

        bucket_list: (np, nl, rp, rl, out) => {
            const [prefix, delimiter, cursor, limit] = decodeArgs(readBytes(rp, rl));
            return run(np, nl, "list", async (b) => {
                const res = await b.list({
                    prefix: str(prefix) || undefined,
                    delimiter: str(delimiter),
                    cursor: str(cursor),
                    limit: num(limit),
                    include: ["httpMetadata", "customMetadata"],
                });
                const head: Scalar[] = [res.truncated ? res.cursor ?? null : null, ...(res.delimitedPrefixes ?? [])];
                return writeBytesOut(getMemory, allocRef, out, encodeRows([head, ...res.objects.map(metaValues)]));
            });
        },

        bucket_open: (np, nl, rp, rl, out, handleOut) => {
            const req = decodeGet(readBytes(rp, rl));
            return run(np, nl, "open", async (b) => {
                const o = await b.get(req.key, req.range ? { range: req.range } : undefined);
                if (!o) return notFound;
                const handle = nextHandle++;
                streams.set(handle, { reader: o.body.getReader(), pending: new Uint8Array(0) });
                setU32(handleOut, handle);
                return writeMeta(out, o);
            });
        },

        // Copies up to `len` body bytes; 0 at the end.
        bucket_read: (handle, ptr, len) => {
            const s = streams.get(handle);
            if (!s) return failed;
            return (async () => {
                try {
                    while (s.pending.length === 0) {
                        const { done, value } = await s.reader.read();
                        if (done) return 0;
                        s.pending = value;
                    }
                } catch (err) {
                    return report("read", err);
                }
                const n = Math.min(len >>> 0, s.pending.length);
                new Uint8Array(getMemory().buffer, ptr >>> 0, n).set(s.pending.subarray(0, n));
                s.pending = s.pending.subarray(n);
                return n;
            })();
        },

        bucket_close: (handle) => {
            const s = streams.get(handle);
            if (!s) return;
            streams.delete(handle);
            s.reader.cancel().catch(() => {});
        },

        bucket_upload: (np, nl, rp, rl, handleOut) => {
            const b = resolve(np, nl);
            if (!b) return missing;
            const handle = nextHandle++;
            uploads.set(handle, { binding: b, req: decodePut(readBytes(rp, rl)), parts: [], buffered: [] });
            setU32(handleOut, handle);
            return 0;
        },

        bucket_upload_part: (handle, bp, bl) => {
            const u = uploads.get(handle);
            if (!u) return failed;
            const bytes = readBytes(bp, bl);
            return sendPart(u, bytes).then(() => 0, (err) => report("upload part", err));
        },

        bucket_upload_finish: (handle, bp, bl) => {
            const u = uploads.get(handle);
            if (!u) return failed;
            uploads.delete(handle);
            const rest = readBytes(bp, bl);
            return (async () => {
                if (!u.multipart) {
                    await u.binding.put(u.req.key, concat([...u.buffered, rest]), u.req.options);
                    return 0;
                }
                if (rest.length > 0) u.parts.push(await u.multipart.uploadPart(u.parts.length + 1, rest));
                await u.multipart.complete(u.parts);
                return 0;
            })().catch(async (err) => {
                await u.multipart?.abort().catch(() => {});
                return report("upload", err);
            });
        },

        bucket_upload_abort: (handle) => {
            const u = uploads.get(handle);
            if (!u) return 0;
            uploads.delete(handle);
            return (u.multipart?.abort() ?? Promise.resolve()).then(() => 0, () => 0);
        },
    };
}

/** An in-memory bucket with the binding's shape, for development and tests. */
export function createMemoryBucket(): BucketBinding {
    type Entry = { bytes: Uint8Array; meta: BucketObject };
    const objects = new Map<string, Entry>();

    const etagOf = (bytes: Uint8Array) => {
        let h = 2166136261;
        for (const b of bytes) h = Math.imul(h ^ b, 16777619) >>> 0;
        return h.toString(16).padStart(8, "0");
    };
    const store = (key: string, bytes: Uint8Array, options?: BucketPutOptions): BucketObject => {
        const meta: BucketObject = {
            key,
            size: bytes.length,
            etag: etagOf(bytes),
            uploaded: new Date(),
            httpMetadata: { ...options?.httpMetadata },
            customMetadata: { ...options?.customMetadata },
        };
        objects.set(key, { bytes: bytes.slice(), meta });
        return meta;
    };
    const withBody = (meta: BucketObject, bytes: Uint8Array): BucketObjectBody => ({
        ...meta,
        body: new Blob([bytes as BlobPart]).stream(),
        arrayBuffer: async () => bytes.slice().buffer,
    });

    return {
        async head(key) {
            return objects.get(key)?.meta ?? null;
        },
        async get(key, options) {
            const e = objects.get(key);
            if (!e) return null;
            const r = options?.range;
            const bytes = r ? e.bytes.subarray(r.offset, r.length === undefined ? undefined : r.offset + r.length) : e.bytes;
            return withBody(e.meta, bytes);
        },
        async put(key, value, options) {
            return store(key, value, options);
        },
        async delete(key) {
            objects.delete(key);
        },
        async list(options = {}) {
            const prefix = options.prefix ?? "";
            const limit = options.limit ?? 1000;
            const keys = [...objects.keys()].filter((k) => k.startsWith(prefix) && (!options.cursor || k > options.cursor)).sort();
            const result: BucketListResult = { objects: [], delimitedPrefixes: [], truncated: false };
            let i = 0;
            let last: string | undefined;
            while (i < keys.length) {
                if (result.objects.length + result.delimitedPrefixes.length >= limit) break;
                const key = keys[i]!;
                const at = options.delimiter ? key.indexOf(options.delimiter, prefix.length) : -1;
                if (at >= 0) {
                    const rolled = key.slice(0, at + options.delimiter!.length);
                    result.delimitedPrefixes.push(rolled);
                    while (i < keys.length && keys[i]!.startsWith(rolled)) last = keys[i++];
                    continue;
                }
                result.objects.push(objects.get(key)!.meta);
                last = key;
                i++;
            }
            if (i < keys.length) {
                result.truncated = true;
                result.cursor = last;
            }
            return result;
        },
        async createMultipartUpload(key, options) {
            const parts = new Map<number, Uint8Array>();
            return {
                async uploadPart(partNumber, value) {
                    parts.set(partNumber, value.slice());
                    return { partNumber, etag: etagOf(value) };
                },
                async complete(uploaded) {
                    return store(key, concat(uploaded.map((p) => parts.get(p.partNumber)!)), options);
                },
                async abort() {
                    parts.clear();
                },
            };
        },
    };
}
