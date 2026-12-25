import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { createFsHandlers, MemoryFs, type Store } from "./io/fs";
import { createHostImports } from "./host";
import { createIoHandlers } from "./io";
import { promising } from "./jspi";

const repo = realpathSync(fileURLToPath(new URL("../../../../", import.meta.url)));

// Builds test/db.zig with the real pkg/db-sqlite, as src/fixture.zig in a copy of src.
function buildFixture(): Uint8Array | null {
    try {
        execFileSync("zig", ["version"], { stdio: "pipe" });
    } catch {
        return null;
    }
    // Under the repo, so the path to pkg/db-sqlite stays relative (Windows temp is on another drive).
    mkdirSync(join(repo, ".zig-cache"), { recursive: true });
    const dir = mkdtempSync(join(repo, ".zig-cache", "zx-db-"));
    // Every source: zig loads each file an imported one imports, up to src/root.zig.
    const src = join(dir, "src");
    cpSync(join(repo, "src"), src, { recursive: true, filter: (f) => statSync(f).isDirectory() || f.endsWith(".zig") });
    cpSync(join(repo, "pkg/ziex/test/db.zig"), join(src, "fixture.zig"));
    writeFileSync(join(dir, "libc.txt"), ["include_dir", "sys_include_dir", "crt_dir"].map((k) => `${k}=/zx-no-libc`)
        .concat(["msvc_lib_dir=", "kernel32_lib_dir=", "gcc_dir=", "darwin_sdk_dir=", "haiku_dir="]).join("\n"));
    writeFileSync(join(dir, "build.zig.zon"), `.{
    .name = .zx_db_fixture,
    .version = "0.0.0",
    .fingerprint = 0xf8c9f11a00a96f48,
    .dependencies = .{ .db_sqlite = .{ .path = "${relative(dir, join(repo, "pkg/db-sqlite")).replaceAll("\\", "/")}" } },
    .paths = .{""},
}`);
    writeFileSync(join(dir, "app_opts.zig"), "pub const role: enum { server, client } = .client;\npub const server_wasi_stdio = false;\n");
    writeFileSync(join(dir, "build.zig"), `const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding });
    const sqlite = b.dependency("db_sqlite", .{ .target = target, .optimize = .ReleaseSmall }).module("sqlite");
    const exe = b.addExecutable(.{ .name = "db", .root_module = b.createModule(.{
        .root_source_file = b.path("src/fixture.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .imports = &.{
            .{ .name = "db_sqlite", .module = sqlite },
            .{ .name = "app_opts", .module = b.createModule(.{ .root_source_file = b.path("app_opts.zig") }) },
        },
    }) });
    exe.entry = .disabled;
    exe.rdynamic = true;
    exe.root_module.link_libc = true;
    exe.setLibCFile(b.path("libc.txt"));
    b.installArtifact(exe);
}
`);
    // A stable cache keeps reruns from recompiling sqlite3.c.
    const cache = join(tmpdir(), "zx-db-fixture-cache");
    try {
        execFileSync("zig", ["build", "--cache-dir", cache], { cwd: dir, stdio: "pipe" });
    } catch (err) {
        throw new Error((err as { stderr?: Buffer }).stderr?.toString() ?? String(err));
    }
    const out = join(dir, "zig-out/bin/db.wasm");
    try {
        return existsSync(out) ? readFileSync(out) : null;
    } finally {
        rmSync(dir, { recursive: true, force: true });
    }
}

function mapStore() {
    const files = new Map<string, Uint8Array>();
    const store: Store = {
        async load() {
            return [...files].map(([path, data]) => ({ path, data: data.slice() }));
        },
        async write(path, data) {
            files.set(path, data.slice());
        },
        async mkdir() {},
        async remove(path) {
            for (const p of [...files.keys()]) if (p === path || p.startsWith(`${path}/`)) files.delete(p);
        },
    };
    return { store, files };
}

async function instantiate(wasm: Uint8Array, vfs: MemoryFs) {
    let memory: WebAssembly.Memory;
    const getMemory = () => memory;
    const host = createHostImports({ ...createIoHandlers(getMemory), ...createFsHandlers(vfs, getMemory) });
    const { instance } = await WebAssembly.instantiate(wasm, { __zx: host });
    const ex = instance.exports as Record<string, () => number> & { memory: WebAssembly.Memory };
    memory = ex.memory;
    return async (name: string) => {
        // With JSPI, the fs imports suspend, so exports must be entered through `promising`.
        const rc = Number(await (promising ? promising(ex[name]!) : ex[name]!)());
        return rc === 0 ? "" : new TextDecoder().decode(new Uint8Array(memory.buffer, ex.errPtr!() >>> 0, ex.errLen!()));
    };
}

const wasm = buildFixture();

describe("zx.Db.Sqlite on the browser file system (needs zig on PATH)", { skip: !wasm }, () => {
    test("sqlite and libzigc add no host imports or exports", () => {
        const mod = new WebAssembly.Module(wasm!);
        assert.equal(WebAssembly.Module.imports(mod).every((i) => i.module === "__zx"), true);
        assert.ok(!WebAssembly.Module.exports(mod).map((e) => e.name).includes("errno"));
    });

    test("writes persist and a fresh mount reads them back", async () => {
        const { store, files } = mapStore();
        const first = new MemoryFs(store);
        assert.equal(await (await instantiate(wasm!, first))("write"), "");
        await first.flush();
        assert.ok(files.get("/db/default.db")?.length > 0);
        // Exclusive WAL is checkpointed and removed on close; no journal files are left.
        assert.deepEqual([...files.keys()].filter((p) => p !== "/db/default.db"), []);

        const second = new MemoryFs(store);
        await second.load();
        assert.equal(await (await instantiate(wasm!, second))("read"), "");
    }, 120_000);
});
