import { type WasmAllocRef, guestIO } from "../mem";
import type { KVNamespace, SyncKVNamespace } from "../kv";
import { textOrBytes, toBytes } from "./entry";
import { Suspending } from "../jspi";
import { type Handlers, settle, then } from "../host";
import { encodeStrings } from "../wire";

const jspi = Suspending !== undefined;
const miss = jspi ? -1 : 0;

/** Our backends export `del`; Cloudflare KV uses `delete`. */
function kvDel(binding: KVNamespace, key: string): ReturnType<KVNamespace["del"]> {
    const b = binding as KVNamespace & { delete?: KVNamespace["del"] };
    return (b.del ?? b.delete)!.call(b, key);
}

function isSyncKVNamespace(binding: KVNamespace): binding is SyncKVNamespace {
    return typeof binding.get === "function" && binding.get.constructor.name !== "AsyncFunction";
}

export type KVHandlerOptions = {
    // "background" never suspends put/delete: the guest issues them through
    // `__zx.call`, so they must complete synchronously.
    writes?: "await" | "background";
};

function background(r: number | Promise<number>): number {
    if (r instanceof Promise) {
        r.catch((err) => console.error("zx.kv write failed:", err));
        return 0;
    }
    return r;
}

/** Host ops for key/value namespace bindings. */
export function createKvHandlers(
    bindings: Record<string, KVNamespace>,
    getMemory: () => WebAssembly.Memory,
    allocRef: WasmAllocRef,
    options: KVHandlerOptions = {},
): Handlers {
    const mem = guestIO(getMemory, allocRef);
    const write = options.writes === "background" ? background : (r: number | Promise<number>) => r;

    const resolve = (ptr: number, len: number): KVNamespace | null => {
        const b = bindings[mem.readString(ptr, len)] ?? bindings["default"] ?? null;
        return !b || jspi || isSyncKVNamespace(b) ? b : null;
    };

    return {
        kv_get: (np, nl, kp, kl, out) => {
            const b = resolve(np, nl);
            if (!b) return -1;
            // Cloudflare KV returns text by default, which would mangle binary values.
            return then(b.get(mem.readString(kp, kl), "arrayBuffer"), (value) =>
                value == null ? -1 : mem.writeOut(out, toBytes(value)));
        },

        // The TTL is passed through as is; puts the binding rejects surface as `error.PutFailed`.
        kv_put: (np, nl, kp, kl, vp, vl, ttl) => {
            const b = resolve(np, nl);
            if (!b) return miss;
            const key = mem.readString(kp, kl);
            const value = textOrBytes(mem.copy(vp, vl));
            return write(settle(
                () => b.put(key, value, ttl > 0 ? { expirationTtl: ttl } : undefined),
                () => 0,
                () => -1,
            ));
        },

        kv_delete: (np, nl, kp, kl) => {
            const b = resolve(np, nl);
            if (!b) return miss;
            return write(then(kvDel(b, mem.readString(kp, kl)), () => 0));
        },

        kv_list: (np, nl, pp, pl, out) => {
            const b = resolve(np, nl);
            if (!b) return mem.writeOut(out, new Uint8Array(0));
            const prefix = mem.readString(pp, pl);
            return then(b.list(prefix ? { prefix } : undefined), ({ keys }) =>
                mem.writeOut(out, keys.length > 0 ? encodeStrings(keys.map((k) => k.name)) : new Uint8Array(0)));
        },
    };
}
