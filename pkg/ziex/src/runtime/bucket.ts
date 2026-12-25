import { type WasmAllocRef, concatBytes, guestIO } from "./mem";
import { type Handlers, missing, settle } from "./host";
import { createStreams } from "./streams";
import { type Scalar, decodeArgs, encodeArgsList, encodeRows } from "./wire";

export type { WasmAllocRef };

export type BucketHttpMetadata = {
    contentType?: string;
    contentDisposition?: string;
    contentEncoding?: string;
    cacheControl?: string;
};

/** Object metadata, as Cloudflare R2 reports it. */
export interface BucketObject {
    key: string;
    size: number;
    etag: string;
    uploaded?: Date;
    httpMetadata?: BucketHttpMetadata | Headers;
    customMetadata?: Record<string, string>;
}

export interface BucketObjectBody extends BucketObject {
    body: ReadableStream<Uint8Array>;
    arrayBuffer(): Promise<ArrayBuffer>;
}

export type BucketPutOptions = {
    httpMetadata?: BucketHttpMetadata;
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
const httpFields = ["contentType", "contentDisposition", "contentEncoding", "cacheControl"] as const;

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
    const httpMetadata: BucketHttpMetadata = {};
    httpFields.forEach((f, i) => {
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
const failed = -3;

function httpField(m: BucketObject["httpMetadata"], name: (typeof httpFields)[number]): string | null {
    if (!m) return null;
    if (typeof (m as Headers).get === "function") {
        const header = name.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`);
        return (m as Headers).get(header);
    }
    return (m as BucketHttpMetadata)[name] ?? null;
}

export function metaValues(o: BucketObject): Scalar[] {
    const out: Scalar[] = [
        o.key,
        o.size,
        o.etag.replace(/^"|"$/g, ""),
        o.uploaded ? o.uploaded.getTime() : 0,
        ...httpFields.map((f) => httpField(o.httpMetadata, f)),
    ];
    for (const [k, v] of Object.entries(o.customMetadata ?? {})) out.push(k, v);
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

/** Host ops for bucket bindings (`bucket_*`). */
export function createBucketHandlers(
    bindings: Record<string, BucketBinding> | undefined,
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
): Handlers {
    const mem = guestIO(getMemory, allocRef);
    const streams = createStreams(mem);
    const uploads = new Map<number, Upload>();
    let nextUpload = 1;

    const writeMeta = (out: number, o: BucketObject) => mem.writeOut(out, encodeArgsList(metaValues(o)));

    const resolve = (ptr: number, len: number): BucketBinding | undefined => {
        const name = mem.readString(ptr, len);
        const b = bindings?.[name] ?? bindings?.["default"];
        return typeof b?.head === "function" ? b : undefined;
    };

    // Runs `f` against the binding; failures are logged and reported as `failed`.
    const run = (namePtr: number, nameLen: number, op: string, f: (b: BucketBinding) => Promise<number>): number | Promise<number> => {
        const b = resolve(namePtr, nameLen);
        if (!b) return missing;
        return settle(() => f(b), (n) => n, (err) => report(op, err));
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
                const o = await b.head(mem.readString(kp, kl));
                return o ? writeMeta(out, o) : notFound;
            }),

        bucket_get: (np, nl, rp, rl, out) => {
            const req = decodeGet(mem.bytes(rp, rl));
            return run(np, nl, "get", async (b) => {
                const o = await b.get(req.key, req.range ? { range: req.range } : undefined);
                if (!o) return notFound;
                const meta = encodeArgsList(metaValues(o));
                const body = new Uint8Array(await o.arrayBuffer());
                const metaLen = new Uint8Array(4);
                new DataView(metaLen.buffer).setUint32(0, meta.length, true);
                return mem.writeOut(out, concatBytes([metaLen, meta, body]));
            });
        },

        bucket_put: (np, nl, rp, rl, bp, bl) => {
            const req = decodePut(mem.bytes(rp, rl));
            const body = mem.copy(bp, bl);
            return run(np, nl, "put", async (b) => {
                await b.put(req.key, body, req.options);
                return 0;
            });
        },

        bucket_delete: (np, nl, kp, kl) => {
            const key = mem.readString(kp, kl);
            return run(np, nl, "delete", async (b) => {
                await b.delete(key);
                return 0;
            });
        },

        bucket_list: (np, nl, rp, rl, out) => {
            const [prefix, delimiter, cursor, limit] = decodeArgs(mem.bytes(rp, rl));
            return run(np, nl, "list", async (b) => {
                const res = await b.list({
                    prefix: str(prefix) || undefined,
                    delimiter: str(delimiter),
                    cursor: str(cursor),
                    limit: num(limit),
                    include: ["httpMetadata", "customMetadata"],
                });
                const head: Scalar[] = [res.truncated ? res.cursor ?? null : null, ...(res.delimitedPrefixes ?? [])];
                return mem.writeOut(out, encodeRows([head, ...res.objects.map(metaValues)]));
            });
        },

        bucket_open: (np, nl, rp, rl, out, handleOut) => {
            const req = decodeGet(mem.bytes(rp, rl));
            return run(np, nl, "open", async (b) => {
                const o = await b.get(req.key, req.range ? { range: req.range } : undefined);
                if (!o) return notFound;
                mem.setU32(handleOut, streams.open(o.body));
                return writeMeta(out, o);
            });
        },

        bucket_read: (handle, ptr, len) =>
            streams.read(handle, ptr, len)?.catch((err) => report("read", err)) ?? failed,

        bucket_close: (handle) => streams.close(handle),

        bucket_upload: (np, nl, rp, rl, handleOut) => {
            const b = resolve(np, nl);
            if (!b) return missing;
            const handle = nextUpload++;
            uploads.set(handle, { binding: b, req: decodePut(mem.bytes(rp, rl)), parts: [], buffered: [] });
            mem.setU32(handleOut, handle);
            return 0;
        },

        bucket_upload_part: (handle, bp, bl) => {
            const u = uploads.get(handle);
            if (!u) return failed;
            const bytes = mem.copy(bp, bl);
            return sendPart(u, bytes).then(() => 0, (err) => report("upload part", err));
        },

        bucket_upload_finish: (handle, bp, bl) => {
            const u = uploads.get(handle);
            if (!u) return failed;
            uploads.delete(handle);
            const rest = mem.copy(bp, bl);
            return (async () => {
                if (!u.multipart) {
                    await u.binding.put(u.req.key, concatBytes([...u.buffered, rest]), u.req.options);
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
                    return store(key, concatBytes(uploaded.map((p) => parts.get(p.partNumber)!)), options);
                },
                async abort() {
                    parts.clear();
                },
            };
        },
    };
}
