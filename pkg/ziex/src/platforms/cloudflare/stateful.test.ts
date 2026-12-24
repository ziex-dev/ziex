import assert from "node:assert/strict";
import { test } from "node:test";
import { broadcastFrom, createStatefulFetch, EventKind, type Guest, type StatefulFetchOptions } from "./stateful";
import type { WsState } from "../../runtime/ws";

function namespace(reached: number) {
    const asked: string[] = [];
    return {
        asked,
        sticky: {
            idFromName: (name: string) => { asked.push(name); return name; },
            get: () => ({ fetch: async () => new Response(String(reached)) }),
        },
    };
}

const data = new TextEncoder().encode("hi");

test("broadcast to the object's own path stays in the object", async () => {
    const { asked, sticky } = namespace(5);
    const broadcast = broadcastFrom("/room/1", () => 2, sticky);
    assert.equal(await broadcast("/room/1", "t", data), 2);
    assert.deepEqual(asked, []);
});

test("broadcast to another path goes to the object holding it", async () => {
    const { asked, sticky } = namespace(5);
    const broadcast = broadcastFrom("/room/1", () => assert.fail("sent here"), sticky);
    assert.equal(await broadcast("/room/2", "t", data), 5);
    assert.deepEqual(asked, ["/room/2"]);
});

// The Workers runtime's, which Node lacks.
(globalThis as any).WebSocketRequestResponsePair = class {
    request: string;
    response: string;
    constructor(request: string, response: string) { this.request = request; this.response = response; }
};

class FakeSocket {
    sent: unknown[] = [];
    closed: number | undefined;
    attachment: unknown = null;
    send(data: unknown) { this.sent.push(data); }
    close(code: number) { this.closed = code; }
    serializeAttachment(value: unknown) {
        if (JSON.stringify(value)?.length > 16384) throw new Error("too big");
        this.attachment = structuredClone(value);
    }
    deserializeAttachment() { return structuredClone(this.attachment); }
}

type Event = { kind: number; id: number; path: string; data: Uint8Array; text: string; ws: Partial<WsState> };

function setup(onEvent: (e: Event) => unknown, options: StatefulFetchOptions = {}) {
    const state = {
        sockets: [] as FakeSocket[],
        auto: undefined as unknown,
        acceptWebSocket(s: FakeSocket) { this.sockets.push(s); },
        getWebSockets() { return this.sockets; },
        setWebSocketAutoResponse(pair: unknown) { this.auto = pair; },
        waitUntil() {},
    };
    let boots = 0;
    const Live = createStatefulFetch(null as unknown as WebAssembly.Module, {
        ...options,
        boot: async (_request, _env, ws): Promise<Guest> => {
            boots++;
            return {
                upgrade: async (request) => ({
                    accepted: request.url.includes("no") ? null : new Uint8Array([7]),
                    response: async () => new Response("refused", { status: 403 }),
                }),
                event: async (kind, id, path, data, message) => onEvent({ kind, id, path, data, text: new TextDecoder().decode(message), ws }),
                memoryBytes: () => 0,
            };
        },
    });
    return { state, Live, boots: () => boots };
}

// Node's Response refuses 101, so sockets are added the way hibernation brings them back.
function socket(topics: string[] = [], publishToSelf = false) {
    const s = new FakeSocket();
    s.serializeAttachment({ path: "/room/1", data: new Uint8Array([7]), topics, publishToSelf });
    return s;
}
const ws = (s: FakeSocket) => s as unknown as WebSocket;
const tick = () => new Promise((r) => setTimeout(r, 5));

test("a socket's events run in order, different sockets' interleave, on one instance", async () => {
    const log: string[] = [];
    let release!: () => void;
    const gate = new Promise<void>((r) => { release = r; });
    const { state, Live, boots } = setup(async (e) => {
        log.push(e.text);
        if (e.text === "a1") await gate;
    });
    const a = socket(), b = socket();
    state.sockets.push(a, b);
    const object = new Live(state, {});
    const all = [object.webSocketMessage(ws(a), "a1"), object.webSocketMessage(ws(a), "a2"), object.webSocketMessage(ws(b), "b1")];
    await tick();
    assert.deepEqual(log, ["a1", "b1"]);
    release();
    await Promise.all(all);
    assert.deepEqual(log, ["a1", "b1", "a2"]);
    assert.equal(boots(), 1);
});

test("a woken object has its sockets' path, upgrade data and topics", async () => {
    const events: Event[] = [];
    const { state, Live, boots } = setup((e) => { events.push(e); });
    const a = socket(["t"]), b = socket();
    state.sockets.push(a, b);
    const object = new Live(state, {});
    assert.equal(object.fanOut("t", data, null), 1);
    assert.equal(boots(), 0, "a broadcast doesn't start the guest");
    await object.webSocketMessage(ws(b), "hi");
    assert.equal(events[0]!.path, "/room/1");
    assert.deepEqual([...events[0]!.data], [7]);
});

test("subscriptions are kept for the next wake, and refused when they don't fit", async () => {
    const error = console.error;
    console.error = () => {};
    const { state, Live } = setup((e) => {
        e.ws.select!(e.id);
        for (let i = 0; i < 100; i++) e.ws.subscribe!(`${i}`.padEnd(256, "x"));
    });
    const a = socket();
    state.sockets.push(a);
    const object = new Live(state, {});
    await object.webSocketMessage(ws(a), "go");
    console.error = error;
    const kept = (a.attachment as { topics: string[] }).topics.length;
    assert.ok(kept > 0 && kept < 100);
    assert.equal([...object.connections.values()][0]!.topics.size, kept);
});

test("publish skips the sender, and nobody hears a closed socket", async () => {
    const { state, Live } = setup((e) => { e.ws.select!(e.id); e.ws.publish!("t", data); });
    const a = socket(["t"]), b = socket(["t"]);
    state.sockets.push(a, b);
    const object = new Live(state, {});
    await object.webSocketMessage(ws(a), "x");
    assert.deepEqual([a.sent, b.sent], [[], ["hi"]]);
    await object.webSocketClose(ws(b), 1006, "");
    assert.equal(b.closed, 1000);
    assert.deepEqual([a.sent, b.sent], [["hi"], ["hi"]]);
    await object.webSocketError(ws(b));
    assert.deepEqual(a.sent, ["hi"], "closed once");
});

test("a failed event replaces the instance", async () => {
    const error = console.error;
    console.error = () => {};
    const { state, Live, boots } = setup((e) => { if (e.text === "trap") throw new Error("unreachable"); });
    const a = socket();
    state.sockets.push(a);
    const object = new Live(state, {});
    await object.webSocketMessage(ws(a), "trap");
    await object.webSocketMessage(ws(a), "ok");
    console.error = error;
    assert.equal(boots(), 2);
});

test("many waiting events are held to a limit, and all run", async () => {
    let running = 0, most = 0, ran = 0;
    const { state, Live } = setup(async () => {
        most = Math.max(most, ++running);
        await tick();
        running--;
        ran++;
    });
    for (let i = 0; i < 50; i++) state.sockets.push(socket());
    const object = new Live(state, {});
    await Promise.all(state.sockets.map((s) => object.webSocketMessage(ws(s), "x")));
    assert.deepEqual([most, ran, object.running], [16, 50, 0]);
});

test("a refused upgrade is answered by the route", async () => {
    const { state, Live } = setup(() => {});
    const res = await new Live(state, {}).fetch(new Request("https://x/room/no", { headers: { upgrade: "websocket" } }));
    assert.equal(res.status, 403);
    assert.equal(EventKind.close, 3);
});

test("a hibernating object has the platform answer pings", () => {
    const { state, Live } = setup(() => {});
    new Live(state, {});
    assert.deepEqual({ ...(state.auto as object) }, { request: "zx:ping", response: "zx:pong" });
    const awake = setup(() => {}, { hibernate: false });
    new awake.Live(awake.state, {});
    assert.equal(awake.state.auto, undefined, "the guest answers");
});
