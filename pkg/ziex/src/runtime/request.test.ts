import assert from "node:assert/strict";
import { test } from "node:test";
import { createEnvHandlers } from "./env";
import { createRequestHandlers, type CurrentRequest } from "./request";

function guest() {
    const memory = new WebAssembly.Memory({ initial: 1 });
    let next = 16;
    const alloc = (size: number) => (next += size) - size;
    const read = (call: (out: number) => unknown) => {
        const len = call(0) as number;
        const ptr = new DataView(memory.buffer).getUint32(0, true);
        return new TextDecoder().decode(new Uint8Array(memory.buffer, ptr, len));
    };
    return { memory: () => memory, alloc, read };
}

test("req_head and req_body follow the current request", () => {
    const { memory, alloc, read } = guest();
    let current: CurrentRequest = {
        request: new Request("https://a.test/p%20q?x=1", { method: "POST", headers: { "X-Time": "a:b" } }),
        body: new TextEncoder().encode("hello"),
    };
    const { req_head, req_body } = createRequestHandlers(() => current, memory, [alloc]) as any;
    assert.equal(read(req_head), "POST\0/p%20q\0?x=1\0https://a.test/p%20q?x=1\0x-time\0a:b\0");
    assert.equal(read(req_body), "hello");

    current = { request: new Request("https://a.test/") };
    assert.equal(read(req_head), "GET\0/\0\0https://a.test/\0");
    assert.equal(read(req_body), "");
});

test("env_vars holds string bindings only", () => {
    const { memory, alloc, read } = guest();
    const { env_vars } = createEnvHandlers(() => ({ A: "1=2", KV: {}, B: "two\nlines" }), memory, [alloc]) as any;
    assert.equal(read(env_vars), "A=1=2\0B=two\nlines\0");
});
