import { run } from "./runtime";
import type { StickyNamespace } from "./runtime";
import type { Bindings } from "./runtime/instance";
import { isDatabase, type Database } from "./runtime/db";
import { runBatch, type QueueBatch } from "./runtime/queue";

/**
 * Anything that can be resolved to a `WebAssembly.Module`:
 * - `WebAssembly.Module` - already compiled (Cloudflare Workers, wrangler)
 * - `ArrayBuffer` / `ArrayBufferView` - raw WASM bytes
 * - `Response` - a fetch() response whose body is the WASM binary
 * - `string` - an HTTP(S) URL or an absolute file path (Bun)
 * - `URL` - a URL object
 */
export type WasmInput =
    | WebAssembly.Module
    | ArrayBuffer
    | ArrayBufferView
    | Response
    | string
    | URL;

/**
 * Resolve any supported WASM input to a compiled `WebAssembly.Module`.
 * The result is NOT cached here - cache it at the call site if needed.
 */
export async function resolveModule(input: WasmInput): Promise<WebAssembly.Module> {
    if (typeof input === "string") {
        if (input.startsWith("http://") || input.startsWith("https://")) {
            return (WebAssembly as any).compileStreaming(fetch(input));
        }
        const url = input.startsWith("/") ? `file://${input}` : input;
        return (WebAssembly as any).compile(await fetch(url).then((r) => r.arrayBuffer()));
    }

    if (input instanceof URL) {
        return (WebAssembly as any).compileStreaming(fetch(input));
    }

    if (input instanceof Response) {
        return (WebAssembly as any).compileStreaming(input);
    }

    if (input instanceof ArrayBuffer) {
        return (WebAssembly as any).compile(input);
    }
    if (ArrayBuffer.isView(input)) {
        return (WebAssembly as any).compile((input as ArrayBufferView).buffer);
    }

    // Anything else is assumed to be an already-compiled WebAssembly.Module.
    // Intentionally avoid `instanceof WebAssembly.Module` - it fails across
    // different VM contexts (e.g. Vercel's edge runtime simulator).
    return input as unknown as WebAssembly.Module;
}

/** Keys of `Env` with a KV-like binding (host KV types rarely `extends` our interface). */
type KVKey<Env> = {
    [K in keyof Env]-?: Env[K] extends { get(...args: any[]): any; put(...args: any[]): any } ? K : never;
}[keyof Env];

/** Keys of `Env` whose value is a sticky long-lived fetch namespace. */
export type StickyKey<Env> = {
    [K in keyof Env]-?: Env[K] extends {
        idFromName(name: string): any;
        get(id: any, ...args: any[]): any;
    }
        ? K
        : never;
}[keyof Env];

/** Keys of `Env` with an object storage binding (e.g. Cloudflare R2). */
type BucketKey<Env> = {
    [K in keyof Env]-?: Env[K] extends { head(key: string): any; list(...args: any[]): any } ? K : never;
}[keyof Env];

/** Keys of `Env` with an email `send()` binding (e.g. Cloudflare `send_email`). */
type EmailKey<Env> = {
    [K in keyof Env]-?: Env[K] extends { send(message: any): any } ? K : never;
}[keyof Env];

export type ZiexOptions<Env = Record<string, unknown>> = {
    /** WASM module - accepts any {@link WasmInput}. Resolved and cached on first request. */
    module: WasmInput;
    /** Extra WASM import namespaces. */
    imports?: (mem: () => WebAssembly.Memory) => WebAssembly.Imports;
    /**
     * KV namespace bindings. Two forms are supported:
     *
     * - **Env key**: a single key from `Env` whose value is a `KVNamespace` - used as the `"default"` binding.
     * - **Name map**: `{ [bindingName]: envKey }` - map namespace names to env keys.
     *
     * @example Single env key (becomes the "default" binding)
     * ```ts
     * kv: "MY_KV"
     * ```
     * @example Name map
     * ```ts
     * kv: { default: "MY_KV", users: "USERS_KV" }
     * ```
     */
    kv?: KVKey<Env> | Record<string, KVKey<Env>>;
    /**
     * Email bindings behind `zx.email` with the wasm provider. Same shape as `kv`:
     *
     * - `"EMAIL"` maps `env.EMAIL` to the `"default"` binding.
     * - `{ default: "EMAIL", alerts: "ALERTS_EMAIL" }` maps multiple bindings.
     *
     * A Cloudflare `send_email` binding works as is; elsewhere provide any
     * {@link EmailBinding} on `env`.
     */
    email?: EmailKey<Env> | Record<string, EmailKey<Env>>;
    /**
     * Bucket bindings behind `zx.bucket` with the wasm provider. Same shape as `kv`:
     *
     * - `"BUCKET"` maps `env.BUCKET` to the `"default"` binding.
     * - `{ default: "BUCKET", media: "MEDIA_BUCKET" }` maps multiple bindings.
     *
     * A Cloudflare R2 binding works as is; elsewhere provide any
     * {@link BucketBinding} on `env`.
     */
    bucket?: BucketKey<Env> | Record<string, BucketKey<Env>>;
    /**
     * Env key of the binding that serves the app's static files (`"ASSETS"` on
     * Cloudflare, wrangler's `assets.binding`). The app's own fetches to its origin
     * (e.g. `zx.http.Client` fetching `/assets/...` on itself) are answered by it,
     * without leaving the host; what it doesn't have goes to the network.
     * A Worker can't otherwise fetch its own Custom Domain.
     */
    assets?: keyof Env & string;
    /**
     * Keep cacheable responses in the platform's edge cache (Cloudflare's
     * `caches.default`) and answer later requests from it. Responses from a
     * Worker skip Cloudflare's CDN otherwise, whatever their Cache-Control says.
     * Only GET responses with status 200, `Cache-Control: public` and a max-age
     * (or s-maxage), and no `Set-Cookie`, are kept, for that long. Keyed by URL.
     * No effect where there's no edge cache. Default `false`.
     */
    cache?: boolean;
    /**
     * Keep initialized instances alive and serve later requests on them instead of
     * instantiating the module per request. Needs JSPI and a module that exports
     * `__zx_serve` (current builds); otherwise falls back. Default `true`.
     */
    reuse?: boolean;
    /**
     * Env binding for sticky long-lived fetch (WebSocket upgrades, etc.).
     * Prefer platform helpers (e.g. `stateful(app, binding)` on Cloudflare) over setting this directly.
     */
    sticky?: StickyKey<Env>;
};

/**
 * Main Ziex application class. Mirrors the Hono API style - construct once,
 * export as default, and the runtime calls `fetch` for you.
 *
 * Works on Cloudflare Workers, Bun, and Vercel Edge out of the box.
 *
 * @example Cloudflare Workers / wrangler
 * ```ts
 * import { Ziex } from "ziex";
 * import { stateful } from "ziex/cloudflare";
 * import module from "./app.wasm";
 *
 * const app = new Ziex<Env>({ module, kv: "KV" });
 * export const ChatRoom = stateful(app, { binding: "CHAT_ROOM" });
 * export default app;
 * ```
 *
 * @example Bun
 * ```ts
 * import { Ziex } from "ziex";
 * import wasmPath from "./app.wasm" with { type: "wasm" };
 *
 * const app = new Ziex({ module: wasmPath });
 * export default app;
 * ```
 *
 * @example Vercel Edge
 * ```ts
 * import { Ziex } from "ziex";
 * import { handle } from "ziex/vercel";
 *
 * const app = new Ziex({ module: "https://example.com/app.wasm" });
 * export default handle(app);
 * ```
 */
export class Ziex<Env = Record<string, unknown>> {
    /** @internal Platform adapters read shared config from here. */
    protected readonly options: ZiexOptions<Env>;
    private resolved: WebAssembly.Module | null = null;

    constructor(options: ZiexOptions<Env>) {
        this.options = options;
    }

    protected async getModule(): Promise<WebAssembly.Module> {
        if (!this.resolved) this.resolved = await resolveModule(this.options.module);
        return this.resolved;
    }

    /**
     * Enable sticky upgrade forwarding and return host config for platform adapters
     * (e.g. Cloudflare {@linkcode stateful}).
     *
     * Requires `options.module` to already be a compiled `WebAssembly.Module`.
     */
    stickyHost(binding: StickyKey<Env>) {
        this.options.sticky = binding;
        const mod = this.options.module;
        if (
            mod instanceof ArrayBuffer ||
            ArrayBuffer.isView(mod) ||
            mod instanceof Response ||
            mod instanceof URL ||
            typeof mod === "string"
        ) {
            throw new Error(
                "sticky handlers require a compiled WebAssembly.Module (e.g. `import module from \"./app.wasm\"` under wrangler)",
            );
        }
        return {
            module: mod as unknown as WebAssembly.Module,
            imports: this.options.imports,
            bindings: (env: Env) => this.bindings(env),
        };
    }

    private bindings(env: Env): Bindings {
        const { kv, email, bucket, assets } = this.options;
        return {
            env,
            kv: pick(env, kv),
            db: databases(env),
            email: pick(env, email),
            bucket: pick(env, bucket),
            assets: assets && (env[assets] as Bindings["assets"]),
        };
    }

    /**
     * Fetch handler called by the runtime on every request.
     *
     * Arrow function so `this` is always the class instance, even when the
     * runtime extracts `fetch` from the exported object (e.g. Bun).
     */
    fetch = async (
        request: Request,
        env: Env,
        ctx?: { waitUntil(p: Promise<unknown>): void },
    ): Promise<Response> => {
        const cache = this.options.cache ? edgeCache(request) : undefined;
        if (cache) {
            const hit = await cache.match(request);
            if (hit) return hit;
        }
        const response = await this.serve(request, env, ctx);
        if (cache && ctx && isCacheable(response)) ctx.waitUntil(cache.put(request, response.clone()));
        return response;
    };

    /**
     * Queue handler: runs the `zx.Queue` jobs of a batch. Called by Cloudflare, or workerd, for
     * the queues this Worker consumes (wrangler's `queues.consumers`).
     */
    queue = async (batch: QueueBatch, env: Env): Promise<void> => {
        const module = await this.getModule();
        await runBatch(batch, { ...this.bindings(env), module, imports: this.options.imports });
    };

    private serve = async (
        request: Request,
        env: Env,
        ctx?: { waitUntil(p: Promise<unknown>): void },
    ): Promise<Response> => {
        const module = await this.getModule();
        const { imports, sticky, reuse } = this.options;
        return run({
            ...this.bindings(env),
            reuse,
            request,
            ctx,
            module,
            imports,
            sticky: sticky !== undefined ? (env[sticky] as unknown as StickyNamespace) : undefined,
        });
    };
}

/** The bindings `keys` names on `env`; a single key is the `"default"` one. */
function pick<Env, T>(env: Env, keys: keyof Env | Record<string, keyof Env> | undefined): Record<string, T> | undefined {
    if (keys === undefined) return undefined;
    const named = typeof keys === "object" ? keys : { default: keys };
    return Object.fromEntries(Object.entries(named).map(([name, key]) => [name, env[key] as T]));
}

/** Opened as `binding://<env key>`; `env.DATABASE_URL` picks the one behind `zx.db`. */
function databases(env: unknown): Record<string, Database> {
    return Object.fromEntries(Object.entries(env ?? {}).filter((entry): entry is [string, Database] => isDatabase(entry[1])));
}

/** The edge cache for a GET request, where the platform has one (Cloudflare). */
function edgeCache(request: Request): Cache | undefined {
    if (request.method !== "GET" || request.headers.get("upgrade")) return undefined;
    const caches_ = (globalThis as { caches?: { default?: Cache } }).caches;
    return caches_?.default;
}

/** Whether a response may be shared from the edge cache, per its own headers. */
export function isCacheable(response: Response): boolean {
    if (response.status !== 200 || response.headers.has("set-cookie")) return false;
    const cc = (response.headers.get("cache-control") ?? "").toLowerCase();
    if (!/(^|[,\s])public([,\s]|$)/.test(cc) || /no-store|private|no-cache/.test(cc)) return false;
    const age = /(?:s-maxage|max-age)\s*=\s*(\d+)/.exec(cc);
    return age !== null && Number(age[1]) > 0;
}
