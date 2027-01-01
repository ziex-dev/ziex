import { concatBytes, textDecoder, textEncoder } from "../mem";
import { toBytes, type KVValue, type PutOptions } from "../kv/entry";
import type { KVNamespace } from "../kv";
import { DIR as OPFS_DIR } from "../io/fs/opfs";

// `zx.kv`: kept in memory, written through to OPFS as `Kv.Fs` files.

type Entry = { value: Uint8Array; expiresAt: number };

const nowSeconds = () => Math.floor(Date.now() / 1000);

/** `kv/<ns>/<base64url key>`, each value after a `[1,<expires_at>]\n` line (0 never expires). */
export class DirKv {
    readonly ready: Promise<void>;
    readonly bindings: Record<string, KVNamespace>;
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
