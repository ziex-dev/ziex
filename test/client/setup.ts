// `node --test-global-setup`: installs test/'s packages if needed and builds the fixture
// wasm (`zig build client-fixture`, cached). Under `zig build test` it's already built.
import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { fileURLToPath } from "node:url";

const dir = (path: string) => fileURLToPath(new URL(path, import.meta.url));

export function globalSetup(): void {
    // `zig build test` runs test/'s package without installing it first.
    if (!existsSync(dir("../node_modules/happy-dom"))) {
        execFileSync("npm", ["ci", "--no-audit", "--no-fund"], { cwd: dir(".."), stdio: ["ignore", "ignore", "inherit"], shell: process.platform === "win32" });
    }
    // test/all.zig sets ZX_TEST_SCOPE, after `zig build test` installed the wasm.
    if (!process.env.ZX_TEST_SCOPE) {
        execFileSync("zig", ["build", "client-fixture"], { cwd: dir("../.."), stdio: ["ignore", "ignore", "inherit"] });
    }
}
