import assert from "node:assert/strict";
import { test } from "node:test";
import { crc32 } from "node:zlib";
import { deploy, skip } from "./harness.ts";

test("a room's sockets share one instance and its variables", { skip }, async () => {
    const app = deploy();
    const [a, b] = [await app.connect("/room/1"), await app.connect("/room/1")];
    assert.equal(await a.ask("count"), "1");
    assert.equal(await b.ask("count"), "2");
    const elsewhere = await app.connect("/room/2");
    assert.equal(await elsewhere.ask("count"), "1");
    assert.equal(app.instances(), 2, "one per room");
});

test("each socket has its own upgrade data", { skip }, async () => {
    const app = deploy();
    const [a, b] = await Promise.all([app.connect("/room/1?ticket=7"), app.connect("/room/1?ticket=4000000000")]);
    assert.equal(await a.ask("data"), "7 twelve bytes");
    assert.equal(await b.ask("data"), "4000000000 twelve bytes");
});

test("a waiting handler holds up its own socket only", { skip }, async () => {
    const app = deploy();
    const [a, b] = [await app.connect("/room/1?ticket=40"), await app.connect("/room/1")];
    a.send("wait");
    a.send("count");
    assert.equal(await b.ask("count"), "1", "ran meanwhile");
    assert.deepEqual(a.received, []);
    assert.equal(await a.next(), "waited true");
    assert.equal(await a.next(), "2");
});

test("handlers waiting at once keep their own stacks", { skip }, async () => {
    const app = deploy();
    const [long, short, late] = [await app.connect("/room/1?ticket=120"), await app.connect("/room/1?ticket=10"), await app.connect("/room/1?ticket=11")];
    // On one stack, `late` would be put where `long` still waits: right below `short`.
    short.send("wait");
    long.send("wait");
    assert.equal(await short.next(), "waited true");
    short.send("wait");
    late.send("wait");
    assert.deepEqual([await short.next(), await late.next()], ["waited true", "waited true"]);
    assert.deepEqual(long.received, [], "still waiting");
    assert.equal(await long.next(), "waited true");
});

test("a mutex held across a wait keeps other sockets out", { skip }, async () => {
    const app = deploy();
    const sockets = [];
    for (let i = 0; i < 40; i++) sockets.push(await app.connect("/room/1"));
    const answers = await Promise.all(sockets.map((s) => s.ask("locked")));
    assert.deepEqual(new Set(answers), new Set(["overlaps 0"]));
    assert.equal(app.instances(), 1);
});

test("messages arrive whole, as text or binary", { skip }, async () => {
    const app = deploy();
    const a = await app.connect("/room/1");
    const described = (kind: string, bytes: Uint8Array) => `${kind} ${bytes.length} ${crc32(bytes).toString(16)}`;
    const text = "héllo ".repeat(40_000);
    assert.equal(await a.ask(text), described("text", new TextEncoder().encode(text)));
    const binary = Uint8Array.from({ length: 300_000 }, (_, i) => i * 31);
    assert.equal(await a.ask(binary), described("binary", binary));
    assert.equal(await a.ask(""), described("text", new Uint8Array()));
});

test("a failing SocketOpen closes the socket", { skip }, async () => {
    const app = deploy();
    const { webSocket } = await app.upgrade("/room/1?ticket=13");
    const other = await app.connect("/room/1");
    assert.equal(webSocket!.closed, 1011);
    assert.equal(await other.ask("count"), "1", "the room keeps working");
    assert.equal(app.instances(), 1);
});

test("publish reaches the room but not the sender or other rooms", { skip }, async () => {
    const app = deploy();
    const [a, b, c] = [await app.connect("/room/1?ticket=5"), await app.connect("/room/1"), await app.connect("/room/2")];
    a.send("publish");
    assert.equal(await b.next(), "published");
    assert.equal(await a.ask("count"), "1");
    assert.equal(await c.ask("count"), "1");
    a.hangUp();
    assert.equal(await b.next(), "5 left", "the close handler ran, with its data");
});

test("a request broadcasts to a room's sockets", { skip }, async () => {
    const app = deploy();
    const [a, b] = [await app.connect("/room/1"), await app.connect("/room/2")];
    assert.equal(await (await app.fetch("/room/1", { method: "POST" })).text(), "1");
    assert.equal(await a.next(), "from a request");
    assert.equal(await b.ask("count"), "1");
});

test("the route can refuse, and the server can close", { skip }, async () => {
    const app = deploy();
    const refused = await app.upgrade("/room/1?refuse=1");
    assert.deepEqual([refused.status, await refused.text(), refused.webSocket], [403, "not you", undefined]);
    const a = await app.connect("/room/1");
    a.send("close");
    a.send("count");
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(a.closed, 1000);
});

test("a ping is answered without the handler", { skip }, async () => {
    const app = deploy();
    const a = await app.connect("/room/1");
    assert.equal(await a.ask("zx:ping"), "zx:pong");
});

test("a trap costs the variables, not the sockets", { skip }, async (t) => {
    t.mock.method(console, "error", () => {});
    const app = deploy();
    const [a, b] = [await app.connect("/room/1?ticket=1"), await app.connect("/room/1?ticket=2")];
    assert.equal(await a.ask("count"), "1");
    a.send("trap");
    assert.equal(await a.ask("data"), "1 twelve bytes");
    assert.equal(await b.ask("count"), "1");
    assert.equal(app.instances(), 2);
});

test("a rebuilt object has its sockets, their data and topics, but new variables", { skip }, async () => {
    const app = deploy();
    const [a, b] = [await app.connect("/room/1?ticket=9"), await app.connect("/room/1")];
    assert.equal(await a.ask("count"), "1");
    app.evict("/room/1");
    b.send("publish");
    assert.equal(await a.next(), "published");
    assert.equal(await a.ask("data"), "9 twelve bytes");
    assert.equal(await a.ask("count"), "1");
});

test("each room has its own database, which outlives the instance", { skip }, async () => {
    const app = deploy();
    const [a, b] = [await app.connect("/room/1"), await app.connect("/room/2")];
    assert.equal(await a.ask("store"), "1 1 1 twelve bytes");
    assert.equal(await a.ask("store"), "2 1 1 twelve bytes");
    assert.equal(await b.ask("store"), "1 1 1 twelve bytes");
    app.evict("/room/1");
    assert.equal(await a.ask("store"), "3 1 1 twelve bytes");
});

test("a failed batch stores nothing", { skip }, async () => {
    const app = deploy();
    const a = await app.connect("/room/1");
    assert.equal(await a.ask("store"), "1 1 1 twelve bytes");
    assert.equal(await a.ask("rollback"), "QueryFailed 1");
});

test("databases open by their binding's name, and nothing else does", { skip }, async () => {
    const app = deploy();
    const open = async (name: string) => (await app.fetch(`/room/1?open=binding://${name}`)).text();
    assert.equal(await open("DB"), "opened");
    assert.equal(await open("REPORTS"), "opened");
    assert.equal(await open("default"), "OpenFailed");
    assert.equal(await open("SECRET"), "OpenFailed");
    assert.equal(await open("CHAT_ROOM"), "OpenFailed", "a request runs outside the object");
});

test("DATABASE_URL picks zx.db", { skip }, async (t) => {
    const logged = t.mock.method(console, "warn", () => {});
    const source = async (vars: { DATABASE_URL?: string }) => (await deploy(vars).fetch("/room/1?db")).text();
    assert.equal(await source({ DATABASE_URL: "binding://DB" }), "DB");
    assert.equal(await source({ DATABASE_URL: "binding://REPORTS" }), "REPORTS");
    assert.equal(logged.mock.callCount(), 0);
    assert.equal(await source({}), "Closed");
    assert.match(String(logged.mock.calls[0]!.arguments[0]), /DATABASE_URL is not set/);
});
