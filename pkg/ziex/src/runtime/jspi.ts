type SuspendingCtor = new <T extends (...args: any[]) => any>(fn: T) => T;
type Promising = <T extends (...args: any[]) => any>(fn: T) => (...args: Parameters<T>) => Promise<unknown>;

export const Suspending = (WebAssembly as any).Suspending as SuspendingCtor | undefined;
export const promising = (WebAssembly as any).promising as Promising | undefined;

export const hasJspi: boolean = typeof Suspending === "function" && typeof promising === "function";

/** A call into wasm and the shadow stack it runs on. */
type Call = {
    /** Top of its stack: the main stack's, or a region from `#region`. */
    top: number;
    onMain: boolean;
    /** `__stack_pointer` while it was suspended. */
    sp: number;
    suspended: boolean;
    active: boolean;
    /** What it interrupted: restored when it suspends or finishes. */
    saved: { sp: number; running: Call | null };
};

/** Shadow stack per suspended call; the main stack's size (Zig's wasm default). */
const stackSize = (1 << 20) - 16;

/**
 * Keeps JSPI safe when several calls into one wasm instance are suspended at once.
 *
 * JSPI swaps the wasm call stack but not the shadow stack Zig keeps in linear memory
 * (`__stack_pointer`). A call that enters while another holds the main stack (running
 * or suspended) gets a stack of its own, and every suspend and resume swaps
 * `__stack_pointer`, so suspended calls resume in whatever order they become ready.
 * One call resumes at a time: until it suspends again or finishes, other resumes and
 * new calls wait.
 *
 * Route every export that may suspend through `promising` and every suspending import
 * through `suspending`, then `attach` the instance.
 */
export class SuspendGate {
    #promising: Promising;
    #Suspending: SuspendingCtor;
    #sp: WebAssembly.Global | null = null;
    #alloc: ((size: number) => number) | null = null;
    #mainTop = 0;
    // Call that holds the main stack until it finishes.
    #mainCall: Call | null = null;
    // Free region tops.
    #pool: number[] = [];
    // Call whose code is running right now.
    #running: Call | null = null;
    // Call that was resumed and hasn't suspended again or finished yet.
    #resuming: Call | null = null;
    // Suspended calls whose promise settled, in the order they did.
    #ready: { call: Call; resume: () => void }[] = [];
    // Calls that arrived while one was resuming.
    #deferred: (() => void)[] = [];

    constructor(jspi: { promising: Promising; Suspending: SuspendingCtor }) {
        this.#promising = jspi.promising;
        this.#Suspending = jspi.Suspending;
    }

    /** The instance's `__stack_pointer` and an allocator for extra stacks. */
    attach(stackPointer: WebAssembly.Global | undefined, alloc: (size: number) => number): void {
        if (!stackPointer) return console.warn("zx: wasm doesn't export __stack_pointer; concurrent suspends are unsafe");
        this.#sp = stackPointer;
        this.#mainTop = stackPointer.value as number;
        this.#alloc = alloc;
    }

    promising<F extends (...args: any[]) => any>(fn: F): (...args: Parameters<F>) => Promise<unknown> {
        const run = this.#promising(fn);
        return (...args) => {
            if (!this.#sp) return run(...args);
            if (this.#resuming === null) return this.#enter(run, args);
            return new Promise((resolve, reject) => {
                this.#deferred.push(() => this.#enter(run, args).then(resolve, reject));
            });
        };
    }

    // V8 suspends on every call, a plain result included (it resumes a microtask
    // later), so each one is tracked as a suspend.
    suspending<F extends (...args: any[]) => any>(fn: F): F {
        return new this.#Suspending((...args: Parameters<F>) => {
            const result = fn(...args);
            const call = this.#resuming ?? this.#running;
            if (!this.#sp || !call) return result;
            call.sp = this.#sp.value as number;
            call.suspended = true;
            this.#deactivate(call);
            if (this.#resuming === call) this.#settle();
            return this.#suspend(call, Promise.resolve(result));
        }) as unknown as F;
    }

    #enter(run: (...args: any[]) => Promise<unknown>, args: any[]): Promise<unknown> {
        const onMain = this.#running === null && this.#mainCall === null;
        const call: Call = {
            top: onMain ? this.#mainTop : this.#region(),
            onMain,
            sp: 0,
            suspended: false,
            active: false,
            saved: { sp: 0, running: null },
        };
        if (onMain) this.#mainCall = call;
        this.#activate(call, call.top);
        let result: Promise<unknown>;
        try {
            result = run(...args);
        } finally {
            // Unless it suspended, which already switched back.
            if (call.active) this.#deactivate(call);
        }
        this.#tryResume();
        return result.finally(() => {
            // Release its stack first, so idle isn't computed from a finished call.
            if (call.onMain) this.#mainCall = null;
            else this.#pool.push(call.top);
            if (call.active) this.#deactivate(call);
            if (this.#resuming === call) this.#settle();
        });
    }

    async #suspend(call: Call, pending: Promise<unknown>): Promise<unknown> {
        let value: unknown;
        let error: unknown;
        let failed = false;
        try {
            value = await pending;
        } catch (err) {
            error = err;
            failed = true;
        }
        await new Promise<void>((resume) => {
            this.#ready.push({ call, resume });
            this.#tryResume();
        });
        if (failed) throw error;
        return value;
    }

    #tryResume(): void {
        if (this.#resuming !== null || this.#running !== null) return;
        const next = this.#ready.shift();
        if (!next) return;
        this.#resuming = next.call;
        this.#activate(next.call, next.call.sp);
        next.resume();
    }

    #settle(): void {
        this.#resuming = null;
        // Not inline: this can run inside an import, before the caller has suspended.
        queueMicrotask(() => {
            while (this.#resuming === null && this.#deferred.length > 0) this.#deferred.shift()!();
            this.#tryResume();
        });
    }

    #activate(call: Call, sp: number): void {
        call.saved = { sp: this.#sp!.value as number, running: this.#running };
        call.suspended = false;
        call.active = true;
        this.#running = call;
        this.#sp!.value = sp;
    }

    #deactivate(call: Call): void {
        call.active = false;
        this.#running = call.saved.running;
        // Back to the interrupted call, or to idle: below a suspended main-stack call,
        // where untracked calls (e.g. `__zx_alloc`) can't reach its frames.
        const main = this.#mainCall;
        this.#sp!.value = this.#running ? call.saved.sp : main?.suspended ? main.sp : this.#mainTop;
    }

    #region(): number {
        const top = this.#pool.pop();
        if (top !== undefined) return top;
        const base = this.#alloc!(stackSize) >>> 0;
        if (!base) throw new Error("zx: out of memory for a wasm stack");
        return (base + stackSize) & ~15;
    }
}

/** A gate for one wasm instance, or null without JSPI. */
export function createSuspendGate(): SuspendGate | null {
    return hasJspi ? new SuspendGate({ promising: promising!, Suspending: Suspending! }) : null;
}
