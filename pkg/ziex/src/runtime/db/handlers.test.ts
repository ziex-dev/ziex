import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { isDatabase, queryError } from "./handlers";

describe("queryError", () => {
    test("unwraps D1 errors and their offset", () => {
        assert.deepEqual(queryError(new Error("D1_ERROR: no such column: age at offset 7: SQLITE_ERROR")), { message: "no such column: age", offset: 7 });
        assert.deepEqual(queryError(new Error('D1_ERROR: near "SELEC": syntax error at offset 0: SQLITE_ERROR')), { message: 'near "SELEC": syntax error', offset: 0 });
        assert.deepEqual(queryError(new Error("D1_ERROR: no such table: nope: SQLITE_ERROR")), { message: "no such table: nope", offset: -1 });
        assert.deepEqual(queryError(new Error("no such table: nope: SQLITE_ERROR")), { message: "no such table: nope", offset: -1 });
    });

    test("keeps other errors and a driver-provided offset", () => {
        assert.deepEqual(queryError(new Error("boom")), { message: "boom", offset: -1 });
        assert.deepEqual(queryError("boom"), { message: "boom", offset: -1 });
        assert.deepEqual(queryError(Object.assign(new Error("bad"), { offset: 3 })), { message: "bad", offset: 3 });
    });
});

test("isDatabase tells databases from other bindings", () => {
    assert.equal(isDatabase({ prepare() {}, batch() {} }), true);
    assert.equal(isDatabase(new Proxy({}, { get: () => () => {} })), false, "a service binding");
    for (const value of [{ get() {} }, "text", null, undefined]) assert.equal(isDatabase(value), false);
});
