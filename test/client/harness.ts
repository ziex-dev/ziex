// Runs test/client/fixture's islands in node: happy-dom holds the page and the client wasm
// runs on the real browser runtime (`pkg/ziex/src/wasm`). No app or server is built: a
// test writes the page's markup, islands as `<!--$id-->…<!--/$id-->` (see fixture/app.zig).
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { GlobalRegistrator } from "@happy-dom/global-registrator";

/** Built by `zig build client-fixture` (setup.ts runs it). */
export const wasmPath = fileURLToPath(new URL("../../zig-out/test/client.wasm", import.meta.url));
const wasmUrl = "http://fixture.test/client.wasm";

// Node's own: `WebAssembly.compileStreaming` takes only its Response.
const native = { fetch: globalThis.fetch, Request, Response, Headers };

GlobalRegistrator.register({
    url: "http://fixture.test/",
    settings: { disableJavaScriptFileLoading: true, disableJavaScriptEvaluation: true, disableCSSFileLoading: true },
});
Object.assign(globalThis, native, {
    fetch: (input: RequestInfo | URL, init?: RequestInit) =>
        String(input) === wasmUrl
            ? Promise.resolve(new native.Response(readFileSync(wasmPath), { headers: { "content-type": "application/wasm" } }))
            : native.fetch(input, init),
    // The fixture uses no browser bindings, so there's no `.web.js` glue to load.
    __zx_web: false,
});

const { init, wasm } = await import("../../pkg/ziex/src/wasm/index.ts");

/** A hydrated page. */
export type Page = {
    document: Document;
    /** Wasm memory size in 64 KiB pages. */
    pages(): number;
    $(selector: string): HTMLElement;
    text(selector: string): string;
    click(selector: string, times?: number): void;
    /** Runs pending microtasks and timers. */
    settle(): Promise<void>;
};

/** An island's markers around `content` (what the server would have rendered, or nothing). */
export function island(id: string, content = ""): string {
    return `<!--$${id}-->${content}<!--/$${id}-->`;
}

/** Loads `body` as the page and hydrates its islands; `beforeHydrate` sees the DOM first. */
export async function mount(body: string, beforeHydrate?: (doc: Document) => void): Promise<Page> {
    document.open();
    document.write(`<!DOCTYPE html><html><head></head><body>${body}</body></html>`);
    document.close();
    beforeHydrate?.(document);
    await init({ url: wasmUrl });

    const $ = (selector: string) => {
        const el = document.querySelector<HTMLElement>(selector);
        if (!el) throw new Error(`no element matches ${selector}`);
        return el;
    };
    const page: Page = {
        document,
        pages: () => wasm.memory!.buffer.byteLength >>> 16,
        $,
        text: (selector) => $(selector).textContent ?? "",
        click(selector, times = 1) {
            const el = $(selector);
            for (let i = 0; i < times; i++) el.click();
        },
        settle: () => new Promise((resolve) => setTimeout(resolve, 0)),
    };
    await page.settle();
    return page;
}

/** Milliseconds `f` takes, best of `runs` (each after one warm-up run). */
export async function time(runs: number, setup: () => void | Promise<void>, f: () => void | Promise<void>): Promise<number> {
    let best = Infinity;
    for (let i = 0; i <= runs; i++) {
        await setup();
        const start = performance.now();
        await f();
        const ms = performance.now() - start;
        if (i > 0) best = Math.min(best, ms);
    }
    return best;
}

/** Prints a timing line like `test/util.zig`'s `perf` ("a > b > c"). */
export function perf(line: string): void {
    process.stderr.write(`\x1b[33m⏲\x1b[0m ${line.replaceAll(" > ", " \x1b[90m>\x1b[0m ")}\n`);
}
