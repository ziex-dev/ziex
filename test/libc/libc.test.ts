// C and C++ on pkg/wasm-libc. Expected values are what glibc prints.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const module = new WebAssembly.Module(readFileSync(fileURLToPath(new URL("../../zig-out/test/libc.wasm", import.meta.url))));
const logs: [number, string][] = [];
const { exports } = new WebAssembly.Instance(module, {
    __zx: {
        log: (level: number, ptr: number, len: number) => logs.push([level, Buffer.from(memory().buffer, ptr, len).toString()]),
        // io_now
        call: (op: number, _source: number, out: number) => {
            assert.equal(op, 0);
            new DataView(memory().buffer).setBigInt64(out, 1_700_000_000_500_000_000n, true);
            return 0;
        },
    },
});
const memory = () => exports.memory as WebAssembly.Memory;
const string = (ptr: number) => {
    const bytes = Buffer.from(memory().buffer);
    return bytes.toString("utf8", ptr, bytes.indexOf(0, ptr));
};

test("needs nothing but the ziex host", () => {
    assert.deepEqual([...new Set(WebAssembly.Module.imports(module).map((i) => i.module))], ["__zx"]);
});

test("C", () => {
    assert.deepEqual(string((exports.c_test as () => number)()).trimEnd().split("\n"), [
        "-1|   42|7    |-0042|+3|005|ff|0XFF|010",
        "44|-9000000000|9|18446744073709551615",
        "hi|   hi|hi   |he|x|%|   1",
        "0 2 2.67 1.00 0.10000000000000000555",
        "1e-05 123456 1.23457e+06 1e+04 1.00000 1.000000e+10",
        "10000000000000000000000 1.79769e+308 4.9406564584124654e-324",
        "0x1p+0 0x1.305p+0 inf NAN",
        "9 trun",
        "-1500 xyz",
        "inf 1",
        "5 12 31 3.5 abc 9-",
        "1359 heap 1 1",
        "1.414214 2.677945",
        "2000-02-29 2 59",
        "1743832800",
        "1",
        "Az 1011",
    ]);
});

test("stdout and stderr are logged by line", () => {
    (exports.c_streams as () => void)();
    assert.deepEqual(logs, [[2, "one 1 line"], [0, "now 1700000000"], [0, "part"]]);
});

test("C++", () => {
    assert.equal(string((exports.cpp_test as () => number)()), "a=* b=** square other amsw -7 2.500000 42");
});
