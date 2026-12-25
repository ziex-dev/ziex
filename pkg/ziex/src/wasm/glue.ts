import type { WebHelpers } from "./js";

export type WebShims = (helpers: WebHelpers) => Record<string, Function>;

/** Set by the generated glue; `false` when a build has no browser bindings. */
export const loadedGlue = (): WebShims | false | undefined => (globalThis as { __zx_web?: WebShims | false }).__zx_web;

/** Loads `<wasm>.web.js`, written beside the wasm, which defines `globalThis.__zx_web`. */
export async function loadGlue(wasmUrl: string): Promise<WebShims | false | undefined> {
    const glue = new URL(wasmUrl, location.href);
    if (!glue.pathname.endsWith(".wasm")) return undefined;
    glue.pathname = glue.pathname.replace(/\.wasm$/, ".web.js");
    try {
        await import(/* @vite-ignore */ glue.href);
        return loadedGlue();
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
