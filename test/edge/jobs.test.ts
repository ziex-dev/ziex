import assert from "node:assert/strict";
import { test } from "node:test";
import { deploy, skip } from "./harness.ts";

const post = (app: ReturnType<typeof deploy>, query = "") =>
    app.fetch(`/jobs${query}`, { method: "POST" }).then((r) => r.text());

test("a job goes to the queue and runs from a batch", { skip }, async () => {
    const app = deploy();
    assert.equal(await post(app), "sent");
    assert.equal(await post(app, "?delay=90"), "sent");
    assert.deepEqual(app.sent.map((m) => m.options), [{ contentType: "text" }, { contentType: "text", delaySeconds: 90 }]);

    assert.deepEqual(await app.consume([app.sent[0].body], 2), ["done"]);
    assert.match(await (await app.fetch("/jobs")).text(), /^m0#2 18446744073709551615 tea ☕ fragile \d$/);
});

test("a batch's jobs run at the same time", { skip }, async () => {
    const app = deploy();
    await post(app);
    const outcomes = await app.consume(Array(25).fill(app.sent[0].body));
    assert.deepEqual(new Set(outcomes), new Set(["done"]));
    assert.equal(outcomes.length, 25);
    const lines = (await (await app.fetch("/jobs")).text()).split("\n");
    assert.equal(lines.length, 25);
    assert.ok(lines.some((line) => line.endsWith(" 10")), lines.join("\n"));
});

test("a failed job is tried again later, and later still", { skip }, async () => {
    const app = deploy();
    await post(app, "?job=fails");
    assert.deepEqual(await app.consume([app.sent[0].body]), ["again in 30"]);
    assert.deepEqual(await app.consume([app.sent[0].body], 3), ["again in 120"]);
});

test("a trap or a foreign message leaves the other jobs alone", { skip }, async () => {
    const app = deploy();
    await post(app);
    await post(app, "?job=traps");
    const [ship, traps] = app.sent.map((m) => m.body);
    assert.deepEqual(await app.consume([traps, "hello", { some: "json" }]), ["again in 0", "again in 10", "again in 10"]);
    assert.deepEqual(await app.consume([ship]), ["done"]);
});

test("without its binding, sending is unavailable", { skip }, async (t) => {
    assert.equal(await post(deploy({ DATABASE_URL: "binding://DB", QUEUE_URL: "binding://GONE" })), "Unavailable");
    const logged = t.mock.method(console, "warn", () => {});
    assert.equal(await post(deploy({ DATABASE_URL: "binding://DB", QUEUE_URL: null })), "Unavailable");
    assert.match(logged.mock.calls.map((call) => String(call.arguments[0])).join(), /QUEUE_URL is not set/);
    assert.equal(await post(deploy(), "?delay=90000"), "DelayTooLong");
});
