import assert from "node:assert/strict";
import { test } from "node:test";
import { createIoHandlers } from "./index";
import { hasJspi } from "../jspi";

const memory = new WebAssembly.Memory({ initial: 1 });
const io = createIoHandlers(() => memory, () => {});
const forever = [0xffff_ffff, -1] as const;

// Futex waits suspend the wasm caller, so they need JSPI.
const skip = !hasJspi && "needs JSPI";

function wait(addr: number, id = 0, [lo, hi]: readonly [number, number] = forever) {
    return io.futex_wait!(addr, id, lo, hi, 0, 0, 0) as Promise<void>;
}

test("futex_wake wakes waiters in arrival order, up to max", { skip }, async () => {
    const order: number[] = [];
    const a = wait(8).then(() => order.push(1));
    const b = wait(8).then(() => order.push(2));
    const c = wait(8).then(() => order.push(3));
    assert.equal(io.futex_wake!(8, 2, 0, 0, 0, 0, 0), 2);
    await Promise.all([a, b]);
    assert.deepEqual(order, [1, 2]);
    assert.equal(io.futex_wake!(8, 10, 0, 0, 0, 0, 0), 1);
    await c;
    assert.deepEqual(order, [1, 2, 3]);
    assert.equal(io.futex_wake!(8, 10, 0, 0, 0, 0, 0), 0);
});

test("futex_wait times out", { skip }, async () => {
    const start = performance.now();
    await wait(16, 0, [20_000_000, 0]);
    assert.ok(performance.now() - start >= 15);
    assert.equal(io.futex_wake!(16, 1, 0, 0, 0, 0, 0), 0);
});

test("task_wake (cancel) ends a task's futex wait", { skip }, async () => {
    assert.equal(io.task_spawn!(7, 0, 0, 0, 0, 0, 0), 0);
    const waiting = wait(24, 7);
    io.task_wake!(7, 0, 0, 0, 0, 0, 0);
    await waiting;
    assert.equal(io.futex_wake!(24, 1, 0, 0, 0, 0, 0), 0);
});

test("waiters on other addresses stay asleep", { skip }, async () => {
    let woke = false;
    const other = wait(32).then(() => { woke = true; });
    io.futex_wake!(40, 1, 0, 0, 0, 0, 0);
    await new Promise((r) => setTimeout(r, 5));
    assert.equal(woke, false);
    io.futex_wake!(32, 1, 0, 0, 0, 0, 0);
    await other;
});

test("futex_wait without JSPI is unsupported", { skip: hasJspi }, () => {
    assert.equal(io.futex_wait!(8, 0, 0, 0, 0, 0, 0), -38);
});

test("task_spawn starts a task before a timer would", { skip }, async () => {
    const order: string[] = [];
    const tasks = createIoHandlers(() => memory, (id) => order.push(`task ${id}`));
    setTimeout(() => order.push("timer"), 0);
    tasks.task_spawn!(1, 0, 0, 0, 0, 0, 0);
    await new Promise((r) => setTimeout(r, 5));
    assert.deepEqual(order, ["task 1", "timer"]);
});

test("maxTasks caps unfinished tasks", { skip }, () => {
    const tasks = createIoHandlers(() => memory, () => {}, { maxTasks: 2 });
    assert.equal(tasks.task_spawn!(1, 0, 0, 0, 0, 0, 0), 0);
    assert.equal(tasks.task_spawn!(2, 0, 0, 0, 0, 0, 0), 0);
    assert.equal(tasks.task_spawn!(3, 0, 0, 0, 0, 0, 0), -1);
    tasks.task_done!(1, 0, 0, 0, 0, 0, 0);
    assert.equal(tasks.task_spawn!(3, 0, 0, 0, 0, 0, 0), 0);
});
