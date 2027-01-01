type Win = Window & typeof globalThis;

/**
 * `Worker`, whose script finds the app's built files: a `worker.zig`'s wasm and bindings are
 * at paths that nothing serves, so a few lines ahead of it point them to their blob URLs.
 */
export function workerIn(win: Win, getAssets: () => Record<string, string>): typeof Worker {
    return new Proxy(win.Worker, {
        construct(Real, [script, options]: [string | URL, WorkerOptions?]) {
            const assets = getAssets();
            if (options?.type === "module" || Object.keys(assets).length === 0) return new Real(script, options);
            const source = `{
const assets = ${JSON.stringify(assets)}, origin = ${JSON.stringify(location.origin)};
const at = (raw) => { try { const url = new URL(raw, origin); return url.origin === origin && assets[url.pathname] || raw; } catch { return raw; } };
const real = self.fetch.bind(self);
self.fetch = (input, init) => real(input instanceof Request ? input : at(String(input)), init);
self.__zx_asset_url = at;
}
importScripts(${JSON.stringify(new URL(String(script), location.origin).href)});`;
            const url = URL.createObjectURL(new Blob([source], { type: "text/javascript" }));
            const worker = new Real(url, options);
            // Long after it has loaded.
            setTimeout(() => URL.revokeObjectURL(url), 60_000);
            return worker;
        },
    });
}
