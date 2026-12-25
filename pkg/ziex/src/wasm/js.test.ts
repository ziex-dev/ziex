import assert from "node:assert/strict";
import { test } from "node:test";
import { memoryIO } from "../runtime/mem.ts";
import { R, rawReader, ref } from "./js.ts";

// Layout mirrors `Raw` (16 bytes) and `Field` (24 bytes) in js.zig.
const T_NUM = 3, T_STR = 4, T_REF = 5, T_OBJ = 6, T_ARR = 9;

function setup() {
    const memory = new WebAssembly.Memory({ initial: 1 });
    const mem = memoryIO(() => memory);
    const d = new DataView(memory.buffer);
    const u8 = new Uint8Array(memory.buffer);
    const raw = (p: number, tag: number, a: number, n: number) => {
        d.setUint32(p, tag, true);
        d.setUint32(p + 4, a, true);
        d.setFloat64(p + 8, n, true);
    };
    const str = (p: number, s: string) => {
        const b = new TextEncoder().encode(s);
        u8.set(b, p);
        return b.length;
    };
    return { read: rawReader(mem), d, raw, str };
}

test("raw > object table with nested array, string and handle", () => {
    const { read, d, raw, str } = setup();
    const target = { id: "el" };
    const h = ref(target);

    // Strings.
    const capture = str(1000, "capture");
    const keys = str(1010, "keys");
    const el = str(1020, "el");
    const a = str(1030, "a");

    // Array [1.5, "a"] at 400.
    raw(400, T_NUM, 0, 1.5);
    raw(416, T_STR, 1030, a);

    // Fields at 200: capture: 1, keys: [..], el: handle, name: "el".
    const field = (p: number, np: number, nl: number) => {
        d.setUint32(p, np, true);
        d.setUint32(p + 4, nl, true);
    };
    field(200, 1000, capture);
    raw(208, T_NUM, 0, 1);
    field(224, 1010, keys);
    raw(232, T_ARR, 400, 2);
    field(248, 1020, el);
    raw(256, T_REF, h, 5);

    raw(0, T_OBJ, 200, 3);
    assert.deepEqual(read(0), { capture: 1, keys: [1.5, "a"], el: target });
    assert.equal((read(0) as { el: unknown }).el, R[h]);
});

test("raw > empty object and array", () => {
    const { read, raw } = setup();
    raw(0, T_OBJ, 64, 0);
    raw(16, T_ARR, 64, 0);
    assert.deepEqual(read(0), {});
    assert.deepEqual(read(16), []);
});
