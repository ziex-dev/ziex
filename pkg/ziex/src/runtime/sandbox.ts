import { App, Data, type Served } from "./sandbox/app";
import type { Query } from "./sandbox/sql";
import type { ToApp } from "./sandbox/protocol";

// Serves an app's server wasm inside a browser Worker, as the edge does, for the playground.
// Loaded with `importScripts`; the worker's wasm calls `globalThis.__zx_sandbox`. The preview's
// own requests and sockets come over a BroadcastChannel, past the worker's queue of calls.

const stores = new Map<string, Data>();
let app: App | null = null;
let channel: BroadcastChannel | null = null;

/**
 * Makes `module` the app that runs. `dir` is the project's data directory under the worker's
 * file system root (OPFS `zx/`), `vars` its environment as a JSON object, and `name` the
 * channel its preview listens on. `query` runs the statements of `dir`'s database.
 */
export function open(module: WebAssembly.Module, dir: string, vars: string, name: string, query: Query): void {
    let data = stores.get(dir);
    if (!data) stores.set(dir, (data = new Data(dir, query)));
    if (channel?.name !== name) {
        channel?.close();
        channel = new BroadcastChannel(name);
        channel.onmessage = ({ data }: MessageEvent<ToApp>) => app?.receive(data);
    }
    if (app?.module === module && app.data === data) return;
    app?.dispose();
    app = new App(module, data, JSON.parse(vars), (message) => channel?.postMessage(message));
}

/** A Promise with JSPI; without, the request runs synchronously. */
export function serve(method: string, url: string, headers: string, body: Uint8Array): Served | Promise<Served> {
    if (!app) throw new Error("no app is open");
    return app.serve(method, url, headers, body);
}

(globalThis as { __zx_sandbox?: unknown }).__zx_sandbox = { open, serve };
