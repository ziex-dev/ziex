// The playground's server side: the real wasm in `runtime/sandbox.ts`, and a preview's end of its channel.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";
import { open, serve } from "../../pkg/ziex/src/runtime/sandbox.ts";
import { CookieJar } from "../../pkg/ziex/src/runtime/sandbox/cookies.ts";
import type { FromApp, ToApp } from "../../pkg/ziex/src/runtime/sandbox/protocol.ts";
import type { Query } from "../../pkg/ziex/src/runtime/sandbox/sql.ts";
import { decodeArgs, encodeRows } from "../../pkg/ziex/src/runtime/wire.ts";

const skip = "Suspending" in WebAssembly ? false : "needs JSPI (node 26)";
const wasm = new WebAssembly.Module(readFileSync(fileURLToPath(new URL("../../zig-out/test/edge.wasm", import.meta.url))));

function sqlite(): Query {
    const db = new DatabaseSync(":memory:");
    db.exec("CREATE TABLE source AS SELECT 'sandbox' AS name");
    return (sql, args, reply) => {
        try {
            const statement = db.prepare(sql);
            const columns = statement.columns().map((c) => c.name);
            const rows = statement.all(...decodeArgs(args) as any[]).map((row) => Object.values(row));
            const [changed] = db.prepare("SELECT changes() AS c, last_insert_rowid() AS id").all() as { c: number; id: number }[];
            reply({ rows: encodeRows([[changed!.c, changed!.id], columns, ...rows]) });
        } catch (e) {
            reply({ error: (e as Error).message });
        }
    };
}

let previews = 0;
const channels: BroadcastChannel[] = [];
after(() => {
    for (const channel of channels) channel.close();
    // The sandbox keeps its own open, as the playground's worker does.
    setImmediate(() => process.exit());
});

function preview() {
    const name = `test-${++previews}`;
    // The same module and directory: every preview here is of one running app.
    open(wasm, "", "{}", name, sqlite());
    const channel = new BroadcastChannel(name);
    channels.push(channel);
    const received: FromApp[] = [];
    const waiting: (() => void)[] = [];
    channel.onmessage = (event) => {
        received.push((event as MessageEvent<FromApp>).data);
        for (const wake of waiting.splice(0)) wake();
    };
    const send = (message: ToApp) => channel.postMessage(message);
    const next = async <T extends FromApp["type"]>(type: T, id?: number): Promise<Extract<FromApp, { type: T }>> => {
        const deadline = Date.now() + 5000;
        for (;;) {
            const at = received.findIndex((m) => m.type === type && (id === undefined || (m as { id?: number }).id === id));
            if (at >= 0) return received.splice(at, 1)[0] as Extract<FromApp, { type: T }>;
            if (Date.now() > deadline) throw new Error(`no ${type} came, but ${JSON.stringify(received)}`);
            await new Promise<void>((resolve) => { waiting.push(resolve); setTimeout(resolve, 100); });
        }
    };
    const ask = async (id: number, data: string | Uint8Array) => {
        send({ type: "message", id, data });
        return (await next("message", id)).data;
    };
    const connect = async (id: number, path: string) => {
        send({ type: "connect", id, path, protocols: "" });
        await next("open", id);
        assert.equal((await next("message", id)).data, "open");
    };
    const fetch = async (id: number, method: string, path: string) => {
        send({ type: "fetch", id, method, path, headers: "", body: null });
        const { status } = await next("head", id);
        const { data } = await next("chunk", id);
        await next("end", id);
        return { status, text: new TextDecoder().decode(data) };
    };
    return { send, next, ask, connect, fetch, received };
}

const page = async (method: string, path: string) => {
    const served = await serve(method, `https://playground.local${path}`, "", new Uint8Array());
    return { ...served, text: new TextDecoder().decode(served.body) };
};

test("a socket opens, answers, and gets its upgrade data", { skip }, async () => {
    const app = preview();
    await app.connect(1, "/room/1?ticket=7");
    assert.equal(await app.ask(1, "data"), "7 twelve bytes");
    assert.match(String(await app.ask(1, new Uint8Array([0xff, 0]))), /^binary 2 /);
    assert.equal(await app.ask(1, "wait"), "waited true");
    const access = await app.next("access");
    assert.deepEqual([access.path, access.status], ["/room/1?ticket=7", 101]);
    app.send({ type: "reset" });
});

test("sockets share topics, and hear of broadcasts and each other's end", { skip }, async () => {
    const app = preview();
    await app.connect(11, "/room/2");
    await app.connect(12, "/room/2?ticket=5");
    await app.connect(13, "/room/other");
    app.send({ type: "message", id: 11, data: "publish" });
    assert.equal((await app.next("message", 12)).data, "published");
    assert.deepEqual(await app.fetch(14, "POST", "/room/2"), { status: 200, text: "2" });
    assert.equal((await app.next("message", 11)).data, "from a request");
    assert.equal((await app.next("message", 12)).data, "from a request");
    app.send({ type: "close", id: 12, code: 1000, reason: "bye" });
    assert.deepEqual(await app.next("close", 12), { type: "close", id: 12, code: 1000, reason: "bye", clean: true });
    assert.equal((await app.next("message", 11)).data, "5 left");
    assert.ok(!app.received.some((m) => m.type === "message"));
    app.send({ type: "message", id: 11, data: "close" });
    assert.equal((await app.next("close", 11)).clean, true);
    app.send({ type: "reset" });
});

test("a socket route opened as a page says so", { skip }, async () => {
    const app = preview();
    const served = await serve("GET", "https://playground.local/room/1", "", new Uint8Array());
    assert.equal(served.status, 400);
    assert.equal(served.error, undefined);
    assert.equal(new TextDecoder().decode(served.body), "Invalid WebSocket handshake");
    app.send({ type: "fetch", id: 20, method: "GET", path: "/room/1", headers: "", body: null });
    assert.equal((await app.next("head", 20)).status, 400);
});

test("a refused upgrade closes the socket", { skip }, async () => {
    const app = preview();
    app.send({ type: "connect", id: 21, path: "/room/1?refuse=1", protocols: "" });
    const { code, clean } = await app.next("close", 21);
    assert.deepEqual([code, clean], [1006, false]);
    assert.equal((await app.next("access")).status, 403);
});

test("a trap is reported, and the socket goes on", { skip }, async () => {
    const app = preview();
    await app.connect(31, "/room/3");
    app.send({ type: "message", id: 31, data: "trap" });
    const log = await app.next("log");
    assert.match(log.text, /socket handler crashed/);
    assert.ok(log.failed);
    assert.equal(await app.ask(31, "count"), "1");
    app.send({ type: "reset" });
});

test("pages read the database, and jobs run on their own", { skip }, async () => {
    const app = preview();
    assert.equal((await page("GET", "/room/1?db=1")).text, "sandbox");
    assert.equal((await page("POST", "/jobs")).text, "sent");
    for (let i = 0; ; i++) {
        // The job creates the table.
        const { status, text } = await app.fetch(40 + i, "GET", "/jobs");
        if (status === 200 && text) {
            assert.match(text, /^[\w-]+#1 18446744073709551615 tea ☕ fragile \d$/);
            break;
        }
        assert.ok(i < 50, "the job never ran");
        await new Promise((resolve) => setTimeout(resolve, 20));
    }
});

test("a fetch gets a stream's chunks as they are written", { skip }, async () => {
    const app = preview();
    app.send({ type: "fetch", id: 101, method: "GET", path: "/stream?n=3", headers: "", body: null });
    assert.match((await app.next("head", 101)).headers, /content-type: text\/event-stream/i);
    const chunks: string[] = [];
    for (let i = 0; i < 3; i++) chunks.push(new TextDecoder().decode((await app.next("chunk", 101)).data));
    assert.deepEqual(chunks, ["data: 0\n\n", "data: 1\n\n", "data: 2\n\n"]);
    await app.next("end", 101);
});

test("an endless stream shows what came, and holds up nothing else", { skip }, async () => {
    const app = preview();
    app.send({ type: "fetch", id: 111, method: "GET", path: "/stream", headers: "", body: null });
    await app.next("chunk", 111);
    assert.equal((await app.fetch(112, "GET", "/room/1?db=1")).text, "sandbox");
    await app.connect(113, "/room/4");
    app.send({ type: "abort", id: 111 });
    const served = await page("GET", "/stream");
    assert.equal(served.error, undefined);
    assert.match(served.text, /^data: 0\n\ndata: 1\n\n/);
    assert.equal(await app.ask(113, "data"), "0 twelve bytes");
});

test("cookies come back on the paths they are for", () => {
    const jar = new CookieJar();
    const set = (...lines: string[]) => jar.store(new Headers(lines.map((line) => ["set-cookie", line])));
    set("user=Ann; Path=/; HttpOnly", "admin=1; Path=/admin", "token=a=b");
    assert.equal(jar.header("/"), "user=Ann; token=a=b");
    assert.equal(jar.header("/admin/users"), "user=Ann; admin=1; token=a=b");
    assert.equal(jar.header("/administrator"), "user=Ann; token=a=b");
    set("user=; Path=/; Max-Age=0", "token=c");
    assert.equal(jar.header("/"), "token=c");
});
