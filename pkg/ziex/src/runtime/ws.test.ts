import assert from "node:assert/strict";
import { test } from "node:test";
import { BROADCAST_HEADER, createWsHandlers, newWsState, stickyBroadcast } from "./ws";

// Guest memory holding `path`, `topic` and `data` back to back.
function guest(path: string, topic: string, data: string) {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const bytes = new Uint8Array(memory.buffer);
    const enc = new TextEncoder();
    let at = 16;
    const put = (s: string) => {
        const b = enc.encode(s);
        bytes.set(b, at);
        const slot = [at, b.length] as const;
        at += b.length;
        return slot;
    };
    return { memory, args: [...put(path), ...put(topic), ...put(data)] as [number, number, number, number, number, number] };
}

test("ws_broadcast reads its arguments and delegates", async () => {
    const { memory, args } = guest("/api/live", "d:1", "{\"t\":\"rows\"}");
    const ws = newWsState();
    const seen: unknown[] = [];
    ws.broadcast = async (path, topic, data) => {
        seen.push(path, topic, new TextDecoder().decode(data));
        return 3;
    };
    const handlers = createWsHandlers(() => memory, ws);
    assert.equal(await handlers.ws_broadcast!(...args, 0), 3);
    assert.deepEqual(seen, ["/api/live", "d:1", "{\"t\":\"rows\"}"]);
});

test("ws_broadcast without a broadcaster reaches nobody", () => {
    const { memory, args } = guest("/x", "t", "m");
    const handlers = createWsHandlers(() => memory, newWsState());
    assert.equal(handlers.ws_broadcast!(...args, 0), 0);
});

test("stickyBroadcast posts to the handler named by the path", async () => {
    const asked: { name?: string; request?: Request } = {};
    const sticky = {
        idFromName: (name: string) => {
            asked.name = name;
            return name;
        },
        get: (_id: unknown) => ({
            fetch: async (request: Request) => {
                asked.request = request;
                return new Response("2");
            },
        }),
    };
    const sent = await stickyBroadcast(sticky)("/api/live", "d:a b", new TextEncoder().encode("hi"));
    assert.equal(sent, 2);
    assert.equal(asked.name, "/api/live");
    assert.equal(asked.request!.method, "POST");
    assert.equal(decodeURIComponent(asked.request!.headers.get(BROADCAST_HEADER)!), "d:a b");
    assert.equal(await asked.request!.text(), "hi");
});

test("stickyBroadcast reports 0 when the handler fails", async () => {
    const sticky = {
        idFromName: (name: string) => name,
        get: () => ({ fetch: async () => { throw new Error("down"); } }),
    };
    const original = console.error;
    console.error = () => {};
    try {
        assert.equal(await stickyBroadcast(sticky)("/p", "t", new Uint8Array()), 0);
    } finally {
        console.error = original;
    }
});
