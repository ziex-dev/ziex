import assert from "node:assert/strict";
import { test } from "node:test";
import { decodeBatchRequest, encodeBatchResponse } from "./batch";

test("decodeBatchRequest reads kind, sql and bindings per item", () => {
    const sql = new TextEncoder().encode("SELECT 1");
    const bytes = new Uint8Array(4 + 2 * (1 + 4 + sql.length + 4) + 2);
    const view = new DataView(bytes.buffer);
    view.setUint32(0, 2, true);
    let pos = 4;
    for (const [kind, bindings] of [[0, []], [2, [7, 9]]] as const) {
        bytes[pos] = kind;
        view.setUint32(pos + 1, sql.length, true);
        bytes.set(sql, pos + 5);
        pos += 5 + sql.length;
        view.setUint32(pos, bindings.length, true);
        bytes.set(bindings, pos + 4);
        pos += 4 + bindings.length;
    }
    const items = decodeBatchRequest(bytes);
    assert.deepEqual(items.map((i) => [i.kind, i.sql, [...i.bindings]]), [[0, "SELECT 1", []], [2, "SELECT 1", [7, 9]]]);
    assert.throws(() => decodeBatchRequest(bytes.subarray(0, bytes.length - 1)));
});

test("encodeBatchResponse writes kind and length-prefixed payloads", () => {
    const out = encodeBatchResponse([{ kind: 1, payload: null }, { kind: 2, payload: new Uint8Array([5, 6]) }]);
    assert.deepEqual([...out], [2, 0, 0, 0, 1, 0, 0, 0, 0, 2, 2, 0, 0, 0, 5, 6]);
});
