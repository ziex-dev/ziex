import { test, mock } from "node:test";
import assert from "node:assert/strict";
import { keepAlive, ownServer, PING, PONG } from "./keepalive";

function setup() {
    mock.timers.reset();
    mock.timers.enable({ apis: ["setTimeout", "setInterval"] });
    const sent: string[] = [];
    let dead = 0;
    const alive = keepAlive({ url: "", protocol: "", send: (data) => { sent.push(data); } }, () => { dead++; });
    return { sent, alive, dead: () => dead, pass: (seconds: number) => mock.timers.tick(seconds * 1000) };
}

test("pings at once, then only after a quiet while", () => {
    const { sent, alive, dead, pass } = setup();
    assert.deepEqual(sent, [PING]);
    assert.equal(alive.received(PONG), true, "hidden from the app");
    pass(44);
    assert.equal(sent.length, 1);
    pass(1);
    assert.equal(sent.length, 2);
    alive.received(PONG);
    pass(44);
    assert.equal(alive.received("hello"), false);
    pass(1);
    assert.equal(sent.length, 2, "a message will do");
    pass(44);
    assert.equal(sent.length, 3);
    alive.received(PONG);
    assert.equal(dead(), 0);
    alive.stop();
});

test("a server that stops answering is dead, once", () => {
    const { sent, alive, dead, pass } = setup();
    alive.received(PONG);
    pass(45);
    assert.equal(sent.length, 2);
    pass(14);
    assert.equal(dead(), 0);
    pass(1);
    assert.equal(dead(), 1);
    pass(300);
    assert.deepEqual([sent.length, dead()], [2, 1]);
});

test("a server that never answers is left alone", () => {
    const { sent, alive, dead, pass } = setup();
    alive.received("welcome");
    pass(600);
    assert.deepEqual([sent.length, dead()], [1, 0]);
});

test("stops with the socket", () => {
    const { sent, alive, dead, pass } = setup();
    alive.received(PONG);
    alive.stop();
    pass(600);
    assert.deepEqual([sent.length, dead()], [1, 0]);
});

test("only the page's own server is assumed to be Ziex", () => {
    assert.equal(ownServer({ url: "wss://app.dev/chat" }, undefined, "app.dev"), true);
    assert.equal(ownServer({ url: "ws://localhost:3000/chat" }, [], "localhost:3000"), true);
    assert.equal(ownServer({ url: "wss://feed.example/x" }, undefined, "app.dev"), false);
    assert.equal(ownServer({ url: "wss://app.dev/graphql" }, ["graphql-transport-ws"], "app.dev"), false);
    assert.equal(ownServer({ url: "wss://app.dev/chat" }, undefined, undefined), false);
});
