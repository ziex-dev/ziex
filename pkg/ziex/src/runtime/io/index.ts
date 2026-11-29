import { Suspending } from "../jspi";
import { i64, type Handlers } from "../host";

/** An `Io.Web.concurrent` task as JS tracks it. */
type Task = { done: boolean; joiners: (() => void)[]; wake: (() => void) | null };

/**
 * Host ops backing `zx.Io.Web`: clocks, entropy, sleep and concurrent tasks.
 * `runTask` enters the wasm to run a task (`__zx_cb`); without it, or without JSPI,
 * `concurrent` reports that concurrency is unavailable.
 */
export function createIoHandlers(getMemory: () => WebAssembly.Memory, runTask?: (id: number) => void): Handlers {
    const tasks = new Map<number, Task>();
    // Futex waiters per address, in arrival order.
    const futexes = new Map<number, (() => void)[]>();
    // `getRandomValues` fills at most 64 KiB per call.
    const maxRandomChunk = 65536;
    let warnedSleep = false;

    const sleepSync = (ms: number): void => {
        if (!warnedSleep) {
            warnedSleep = true;
            console.warn("zx.Io.Web: sleep without JSPI blocks the page");
        }
        if (ms < 0) return;
        const end = performance.now() + ms;
        while (performance.now() < end) { /* busy-wait */ }
    };

    const sleepAsync = (ms: number): Promise<void> =>
        new Promise((resolve) => { if (ms >= 0) setTimeout(resolve, ms); });

    // Like `sleepAsync`, but `task_wake` ends it early.
    const taskSleep = (task: Task | undefined, ms: number): Promise<void> =>
        new Promise((resolve) => {
            const timer = ms >= 0 ? setTimeout(() => wake(), ms) : undefined;
            const wake = () => {
                clearTimeout(timer);
                if (task) task.wake = null;
                resolve();
            };
            if (task) task.wake = wake;
        });

    const nowNs = (source: number): bigint => {
        const ms = source === 0 ? performance.timeOrigin + performance.now() : performance.now();
        const whole = Math.floor(ms);
        return BigInt(whole) * 1_000_000n + BigInt(Math.round((ms - whole) * 1e6));
    };
    const writeI64 = (ptr: number, value: bigint): void => {
        new DataView(getMemory().buffer).setBigInt64(ptr >>> 0, value, true);
    };

    return {
        io_now: (source, out) => writeI64(out, nowNs(source)),
        io_resolution: (out) => writeI64(out, (globalThis as any).crossOriginIsolated ? 5_000n : 100_000n),
        // Negative waits forever.
        io_sleep: (lo, hi) => {
            const ns = i64(lo, hi);
            const ms = ns < 0 ? -1 : ns / 1e6;
            return Suspending ? sleepAsync(ms) : sleepSync(ms);
        },
        task_spawn: (id) => {
            if (!Suspending || !runTask) return -1;
            tasks.set(id, { done: false, joiners: [], wake: null });
            setTimeout(() => runTask(id), 0);
            return 0;
        },
        task_done: (id) => {
            const task = tasks.get(id);
            if (!task) return;
            task.done = true;
            for (const resume of task.joiners) resume();
        },
        // The awaiter; JS forgets the task once it is joined.
        task_join: (id) => {
            const task = tasks.get(id);
            if (!task || task.done) return void tasks.delete(id);
            return new Promise<void>((resolve) => task.joiners.push(resolve)).then(() => void tasks.delete(id));
        },
        task_sleep: (id, lo, hi) => {
            const ns = i64(lo, hi);
            return taskSleep(tasks.get(id), ns < 0 ? -1 : ns / 1e6);
        },
        task_wake: (id) => tasks.get(id)?.wake?.(),
        // Called once the guest has checked the value; nothing runs in between, so no
        // wake is missed. A task's `cancel` (task id non-zero) also ends the wait.
        futex_wait: (addr, id, lo, hi) => {
            if (!Suspending) return -38;
            const ns = i64(lo, hi);
            const task = id ? tasks.get(id) : undefined;
            return new Promise<void>((resolve) => {
                const waiters = futexes.get(addr) ?? [];
                futexes.set(addr, waiters);
                const timer = ns >= 0 ? setTimeout(() => wake(), ns / 1e6) : undefined;
                const wake = () => {
                    clearTimeout(timer);
                    const i = waiters.indexOf(wake);
                    if (i >= 0) waiters.splice(i, 1);
                    if (waiters.length === 0 && futexes.get(addr) === waiters) futexes.delete(addr);
                    if (task) task.wake = null;
                    resolve();
                };
                waiters.push(wake);
                if (task) task.wake = wake;
            });
        },
        futex_wake: (addr, max) => {
            const waiters = futexes.get(addr);
            if (!waiters) return 0;
            const woken = waiters.slice(0, max >>> 0);
            for (const wake of woken) wake();
            return woken.length;
        },
        io_random: (ptr, len) => {
            const bytes = new Uint8Array(getMemory().buffer, ptr >>> 0, len >>> 0);
            const crypto = globalThis.crypto;
            if (!crypto?.getRandomValues) {
                for (let i = 0; i < bytes.length; i++) bytes[i] = Math.floor(Math.random() * 256);
                return 0;
            }
            for (let off = 0; off < bytes.length; off += maxRandomChunk) {
                crypto.getRandomValues(bytes.subarray(off, off + maxRandomChunk));
            }
            return 1;
        },
    };
}
