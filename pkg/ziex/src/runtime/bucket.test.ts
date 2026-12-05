import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { type BucketBinding, createBucketHandlers, createMemoryBucket } from "./bucket";
import { type Scalar, decodeArgs, decodeRows, encodeArgsList } from "./wire";

const enc = new TextEncoder();
const dec = new TextDecoder();

type Req = { key?: string; contentType?: string; cacheControl?: string; metadata?: [string, string][]; range?: { offset: number; length?: number } };
type ListReq = { prefix: string; delimiter?: string; cursor?: string; limit: number };

// Encodes requests and decodes replies the way `Bucket.Wasm` does.
const putArgs = (r: Req) =>
    encodeArgsList([r.key!, r.contentType ?? null, null, null, r.cacheControl ?? null, ...(r.metadata ?? []).flat()]);
const getArgs = (r: Req) => encodeArgsList([r.key!, r.range?.offset ?? null, r.range?.length ?? null]);
const listArgs = (r: ListReq) => encodeArgsList([r.prefix, r.delimiter ?? null, r.cursor ?? null, r.limit]);

function meta(v: Scalar[]) {
    const metadata: [string, string][] = [];
    for (let i = 8; i < v.length; i += 2) metadata.push([v[i] as string, v[i + 1] as string]);
    return {
        key: v[0], size: v[1], etag: v[2], lastModified: v[3],
        contentType: v[4], contentDisposition: v[5], contentEncoding: v[6], cacheControl: v[7], metadata,
    } as any;
}

// Drives the `bucket_*` ops the way `Bucket.Wasm` does, against fake guest memory.
function guest(bindings: Record<string, BucketBinding> | undefined) {
    const memory = new WebAssembly.Memory({ initial: 4 });
    let top = 8;
    const alloc = (n: number) => {
        const p = top;
        top += (n + 7) & ~7;
        return p;
    };
    const h = createBucketHandlers(bindings, () => memory, [alloc]);
    const put = (s: string | Uint8Array) => {
        const b = typeof s === "string" ? enc.encode(s) : s;
        const p = alloc(Math.max(b.length, 1));
        new Uint8Array(memory.buffer, p, b.length).set(b);
        return [p, b.length] as const;
    };
    const name = put("default");
    const out = () => alloc(4);
    const take = (outPtr: number, n: number) => {
        const ptr = new DataView(memory.buffer).getUint32(outPtr, true);
        return new Uint8Array(memory.buffer, ptr, n).slice();
    };
    const u32 = (ptr: number) => new DataView(memory.buffer).getUint32(ptr, true);

    return {
        put: async (req: Req, body: string) => h.bucket_put!(...name, ...put(putArgs(req)), ...put(body), 0),
        head: async (key: string) => {
            const o = out();
            const n = (await h.bucket_head!(...name, ...put(key), o, 0, 0)) as number;
            return n < 0 ? n : meta(decodeArgs(take(o, n)));
        },
        get: async (req: Req) => {
            const o = out();
            const n = (await h.bucket_get!(...name, ...put(getArgs(req)), o, 0, 0)) as number;
            if (n < 0) return n;
            const raw = take(o, n);
            const metaLen = new DataView(raw.buffer).getUint32(0, true);
            return { meta: meta(decodeArgs(raw.subarray(4, 4 + metaLen))), body: dec.decode(raw.subarray(4 + metaLen)) };
        },
        list: async (req: ListReq) => {
            const o = out();
            const n = (await h.bucket_list!(...name, ...put(listArgs(req)), o, 0, 0)) as number;
            const [[cursor, ...prefixes], ...objects] = decodeRows(take(o, n));
            return { cursor, prefixes, objects: objects.map(meta) } as any;
        },
        del: async (key: string) => h.bucket_delete!(...name, ...put(key), 0, 0, 0),
        open: async (req: Req) => {
            const o = out();
            const handle = alloc(4);
            const n = (await h.bucket_open!(...name, ...put(getArgs(req)), o, handle, 0)) as number;
            return n < 0 ? null : { meta: meta(decodeArgs(take(o, n))), handle: u32(handle) };
        },
        read: async (handle: number) => {
            const buf = alloc(3);
            const n = (await h.bucket_read!(handle, buf, 3, 0, 0, 0, 0)) as number;
            return dec.decode(new Uint8Array(memory.buffer, buf, Math.max(n, 0)));
        },
        upload: async (req: Req, parts: string[], rest: string) => {
            const handle = alloc(4);
            assert.equal(await h.bucket_upload!(...name, ...put(putArgs(req)), handle, 0, 0), 0);
            for (const p of parts) assert.equal(await h.bucket_upload_part!(u32(handle), ...put(p), 0, 0, 0, 0), 0);
            return h.bucket_upload_finish!(u32(handle), ...put(rest), 0, 0, 0, 0);
        },
    };
}

describe("bucket host ops", () => {
    test("put/head/get/delete roundtrip with metadata", async () => {
        const g = guest({ default: createMemoryBucket() });
        assert.equal(await g.put({ key: "a/b.txt", contentType: "text/plain", metadata: [["owner", "ana"]] }, "hello"), 0);

        const head = await g.head("a/b.txt");
        assert.equal(head.key, "a/b.txt");
        assert.equal(head.size, 5);
        assert.equal(head.contentType, "text/plain");
        assert.deepEqual(head.metadata, [["owner", "ana"]]);
        assert.ok(head.lastModified > 0);

        const got = await g.get({ key: "a/b.txt", range: { offset: 1, length: 3 } });
        assert.equal(got.body, "ell");
        assert.equal(got.meta.size, 5);

        assert.equal(await g.del("a/b.txt"), 0);
        assert.equal(await g.head("a/b.txt"), -1);
        assert.equal(await g.get({ key: "a/b.txt" }), -1);
    });

    test("list rolls up prefixes and pages", async () => {
        const g = guest({ default: createMemoryBucket() });
        for (const k of ["p/1", "p/2", "p/q/3", "x"]) await g.put({ key: k }, "v");

        const level = await g.list({ prefix: "p/", delimiter: "/", limit: 1000 });
        assert.deepEqual(level.objects.map((o: { key: string }) => o.key), ["p/1", "p/2"]);
        assert.deepEqual(level.prefixes, ["p/q/"]);
        assert.equal(level.cursor, null);

        const first = await g.list({ prefix: "", limit: 2 });
        assert.equal(first.objects.length, 2);
        const second = await g.list({ prefix: "", limit: 2, cursor: first.cursor });
        assert.deepEqual(second.objects.map((o: { key: string }) => o.key), ["p/q/3", "x"]);
        assert.equal(second.cursor, null);
    });

    test("open streams the body", async () => {
        const g = guest({ default: createMemoryBucket() });
        await g.put({ key: "s" }, "abcdefg");
        const r = (await g.open({ key: "s", range: { offset: 1 } }))!;
        assert.equal(r.meta.size, 7);
        let text = "";
        for (let chunk = await g.read(r.handle); chunk.length > 0; chunk = await g.read(r.handle)) text += chunk;
        assert.equal(text, "bcdefg");
        assert.equal(await g.open({ key: "missing" }), null);
    });

    test("uploads go multipart, or one put without it", async () => {
        const mem = createMemoryBucket();
        const g = guest({ default: mem });
        assert.equal(await g.upload({ key: "m", contentType: "x/y" }, ["ab", "cd"], "e"), 0);
        const got = await g.get({ key: "m" });
        assert.equal(got.body, "abcde");
        assert.equal(got.meta.contentType, "x/y");

        const { createMultipartUpload: _, ...plain } = mem;
        const g2 = guest({ default: plain as BucketBinding });
        assert.equal(await g2.upload({ key: "n" }, ["12", "34"], "5"), 0);
        assert.equal((await g2.get({ key: "n" })).body, "12345");
    });

    test("missing bindings and failures are reported", async () => {
        assert.equal(await guest(undefined).head("a"), -2);
        const broken = { ...createMemoryBucket(), get: async () => { throw new Error("boom"); } };
        const orig = console.error;
        console.error = () => {};
        try {
            assert.equal(await guest({ default: broken }).get({ key: "a" }), -3);
        } finally {
            console.error = orig;
        }
    });

    test("R2-style Headers metadata and quoted etags are normalized", async () => {
        const r2: BucketBinding = {
            ...createMemoryBucket(),
            head: async (key) => ({
                key,
                size: 1,
                etag: "\"abc\"",
                uploaded: new Date(1000),
                httpMetadata: new Headers({ "content-type": "a/b", "cache-control": "no-store" }),
            }),
        };
        const head = await guest({ default: r2 }).head("k");
        assert.equal(head.etag, "abc");
        assert.equal(head.lastModified, 1000);
        assert.equal(head.contentType, "a/b");
        assert.equal(head.cacheControl, "no-store");
    });
});
