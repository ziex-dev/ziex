import type { WebHelpers } from "./js";

export type WebShims = (helpers: WebHelpers) => Record<string, Function>;

/** Declared around this script when the build prepended the glue; `false` without browser bindings. */
declare const __zx_web: WebShims | false | undefined;

export const loadedGlue = () => (typeof __zx_web === "undefined" ? undefined : __zx_web);

// Set by a host that has the app's assets at other URLs (the playground).
const assetUrl = (url: string): string =>
    (globalThis as { __zx_asset_url?: (url: string) => string }).__zx_asset_url?.(url) ?? url;

/** Loads `<wasm>.web.js`, written beside the wasm, which exports the glue. */
export async function loadGlue(wasmUrl: string): Promise<WebShims | false | undefined> {
    const glue = new URL(wasmUrl, location.href);
    if (!glue.pathname.endsWith(".wasm")) return undefined;
    glue.pathname = glue.pathname.replace(/\.wasm$/, ".web.js");
    try {
        return (await import(/* @vite-ignore */ assetUrl(glue.href))).default;
    } catch (error) {
        console.error(`ziex: failed to load browser bindings from ${glue.href}`, error);
    }
}

export const webImportsOf = (module: WebAssembly.Module) =>
    WebAssembly.Module.imports(module).filter((imp) => imp.module === "__zx_web");

/** `module`'s `__zx_web` imports; ones the glue lacks throw `missing(name)` when called. */
export function createWebImports(
    module: WebAssembly.Module,
    glue: WebShims | false | undefined,
    helpers: WebHelpers,
    missing: (name: string) => string,
): Record<string, Function> {
    const shims = glue ? glue(helpers) : {};
    for (const { name } of webImportsOf(module)) {
        if (name in shims) continue;
        const message = missing(name);
        shims[name] = () => {
            throw new Error(message);
        };
    }
    return shims;
}

/** Streaming needs `application/wasm`, which some hosts (e.g. Safari extension pages) don't send. */
export async function compileResponse(response: Response): Promise<WebAssembly.Module> {
    return response.headers.get("content-type")?.startsWith("application/wasm")
        ? WebAssembly.compileStreaming(response)
        : WebAssembly.compile(await response.arrayBuffer());
}

const loadModule = async (url: string) => compileResponse(await fetch(url));

/**
 * Dev only: a rebuild restarts the app, which cuts off a download in progress. The page can't
 * hear about the rebuild without its wasm, so it reloads itself once the app is back.
 */
export async function loadDevModule(
    url: string,
    { reload = () => location.reload(), attempts = 40, delay = 250 } = {},
): Promise<WebAssembly.Module> {
    try {
        return await loadModule(url);
    } catch (error) {
        for (let i = 0; i < attempts; i++) {
            await new Promise((resolve) => setTimeout(resolve, delay));
            if (!await loadModule(url).catch(() => null)) continue;
            reload();
            return new Promise(() => {});
        }
        throw error;
    }
}
