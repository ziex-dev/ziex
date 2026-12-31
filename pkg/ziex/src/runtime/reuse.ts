import { newHttpState, toResponse, type HttpState } from "./http";
import { newWsState, type WsState } from "./ws";
import { defaultKV, instantiate, type Bindings, type ImportsFactory, type Instance, type InstantiateOptions } from "./instance";

const MAX_IDLE_INSTANCES = 4;
const MAX_REQUESTS_PER_INSTANCE = 1000;
const MAX_INSTANCE_MEMORY = 64 * 1024 * 1024;

type LiveBindings = Bindings & Required<Pick<Bindings, "kv" | "db" | "email" | "bucket">>;

export type ReusableInstance = Instance & {
    serve: () => Promise<unknown>;
    http: HttpState;
    ws: WsState;
    // Read live by the imports; swapped per request.
    bindings: LiveBindings;
    served: number;
};

export type ServeOptions = Bindings & {
    module: WebAssembly.Module;
    request: Request;
    body?: Uint8Array;
    imports?: ImportsFactory;
    broadcast?: WsState["broadcast"];
};

const reuseSupport = new WeakMap<WebAssembly.Module, boolean>();
const idleInstances = new WeakMap<WebAssembly.Module, ReusableInstance[]>();

export function supportsReuse(module: WebAssembly.Module): boolean {
    let supported = reuseSupport.get(module);
    if (supported === undefined) {
        supported = WebAssembly.Module.exports(module).some((e) => e.name === "__zx_serve");
        reuseSupport.set(module, supported);
    }
    return supported;
}

export async function serveReused(opts: ServeOptions): Promise<Response> {
    const inst = await borrow(opts);

    // A trapped instance is never pooled.
    const done = inst.serve().then(() => giveBack(opts.module, inst));
    return toResponse(inst.http, done);
}

/** An idle instance, or a new one, set up for `opts`. */
export async function borrow(opts: ServeOptions): Promise<ReusableInstance> {
    const reused = idleInstances.get(opts.module)?.pop();
    const inst = reused ?? await createReusable(opts);
    if (reused) inst.setRequest(opts.request, opts.body);
    Object.assign(inst.http, newHttpState());
    setBindings(inst.bindings, opts);
    inst.ws.broadcast = opts.broadcast;
    return inst;
}

export function giveBack(module: WebAssembly.Module, inst: ReusableInstance): void {
    let idle = idleInstances.get(module);
    if (!idle) idleInstances.set(module, (idle = []));
    inst.served++;
    if (isHealthy(inst) && idle.length < MAX_IDLE_INSTANCES) idle.push(inst);
}

export function isHealthy(inst: Pick<ReusableInstance, "served" | "memory">): boolean {
    return inst.served < MAX_REQUESTS_PER_INSTANCE &&
        inst.memory().buffer.byteLength <= MAX_INSTANCE_MEMORY;
}

export async function createReusable(opts: ServeOptions): Promise<ReusableInstance> {
    const http = newHttpState();
    const ws = newWsState();
    const bindings: LiveBindings = { kv: {}, db: {}, email: {}, bucket: {} };
    setBindings(bindings, opts);

    const inst = await park({
        module: opts.module,
        request: opts.request,
        body: opts.body,
        imports: opts.imports,
        bindings,
        http,
        ws,
    });
    return { ...inst, http, ws, bindings, served: 0 };
}

/** An initialized instance; each `serve` answers the request it has then. */
export async function park(opts: Omit<InstantiateOptions, "onPark">): Promise<Instance & Pick<ReusableInstance, "serve">> {
    let onPark!: () => void;
    const parked = new Promise<void>((resolve) => { onPark = resolve; });
    const inst = instantiate({ ...opts, onPark });

    const exited = inst.promising(inst.instance.exports._start as () => void)().then(() => {
        throw new Error("ziex: wasm exited before parking for reuse");
    });
    await Promise.race([parked, exited]);

    return { ...inst, serve: inst.promising(inst.instance.exports.__zx_serve as () => void) };
}

// In place: the instance's handlers hold on to these objects.
function setBindings(target: LiveBindings, { kv = defaultKV(), db = {}, email = {}, bucket = {}, env, assets }: Bindings): void {
    replaceEntries(target.kv, kv);
    replaceEntries(target.db, db);
    replaceEntries(target.email, email);
    replaceEntries(target.bucket, bucket);
    target.env = env;
    target.assets = assets;
}

function replaceEntries<T>(target: Record<string, T>, source: Record<string, T>): void {
    for (const key of Object.keys(target)) delete target[key];
    Object.assign(target, source);
}
