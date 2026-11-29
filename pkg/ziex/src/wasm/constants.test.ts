import assert from "node:assert/strict";
import { test } from "node:test";
import { readFileSync } from "node:fs";
import * as constants from "./constants";

test("DomOp_* match `DomOp` in dom_cmd.zig", () => {
    const zig = readFileSync(new URL("../../../../src/runtime/client/dom_cmd.zig", import.meta.url), "utf8");
    const body = zig.match(/pub const DomOp = enum\(u8\) \{([^}]*)\}/)![1]!;
    const zigOps = [...body.matchAll(/^\s*(\w+) = (\d+),/gm)].map(([, name, value]) => {
        const pascal = name!.replace(/(^|_)(\w)/g, (_, __, c: string) => c.toUpperCase());
        return [`DomOp_${pascal}`, Number(value)];
    });
    const tsOps = Object.entries(constants).filter(([name]) => name.startsWith("DomOp_"));
    assert.deepEqual(Object.fromEntries(tsOps), Object.fromEntries(zigOps));
});
