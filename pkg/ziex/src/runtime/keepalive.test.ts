import { test, mock } from "node:test";
import assert from "node:assert/strict";
import { keepAlive } from "./keepalive";

function setup() {
    mock.timers.reset();
    mock.timers.enable({ apis: ["setTimeout"] });
    const sent: string[] = [];
    let dead = 0;
    const alive = keepAlive({ send: (data) => { sent.push(data); } }, "ping", "pong", () => { dead++; });
    return { sent, alive, dead: () => dead, pass: (seconds: number) => mock.timers.tick(seconds * 1000) };
}

test("sends the request only after a quiet while", () => {
    const { sent, alive, dead, pass } = setup();
    pass(44);
    assert.equal(alive.received("hello"), false);
    pass(44);
    assert.deepEqual(sent, []);
    pass(1);
    assert.deepEqual(sent, ["ping"]);
    assert.equal(alive.received("pong"), true, "hidden from the app");
    pass(45);
    assert.equal(sent.length, 2);
    alive.received("a message will do");
    pass(44);
    assert.equal(dead(), 0);
    alive.stop();
});

test("a server that doesn't answer is dead, once", () => {
    const { sent, dead, pass } = setup();
    pass(45);
    pass(14);
    assert.equal(dead(), 0);
    pass(1);
    assert.equal(dead(), 1);
    pass(300);
    assert.deepEqual([sent.length, dead()], [1, 1]);
});

test("stops with the socket", () => {
    const { sent, alive, dead, pass } = setup();
    alive.stop();
    pass(600);
    assert.deepEqual([sent.length, dead()], [0, 0]);
});
