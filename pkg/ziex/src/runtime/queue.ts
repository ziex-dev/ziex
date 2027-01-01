import { textEncoder } from "./mem";
import { hasJspi } from "./jspi";
import type { Instance } from "./instance";
import { borrow, giveBack, type ReusableInstance, type ServeOptions } from "./reuse";

/** One message of a {@link QueueBatch}. */
export interface QueueMessage {
    readonly id: string;
    readonly body: unknown;
    /** 1 on the first delivery. */
    readonly attempts: number;
    ack(): void;
    retry(options?: { delaySeconds?: number }): void;
}

/** What a queue consumer receives; Cloudflare's `MessageBatch` is one as is. */
export interface QueueBatch {
    readonly queue: string;
    readonly messages: readonly QueueMessage[];
}

// Each suspended job holds a 1 MiB wasm stack, of the isolate's 128 MB.
const MAX_RUNNING_JOBS = 10;

/** Resolves to -1 once the job is done, else to the seconds to wait before trying again. */
export type JobRunner = (message: Pick<QueueMessage, "id" | "body" | "attempts">) => Promise<number>;

/** Runs a batch's jobs, acknowledging each once it is done. */
export async function runBatch(batch: QueueBatch, opts: Omit<ServeOptions, "request">): Promise<void> {
    if (!hasJspi) throw new Error("ziex: running jobs requires WebAssembly JSPI");
    const all = { ...opts, request: new Request("https://ziex.internal/") };

    let current: Promise<ReusableInstance> | null = null;
    const run = async (message: QueueMessage): Promise<void> => {
        const mine = current ??= borrow(all);
        try {
            const wait = await jobRunner(await mine)(message);
            if (wait < 0) message.ack();
            else message.retry(wait > 0 ? { delaySeconds: wait } : undefined);
        } catch (e) {
            // A trapped instance can't be trusted, so the next job starts another.
            console.error("[ziex] a job's wasm failed:", e);
            if (current === mine) current = null;
            message.retry();
        }
    };

    const waiting = [...batch.messages];
    const lane = async () => {
        for (let next = waiting.shift(); next; next = waiting.shift()) await run(next);
    };
    await Promise.all(Array.from({ length: Math.min(MAX_RUNNING_JOBS, waiting.length) }, lane));
    if (current) giveBack(opts.module, await current);
}

export function jobRunner(inst: Instance): JobRunner {
    const exports = inst.instance.exports;
    if (!exports.__zx_job) throw new Error("this wasm was built with an older Ziex: rebuild it with the version of the JS package");
    const alloc = exports.__zx_alloc as (size: number) => number;
    const job = inst.promising(exports.__zx_job as (...args: number[]) => number);
    return async ({ id, body, attempts }) => {
        const name = textEncoder.encode(id);
        const bytes = textEncoder.encode(typeof body === "string" ? body : JSON.stringify(body) ?? "");
        const ptr = alloc(name.length + bytes.length) >>> 0;
        if (!ptr) throw new Error("out of memory for a job");
        const at = new Uint8Array(inst.memory().buffer, ptr);
        at.set(name);
        at.set(bytes, name.length);
        return (await job(ptr, name.length, bytes.length, attempts)) as number;
    };
}
