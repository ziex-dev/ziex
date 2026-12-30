import { instantiate } from "./instance";
import { newHttpState, type HttpState } from "./http";
import { concatBytes, textDecoder, textEncoder } from "./mem";
import { newWsState } from "./ws";
import { isHealthy, park, supportsReuse, type ReusableInstance } from "./reuse";
import { hasJspi } from "./jspi";
import { toBytes, type KVValue, type PutOptions } from "./kv/entry";
import type { KVNamespace } from "./kv";
import { DIR as OPFS_DIR } from "./io/fs/opfs";

// Serves requests with an app's server wasm inside a browser Worker, as the edge does
// (`instantiate`, host tasks, `zx.kv` bindings), for the playground. Loaded with
// `importScripts`; the worker's wasm calls `globalThis.__zx_sandbox.serve`.

/** One response: header lines are `Name: value\n`. */
export type Served = { status: number; headers: string; body: Uint8Array; log: string; error?: string };

/**
 * Runs `module` for one request. `kvDir` is the `zx.kv` directory under the worker's
 * file system root (OPFS `zx/`), in `Kv.Fs`'s layout; empty keeps KV in memory.
 * A Promise with JSPI; without, the request runs synchronously (sleeps busy-wait).
 * With JSPI an instance serves many requests, so what the app keeps in memory stays.
 */
export function serve(
    module: WebAssembly.Module,
    method: string,
    url: string,
    headers: string,
    body: Uint8Array,
    kvDir: string,
): Served | Promise<Served> {
    const kv = openKv(kvDir);
    if (!hasJspi) return run(module, method, url, headers, body, kv, false) as Served;
    return kv.ready.then(() => supportsReuse(module)
        ? runReused(module, method, url, headers, body, kv)
        : run(module, method, url, headers, body, kv, true));
}

type Parked = Pick<ReusableInstance, "serve" | "setRequest" | "memory" | "http" | "served"> & { lines: string[] };

async function runReused(
    module: WebAssembly.Module,
    method: string,
    url: string,
    headers: string,
    body: Uint8Array,
    kv: DirKv,
): Promise<Served> {
    let idle = kv.idle.get(module);
    if (!idle) kv.idle.set(module, (idle = []));

    const request = toRequest(method, url, headers);
    let inst = idle.pop();
    const http = inst?.http ?? newHttpState();
    const lines = inst?.lines ?? [];
    let error: unknown;
    try {
        if (inst) {
            Object.assign(http, newHttpState());
            inst.setRequest(request, body);
        } else {
            const parked = await park({
                module, request, body, bindings: { kv: kv.bindings }, http, ws: newWsState(), log: (line) => lines.push(line),
            });
            inst = { ...parked, http, lines, served: 0 };
        }
        await inst.serve();
        inst.served++;
    } catch (e) {
        // A trapped instance is dropped.
        error = e ?? new Error("The server stopped");
    }
    await kv.flush();
    const served = result(http, lines.splice(0), error);
    if (inst && error === undefined && isHealthy(inst)) idle.push(inst);
    return served;
}

function run(
    module: WebAssembly.Module,
    method: string,
    url: string,
    headers: string,
    body: Uint8Array,
    kv: DirKv,
    jspi: boolean,
): Served | Promise<Served> {
    const lines: string[] = [];
    const http = newHttpState();
    const finish = (error?: unknown): Served | Promise<Served> => {
        const served = result(http, lines, error);
        return jspi ? kv.flush().then(() => served) : served;
    };
    let inst;
    try {
        inst = instantiate({
            module,
            request: toRequest(method, url, headers),
            body,
            bindings: { kv: kv.bindings },
            http,
            ws: newWsState(),
            log: (line) => lines.push(line),
        });
    } catch (e) {
        return finish(e);
    }
    const entry = inst.instance.exports._start as () => void;
    if (!jspi) {
        try {
            entry();
        } catch (e) {
            return finish(e);
        }
        return finish();
    }
    return inst.promising(entry)().then(() => finish(), (e: unknown) => finish(e));
}

function result(http: HttpState, lines: string[], error?: unknown): Served {
    let headers = "";
    http.headers.forEach((value, name) => {
        if (name !== "set-cookie") headers += `${name}: ${value}\n`;
    });
    for (const cookie of http.headers.getSetCookie?.() ?? []) headers += `set-cookie: ${cookie}\n`;
    const log = lines.length ? lines.join("\n") + "\n" : "";
    const served: Served = { status: http.status, headers, body: concatBytes(http.bodyChunks), log };
    if (error !== undefined) served.error = error instanceof Error ? error.message : String(error);
    else if (!http.committed && !http.ended) served.error = "The server sent no response";
    return served;
}

// A plain `Headers` keeps the names a `Request` would drop (Cookie, Host, ...).
function toRequest(method: string, url: string, headers: string): Request {
    return { url, method, headers: parseHeaders(headers) } as unknown as Request;
}

function parseHeaders(text: string): Headers {
    const headers = new Headers();
    for (const line of text.split("\n")) {
        const colon = line.indexOf(":");
        if (colon <= 0) continue;
        try {
            headers.append(line.slice(0, colon).trim(), line.slice(colon + 1).trim());
        } catch {
            // Invalid name or value.
        }
    }
    return headers;
}

// --- zx.kv: kept in memory, written through to OPFS as `Kv.Fs` files ---

type Entry = { value: Uint8Array; expiresAt: number };

const stores = new Map<string, DirKv>();

function openKv(dir: string): DirKv {
    let kv = stores.get(dir);
    if (!kv) stores.set(dir, (kv = new DirKv(dir)));
    return kv;
}

const nowSeconds = () => Math.floor(Date.now() / 1000);

/** `kv/<ns>/<base64url key>`, each value after a `[1,<expires_at>]\n` line (0 never expires). */
class DirKv {
    readonly ready: Promise<void>;
    readonly bindings: Record<string, KVNamespace>;
    readonly idle = new WeakMap<WebAssembly.Module, Parked[]>();
    private namespaces = new Map<string, Map<string, Entry>>();
    private writes: Promise<void> = Promise.resolve();
    private dir: string;

    constructor(dir: string) {
        this.dir = dir;
        this.ready = dir ? this.load().catch((err) => console.warn("zx: couldn't load KV:", err)) : Promise.resolve();
        // Any namespace name resolves, as `zx.kv.scoped(name)` asks.
        this.bindings = new Proxy({}, {
            get: (_, ns) => (typeof ns === "string" ? this.namespace(ns) : undefined),
        });
    }

    flush(): Promise<void> {
        return this.writes;
    }

    private entries(ns: string): Map<string, Entry> {
        let map = this.namespaces.get(ns);
        if (!map) this.namespaces.set(ns, (map = new Map()));
        return map;
    }

    // Sync methods, so the bindings also work without JSPI.
    private namespace(ns: string): KVNamespace {
        const live = (key: string): Entry | null => {
            const entry = this.entries(ns).get(key);
            if (!entry) return null;
            if (entry.expiresAt !== 0 && nowSeconds() >= entry.expiresAt) {
                this.delete(ns, key);
                return null;
            }
            return entry;
        };
        return {
            get: (key: string) => live(key)?.value.slice() ?? null,
            put: (key: string, value: KVValue, options?: PutOptions) => {
                const expiresAt = options?.expiration ?? (options?.expirationTtl !== undefined ? nowSeconds() + options.expirationTtl : 0);
                const entry = { value: toBytes(value), expiresAt };
                this.entries(ns).set(key, entry);
                this.persist(ns, key, entry);
            },
            del: (key: string) => this.delete(ns, key),
            list: (options?: { prefix?: string }) => ({
                keys: [...this.entries(ns).keys()]
                    .filter((name) => (!options?.prefix || name.startsWith(options.prefix)) && live(name) !== null)
                    .map((name) => ({ name })),
            }),
        };
    }

    private delete(ns: string, key: string): void {
        if (this.entries(ns).delete(key)) this.persist(ns, key, null);
    }

    private persist(ns: string, key: string, entry: Entry | null): void {
        if (!this.dir) return;
        this.writes = this.writes.then(async () => {
            const dir = await this.handle([ns], true);
            const name = base64url(key);
            if (!entry) return dir!.removeEntry(name).catch(() => {});
            const head = textEncoder.encode(`[1,${entry.expiresAt}]\n`);
            const writable = await (await dir!.getFileHandle(name, { create: true })).createWritable();
            await writable.write(concatBytes([head, entry.value]) as Uint8Array<ArrayBuffer>);
            await writable.close();
        }).catch((err) => console.warn("zx: couldn't save KV:", err));
    }

    private async load(): Promise<void> {
        const root = await this.handle([], false);
        if (!root) return;
        for await (const [ns, nsHandle] of entriesOf(root)) {
            if (nsHandle.kind !== "directory") continue;
            for await (const [name, file] of entriesOf(nsHandle as FileSystemDirectoryHandle)) {
                if (file.kind !== "file") continue;
                const raw = new Uint8Array(await (await (file as FileSystemFileHandle).getFile()).arrayBuffer());
                const nl = raw.subarray(0, 64).indexOf(10);
                const meta = nl < 0 ? null : /^\[1,(\d+)\]$/.exec(textDecoder.decode(raw.subarray(0, nl)));
                const key = meta && unbase64url(name);
                if (key === null || !meta) continue;
                this.entries(ns).set(key, { value: raw.slice(nl + 1), expiresAt: Number(meta[1]) });
            }
        }
    }

    private async handle(sub: string[], create: boolean): Promise<FileSystemDirectoryHandle | null> {
        let handle = await navigator.storage.getDirectory();
        for (const seg of [OPFS_DIR, ...this.dir.split("/").filter(Boolean), ...sub]) {
            try {
                handle = await handle.getDirectoryHandle(seg, { create });
            } catch (err) {
                if (!create && (err as DOMException)?.name === "NotFoundError") return null;
                throw err;
            }
        }
        return handle;
    }
}

function entriesOf(dir: FileSystemDirectoryHandle): AsyncIterable<[string, FileSystemHandle]> {
    return (dir as unknown as { entries(): AsyncIterable<[string, FileSystemHandle]> }).entries();
}

function base64url(key: string): string {
    let bin = "";
    for (const byte of textEncoder.encode(key)) bin += String.fromCharCode(byte);
    return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function unbase64url(name: string): string | null {
    try {
        const bin = atob(name.replace(/-/g, "+").replace(/_/g, "/"));
        return new TextDecoder("utf-8", { fatal: true }).decode(Uint8Array.from(bin, (c) => c.charCodeAt(0)));
    } catch {
        return null;
    }
}

(globalThis as { __zx_sandbox?: unknown }).__zx_sandbox = { serve };
