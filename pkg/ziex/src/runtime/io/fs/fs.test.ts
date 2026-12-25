import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { createFsHandlers, MemoryFs, ROOT_FD, type Store } from "./index";
import { packListing, type Listing } from "./handlers";
import { createHostImports } from "../../host";
import { createIoHandlers } from "../../io";
import { promising } from "../../jspi";

const enc = (s: string) => new TextEncoder().encode(s);
const dec = (b: Uint8Array | undefined) => (b ? new TextDecoder().decode(b) : undefined);

const O = { read: 1, write: 2, create: 4, exclusive: 8, truncate: 16, directory: 32 };

/** Store that records the persisted tree; `slow` delays every op to a later task. */
function memoryStore(slow = false) {
    const files = new Map<string, Uint8Array>();
    const dirs = new Set<string>();
    const log: string[] = [];
    const tick = () => (slow ? new Promise((r) => setTimeout(r, 1)) : Promise.resolve());
    const mkdirs = (path: string) => {
        const parts = path.split("/").filter(Boolean);
        for (let i = 1; i <= parts.length; i++) dirs.add(`/${parts.slice(0, i).join("/")}`);
    };
    const parentOf = (p: string) => p.slice(0, p.lastIndexOf("/")) || "/";
    const store: Store = {
        async load() {
            return [
                ...[...dirs].map((path) => ({ path })),
                ...[...files].map(([path, data]) => ({ path, data: data.slice() })),
            ];
        },
        async write(path, data) {
            await tick();
            log.push(`write ${path}`);
            mkdirs(parentOf(path));
            files.set(path, data.slice());
        },
        async mkdir(path) {
            await tick();
            log.push(`mkdir ${path}`);
            mkdirs(path);
        },
        async remove(path) {
            await tick();
            log.push(`remove ${path}`);
            for (const p of [...files.keys()]) if (p === path || p.startsWith(`${path}/`)) files.delete(p);
            for (const p of [...dirs]) if (p === path || p.startsWith(`${path}/`)) dirs.delete(p);
        },
    };
    return { store, files, dirs, log };
}

function writeFile(vfs: MemoryFs, path: string, text: string) {
    const fd = vfs.open(ROOT_FD, path, O.write | O.create | O.truncate);
    assert.ok(fd > ROOT_FD);
    vfs.write(fd, enc(text), -1);
    vfs.close(fd);
}

function readFile(vfs: MemoryFs, path: string): string | number {
    const fd = vfs.open(ROOT_FD, path, O.read);
    if (fd < 0) return fd;
    const st = vfs.stat(fd, "") as { size: number };
    const out = new Uint8Array(st.size);
    vfs.read(fd, out, 0);
    vfs.close(fd);
    return new TextDecoder().decode(out);
}

describe("MemoryFs", () => {
    test("positional and streaming reads/writes", () => {
        const vfs = new MemoryFs();
        const fd = vfs.open(ROOT_FD, "f", O.read | O.write | O.create);
        assert.equal(vfs.write(fd, enc("hello"), -1), 5);
        assert.equal(vfs.write(fd, enc("J"), 0), 1);
        assert.equal(vfs.write(fd, enc("!"), 7), 1); // gap is zero-filled
        const out = new Uint8Array(16);
        assert.equal(vfs.read(fd, out, 0), 8);
        assert.deepEqual([...out.subarray(0, 8)], [...enc("Jello"), 0, 0, 0x21]);
        assert.equal(vfs.seek(fd, 1, 0), 0);
        assert.equal(vfs.read(fd, out.subarray(0, 2), -1), 2);
        assert.equal(dec(out.subarray(0, 2)), "el");
        assert.equal(vfs.setLength(fd, 2), 0);
        assert.equal(vfs.read(fd, out, 0), 2);
    });

    test("errno results", () => {
        const vfs = new MemoryFs();
        assert.equal(vfs.open(ROOT_FD, "missing", O.read), -2);
        assert.equal(vfs.open(ROOT_FD, "a/b", O.write | O.create), -2);
        writeFile(vfs, "file", "x");
        assert.equal(vfs.open(ROOT_FD, "file", O.write | O.create | O.exclusive), -17);
        assert.equal(vfs.open(ROOT_FD, "file/x", O.write | O.create), -20);
        assert.equal(vfs.open(ROOT_FD, "file", O.read | O.directory), -20);
        assert.equal(vfs.mkdir(ROOT_FD, "d/e", false), -2);
        assert.equal(vfs.mkdir(ROOT_FD, "d/e", true), 0);
        assert.equal(vfs.mkdir(ROOT_FD, "d/e", true), 1);
        assert.equal(vfs.mkdir(ROOT_FD, "d", false), -17);
        assert.equal(vfs.mkdir(ROOT_FD, "file", true), -20);
        assert.equal(vfs.open(ROOT_FD, "d", O.read), -21);
        assert.equal(vfs.remove(ROOT_FD, "d", true), -39);
        assert.equal(vfs.remove(ROOT_FD, "d", false), -21);
        assert.equal(vfs.remove(ROOT_FD, "file", true), -20);
        assert.equal(vfs.read(999, new Uint8Array(1), 0), -9);
        const ro = vfs.open(ROOT_FD, "file", O.read);
        assert.equal(vfs.write(ro, enc("x"), 0), -9);
    });

    test("paths resolve against the open directory and clamp at the root", () => {
        const vfs = new MemoryFs();
        vfs.mkdir(ROOT_FD, "a/b", true);
        const b = vfs.open(ROOT_FD, "./a//b/", O.read | O.directory);
        writeFile(vfs, "a/b/f", "in b");
        assert.equal(readFile(vfs, "/a/b/f"), "in b");
        const fd = vfs.open(b, "../../../a/b/f", O.read);
        assert.ok(fd > 0);
        assert.partialDeepStrictEqual(vfs.stat(b, "f"), { kind: "file", size: 4 });
    });

    test("rename moves trees and keeps open handles working", () => {
        const vfs = new MemoryFs();
        vfs.mkdir(ROOT_FD, "src/sub", true);
        writeFile(vfs, "src/sub/f", "data");
        const sub = vfs.open(ROOT_FD, "src/sub", O.read | O.directory);
        assert.equal(vfs.rename(ROOT_FD, "src", ROOT_FD, "dst", true), 0);
        assert.equal(readFile(vfs, "src/sub/f"), -2);
        assert.equal(readFile(vfs, "dst/sub/f"), "data");
        assert.partialDeepStrictEqual(vfs.stat(sub, "f"), { size: 4 });

        writeFile(vfs, "x", "x");
        writeFile(vfs, "y", "y");
        assert.equal(vfs.rename(ROOT_FD, "x", ROOT_FD, "y", false), -17);
        assert.equal(vfs.rename(ROOT_FD, "x", ROOT_FD, "y", true), 0);
        assert.equal(readFile(vfs, "y"), "x");
        assert.equal(vfs.rename(ROOT_FD, "dst", ROOT_FD, "dst/sub/inside", true), -22);
    });

    test("readdir pages entries through a small buffer", () => {
        const vfs = new MemoryFs();
        vfs.mkdir(ROOT_FD, "d/zdir", true);
        for (const n of ["b", "a", "ccc"]) writeFile(vfs, `d/${n}`, "");
        const fd = vfs.open(ROOT_FD, "d", O.read | O.directory);
        const seen: string[] = [];
        const buf = new Uint8Array(7);
        for (let reset = true; ; reset = false) {
            const listing = vfs.readdir(fd, reset);
            const n = typeof listing === "number" ? listing : packListing(listing, buf);
            assert.ok(n >= 0);
            if (n === 0) break;
            for (let i = 0; i < n;) {
                const len = buf[i + 1]! | (buf[i + 2]! << 8);
                seen.push(`${buf[i] ? "d" : "f"}:${dec(buf.subarray(i + 3, i + 3 + len))}`);
                i += 3 + len;
            }
        }
        assert.deepEqual(seen, ["f:a", "f:b", "f:ccc", "d:zdir"]);
        assert.equal(packListing(vfs.readdir(fd, true) as Listing, new Uint8Array(2)), -22);
    });
});

describe("persistence", () => {
    test("writes coalesce and the store ends up matching the mirror", async () => {
        const { store, files, log } = memoryStore(true);
        const vfs = new MemoryFs(store);
        const fd = vfs.open(ROOT_FD, "f", O.write | O.create);
        for (let i = 0; i < 100; i++) vfs.write(fd, enc(String(i % 10)), -1);
        await vfs.flush();
        assert.ok(log.filter((l) => l === "write /f").length <= 2);
        assert.equal(dec(files.get("/f"))?.length, 100);
    });

    test("removes are not reordered past later creates", async () => {
        const { store, files, dirs } = memoryStore(true);
        const vfs = new MemoryFs(store);
        vfs.mkdir(ROOT_FD, "a", false);
        writeFile(vfs, "a/old", "old");
        await vfs.flush();

        // Rename `a` away, then recreate `a` with different contents before anything persists.
        assert.equal(vfs.rename(ROOT_FD, "a", ROOT_FD, "b", true), 0);
        vfs.mkdir(ROOT_FD, "a", false);
        writeFile(vfs, "a/new", "new");
        writeFile(vfs, "tmp", "t");
        vfs.rename(ROOT_FD, "tmp", ROOT_FD, "a/new", true);
        await vfs.flush();

        assert.deepEqual([...files.keys()].sort(), ["/a/new", "/b/old"]);
        assert.equal(dec(files.get("/a/new")), "t");
        assert.equal(dirs.has("/a"), true);
    });

    test("a fresh mount loads what was persisted", async () => {
        const { store } = memoryStore();
        const first = new MemoryFs(store);
        first.mkdir(ROOT_FD, "kv/ns", true);
        writeFile(first, "kv/ns/key", "value");
        first.mkdir(ROOT_FD, "empty", false);
        await first.flush();

        const second = new MemoryFs(store);
        await second.load();
        assert.equal(readFile(second, "kv/ns/key"), "value");
        assert.partialDeepStrictEqual(second.stat(ROOT_FD, "empty"), { kind: "dir" });
    });
});

/** Builds test/fs.zig against a copy of the runtime sources it needs, laid out as in src/runtime. */
function buildFixture(): Uint8Array | null {
    const repo = fileURLToPath(new URL("../../../../../../", import.meta.url));
    const dir = mkdtempSync(join(tmpdir(), "zx-fs-"));
    const rt = join(dir, "src/runtime");
    for (const f of ["core/io/Web.zig", "core/io/Web/fs.zig", "wasm/imports.zig", "wasm/browser.zig"]) {
        mkdirSync(join(rt, f, ".."), { recursive: true });
        cpSync(join(repo, "src/runtime", f), join(rt, f));
    }
    cpSync(join(repo, "pkg/ziex/test/fs.zig"), join(rt, "fixture.zig"));
    // Same empty libc the client build uses, for a real `File.Handle` (see `withFdHandles`).
    const libc = join(dir, "libc.txt");
    writeFileSync(libc, ["include_dir", "sys_include_dir", "crt_dir"].map((k) => `${k}=/zx-no-libc`)
        .concat(["msvc_lib_dir=", "kernel32_lib_dir=", "gcc_dir=", "darwin_sdk_dir=", "haiku_dir="]).join("\n"));
    const opts = join(dir, "app_opts.zig");
    writeFileSync(opts, "pub const role: enum { server, client } = .client;\npub const server_wasi_stdio = false;\n");
    const out = join(dir, "fs.wasm");
    try {
        execFileSync("zig", [
            "build-exe", "-target", "wasm32-freestanding", "-fno-entry", "-rdynamic", "-ODebug",
            "--dep", "app_opts", `-Mroot=${join(rt, "fixture.zig")}`, `-Mapp_opts=${opts}`, "-lc", "--libc", libc, `-femit-bin=${out}`, `--cache-dir`, join(dir, "cache"),
        ], { stdio: "pipe" });
        return readFileSync(out);
    } catch (err) {
        const stderr = (err as { stderr?: Buffer }).stderr?.toString() ?? "";
        if (stderr.includes("error:")) throw new Error(stderr);
        return null;
    }
}

const wasm = buildFixture();

describe("std.Io through zx.io.Web (needs zig on PATH)", { skip: !wasm }, async () => {
    const { store, files } = memoryStore();
    const vfs = new MemoryFs(store);
    let memory: WebAssembly.Memory;
    const getMemory = () => memory;
    const host = createHostImports({ ...createIoHandlers(getMemory), ...createFsHandlers(vfs, getMemory) });
    // Debug builds send stderr to `__zx.log`.
    const { instance } = await WebAssembly.instantiate(wasm!, { __zx: { ...host, log: () => {} } });
    const ex = instance.exports as Record<string, (() => number)> & { memory: WebAssembly.Memory };
    memory = ex.memory;

    const run = async (name: string) => {
        // With JSPI, the fs imports suspend, so exports must be entered through `promising`.
        const rc = Number(await (promising ? promising(ex[name]!) : ex[name]!)());
        const err = rc === 0 ? "" : new TextDecoder().decode(
            new Uint8Array(memory.buffer, ex.errPtr!() >>> 0, ex.errLen!()),
        );
        assert.equal(err, "");
    };

    test("exports the marker the browser host mounts on", () => {
        assert.ok(ex.__zx_fs instanceof WebAssembly.Global);
    });

    test("createFileAtomic + replace, read back, delete (what Kv.Fs does)", async () => {
        await run("atomicRoundtrip");
        await vfs.flush();
        // Temp files were renamed away; only the directories remain.
        assert.deepEqual([...files.keys()].filter((p) => p.startsWith("/kv")), []);
        assert.partialDeepStrictEqual(vfs.stat(ROOT_FD, "kv/ns"), { kind: "dir" });
    });

    test("Dir.iterate", () => run("iterate"));
    test("errors map to std error names", () => run("errors"));
    test("buffered File.Writer/Reader and seek", () => run("streaming"));

    test("relative dirs, stat and cross-dir rename persist", async () => {
        await run("relative");
        await vfs.flush();
        assert.equal(dec(files.get("/rel/moved")), "abc");
        assert.equal(files.has("/rel/deep/f"), false);
    });
});
