import assert from "node:assert/strict";
import { test } from "node:test";
import { loadDevModule } from "./glue.ts";

const empty = new Uint8Array([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0]);
const ok = () => new Response(empty, { headers: { "content-type": "application/wasm" } });
const down = () => new Response("<html>", { status: 503, headers: { "content-type": "text/html" } });

function serve(...replies: (() => Response)[]) {
    let calls = 0;
    globalThis.fetch = async () => replies[Math.min(calls++, replies.length - 1)]();
    return () => calls;
}

test("the client wasm loads without a reload", async () => {
    const calls = serve(ok);
    const module = await loadDevModule("app.wasm", { reload: () => assert.fail("reloaded") });
    assert.ok(module instanceof WebAssembly.Module);
    assert.equal(calls(), 1);
});

test("a page whose wasm was cut off reloads once the app is back", async () => {
    const cut = () => { throw new TypeError("Failed to fetch"); };
    const calls = serve(cut, down, ok);
    await new Promise<void>((resolve) => void loadDevModule("app.wasm", { reload: resolve, delay: 1 }));
    assert.equal(calls(), 3);
});

test("wasm that never loads fails with the first error", async () => {
    serve(down);
    await assert.rejects(
        loadDevModule("app.wasm", { reload: () => assert.fail("reloaded"), attempts: 2, delay: 1 }),
        WebAssembly.CompileError,
    );
});
