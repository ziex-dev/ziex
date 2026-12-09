// Run with JSPI: node --experimental-wasm-jspi --test src/runtime/jspi.test.ts
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { createSuspendGate, hasJspi } from "./jspi.ts";

const fixture = fileURLToPath(new URL("../../test/suspend.zig", import.meta.url));

function buildFixture(): Uint8Array | null {
    try {
        const out = join(mkdtempSync(join(tmpdir(), "zx-jspi-")), "suspend.wasm");
        execFileSync("zig", ["build-exe", fixture, "-target", "wasm32-freestanding", "-fno-entry", "-rdynamic", "-ODebug", `-femit-bin=${out}`]);
        return readFileSync(out);
    } catch {
        return null;
    }
}

const wasm = hasJspi ? buildFixture() : null;
const skip = !hasJspi ? "needs JSPI (--experimental-wasm-jspi)" : !wasm ? "needs zig on PATH" : false;

async function setup() {
    const gate = createSuspendGate()!;
    const waits = new Map<number, () => void>();
    const wait = gate.suspending((id: number) => new Promise<void>((resolve) => waits.set(id, resolve)));
    const fail = gate.suspending(async (id: number): Promise<number> => {
        await null;
        throw new Error(`fail ${id}`);
    });
    const plain = gate.suspending((id: number) => id);
    const { instance } = await WebAssembly.instantiate(wasm as BufferSource, { env: { wait, fail, plain } });
    const ex = instance.exports as Record<string, any>;
    // Regions handed out and not yet freed.
    let regions = 0;
    gate.attach(
        ex.__stack_pointer,
        (size: number) => (regions++, ex.alloc(size)),
        (ptr: number, size: number) => (regions--, ex.free(ptr, size)),
    );
    const settle = () => new Promise((r) => setTimeout(r, 5));
    const release = async (id: number) => {
        await settle();
        waits.get(id)!();
        await settle();
    };
    return {
        run: gate.promising(ex.run) as (id: number) => Promise<number>,
        runTwice: gate.promising(ex.runTwice) as (id: number) => Promise<number>,
        runFailing: gate.promising(ex.runFailing) as (id: number) => Promise<number>,
        runPlain: gate.promising(ex.runPlain) as (id: number) => Promise<number>,
        scribbleTracked: gate.promising(ex.scribble) as () => Promise<unknown>,
        scribble: ex.scribble as () => void,
        sp: () => ex.__stack_pointer.value as number,
        regions: () => regions,
        pages: () => (ex.memory.buffer as ArrayBuffer).byteLength >>> 16,
        release,
        // Several promises settle in the same tick.
        releaseTogether: async (...ids: number[]) => {
            await settle();
            for (const id of ids) waits.get(id)!();
            await settle();
        },
    };
}

test("gate > out-of-order completion keeps suspended stacks intact", { skip }, async () => {
    const w = await setup();
    const a = w.run(1);
    const b = w.run(2);
    await w.release(1); // the shallower call finishes first
    w.scribble();
    await w.release(2);
    assert.deepEqual(await Promise.all([a, b]), [0, 0]);
});

test("gate > every release order of three calls", { skip }, async () => {
    for (const order of [[1, 2, 3], [1, 3, 2], [2, 1, 3], [2, 3, 1], [3, 1, 2], [3, 2, 1]]) {
        const w = await setup();
        const calls = [w.run(1), w.run(2), w.run(3)];
        for (const id of order) {
            await w.release(id);
            w.scribble();
        }
        assert.deepEqual(await Promise.all(calls), [0, 0, 0], `order ${order}`);
    }
});

test("gate > a resumed call that suspends again", { skip }, async () => {
    const w = await setup();
    const a = w.runTwice(1);
    const b = w.run(2);
    await w.release(1);
    w.scribble();
    await w.release(2); // b finishes, then a resumes and waits on 101
    w.scribble();
    await w.release(101);
    assert.deepEqual(await Promise.all([a, b]), [0, 0]);
});

test("gate > an older call finishes while a newer one stays suspended", { skip }, async () => {
    const w = await setup();
    const a = w.run(1);
    const b = w.run(2);
    await w.release(1);
    assert.equal(await a, 0); // no waiting for b
    const c = w.run(3); // a new call can still start and suspend
    await w.release(3);
    assert.equal(await c, 0);
    w.scribble();
    await w.release(2);
    assert.equal(await b, 0);
});

test("gate > two long-lived loops interleave", { skip }, async () => {
    const w = await setup();
    const a = w.runTwice(1);
    const b = w.runTwice(2);
    await w.release(1); // a resumes under b and suspends again
    w.scribble();
    await w.release(2);
    await w.release(101);
    await w.release(102);
    assert.deepEqual(await Promise.all([a, b]), [0, 0]);
});

test("gate > an import with a plain result is tracked like a suspend", { skip }, async () => {
    const w = await setup();
    const a = w.runPlain(1); // resumes from `plain` a microtask later, then waits
    const b = w.run(2);
    await w.release(2);
    w.scribble();
    await w.release(1);
    assert.deepEqual(await Promise.all([a, b]), [0, 0]);
});

test("gate > a failing import rejects the call and the gate keeps working", { skip }, async () => {
    const w = await setup();
    await assert.rejects(w.runFailing(1), /fail 1/);
    const b = w.run(2);
    await w.release(2);
    assert.equal(await b, 0);
});

test("gate > calls released in the same tick each resume on their own stack", { skip }, async () => {
    const w = await setup();
    const calls = [w.runTwice(1), w.runTwice(2), w.run(3)];
    await w.releaseTogether(1, 2, 3);
    w.scribble();
    await w.releaseTogether(102, 101);
    assert.deepEqual(await Promise.all(calls), [0, 0, 0]);
});

test("gate > the stack pointer is back at the top once every call finished", { skip }, async () => {
    const w = await setup();
    const top = w.sp();
    const calls = [w.runTwice(1), w.run(2)];
    await w.release(1);
    await w.release(2);
    await w.release(101);
    await Promise.all(calls);
    assert.equal(w.sp(), top);
});

test("gate > a call that never suspends leaves the stack pointer at the top", { skip }, async () => {
    const w = await setup();
    const top = w.sp();
    const pending = w.scribbleTracked();
    assert.equal(w.sp(), top); // checked before its promise settles
    await pending;
    assert.equal(w.sp(), top);
});

test("gate > back-to-back calls that never suspend all run on the main stack", { skip }, async () => {
    const w = await setup();
    // A burst in one task: each starts before the previous one's promise settles.
    const calls = Array.from({ length: 64 }, () => w.scribbleTracked());
    assert.equal(w.regions(), 0);
    await Promise.all(calls);
    assert.equal(w.regions(), 0);
});

test("gate > a region is freed when its call finishes", { skip }, async () => {
    const w = await setup();
    const a = w.run(1); // holds the main stack
    const b = w.run(2);
    assert.equal(w.regions(), 1);
    await w.release(2);
    assert.equal(await b, 0);
    assert.equal(w.regions(), 0);
    await w.release(1);
    assert.equal(await a, 0);
});

test("gate > overlapping suspends don't grow memory without bound", { skip }, async () => {
    const w = await setup();
    const round = async (base: number) => {
        const calls = [w.run(base), w.run(base + 1), w.run(base + 2)];
        await w.releaseTogether(base, base + 1, base + 2);
        assert.deepEqual(await Promise.all(calls), [0, 0, 0]);
    };
    await round(10);
    const pages = w.pages();
    for (let i = 1; i <= 16; i++) await round(10 + i * 10);
    assert.equal(w.regions(), 0);
    assert.equal(w.pages(), pages);
});
