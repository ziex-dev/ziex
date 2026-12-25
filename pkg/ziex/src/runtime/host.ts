import { Suspending, type SuspendGate } from "./jspi";

/**
 * Host functions behind `__zx.call` (never suspends) and `__zx.wait` (may suspend
 * via JSPI). Mirrors `Op` in `src/runtime/wasm/imports.zig`; append only.
 */
export const ops = [
    "io_now",
    "io_resolution",
    "io_sleep",
    "io_random",
    "net_fetch",
    "net_take",
    "net_open",
    "net_read",
    "net_close",
    "http_commit",
    "http_write",
    "http_end",
    "ws_upgrade",
    "ws_write",
    "ws_close",
    "ws_recv",
    "ws_subscribe",
    "ws_unsubscribe",
    "ws_publish",
    "ws_is_subscribed",
    "sys_park",
    "kv_get",
    "kv_put",
    "kv_delete",
    "kv_list",
    "db_open",
    "db_run",
    "db_get",
    "db_all",
    "db_values",
    "env_call",
    "email_send",
    "fs_open",
    "fs_close",
    "fs_read",
    "fs_write",
    "fs_stat",
    "fs_set_len",
    "fs_seek",
    "fs_mkdir",
    "fs_remove",
    "fs_rename",
    "fs_readdir",
    "fs_sync",
    "worker_call",
    "bucket_head",
    "bucket_get",
    "bucket_put",
    "bucket_delete",
    "bucket_list",
    "bucket_open",
    "bucket_read",
    "bucket_close",
    "bucket_upload",
    "bucket_upload_part",
    "bucket_upload_finish",
    "bucket_upload_abort",
    "worker_post",
    "ws_set_publish_to_self",
    "task_spawn",
    "task_join",
    "task_done",
    "task_sleep",
    "task_wake",
    "futex_wait",
    "futex_wake",
    "db_batch",
    "db_session_open",
    "db_session_bookmark",
    "db_session_close",
    "secret_get",
    "ws_broadcast",
    "ws_accept",
    "ws_select",
    "sys_reuse",
    "req_head",
    "req_body",
    "env_vars",
] as const;

export type Op = (typeof ops)[number];

/** Seven u32 argument slots; slices arrive as (ptr, len), 64-bit ints as (lo, hi). */
export type Handler = (
    a: number, b: number, c: number, d: number, e: number, f: number, g: number,
) => number | void | Promise<number | void>;

export type Handlers = Partial<Record<Op, Handler>>;

export type HostImports = { call: Function; wait: Function };

/** Returned for ops this host doesn't implement. */
export const unsupported = -38;

/** Returned when the named binding isn't there. */
export const missing = -2;

/** Joins the (lo, hi) halves of an i64 argument. */
export function i64(lo: number, hi: number): number {
    return hi * 0x1_0000_0000 + (lo >>> 0);
}

export function createHostImports(handlers: Handlers, gate: SuspendGate | null = null): HostImports {
    const table = ops.map((name) => handlers[name]);

    const dispatch = (op: number, a: number, b: number, c: number, d: number, e: number, f: number, g: number) => {
        const handler = table[op];
        return handler ? handler(a, b, c, d, e, f, g) : unsupported;
    };

    const sync = (reason: string) =>
        (op: number, a: number, b: number, c: number, d: number, e: number, f: number, g: number) => {
            const result = dispatch(op, a, b, c, d, e, f, g);
            if (result instanceof Promise) throw new Error(`zx: ${ops[op]} ${reason}`);
            return result;
        };

    const call = sync("must not suspend");
    const wait = gate
        ? gate.suspending(dispatch)
        : Suspending
            ? new Suspending(dispatch)
            : sync("requires WebAssembly JSPI");
    return { call, wait };
}

/** `f` of a value that may still be on its way. */
export function then<T, R>(value: T | Promise<T>, f: (value: T) => R): R | Promise<R> {
    return value instanceof Promise ? value.then(f) : f(value);
}

/**
 * Calls a binding and maps its result, or what it threw, to an op's result.
 * RPC bindings return thenables, not native promises.
 */
export function settle<T>(
    call: () => T | PromiseLike<T>,
    ok: (value: T) => number,
    fail: (err: unknown) => number,
): number | Promise<number> {
    try {
        const result = call();
        if (typeof (result as PromiseLike<T> | undefined)?.then !== "function") return ok(result as T);
        return Promise.resolve(result).then(ok, fail);
    } catch (err) {
        return fail(err);
    }
}
