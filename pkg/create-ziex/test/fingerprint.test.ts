import assert from "node:assert/strict";
import { describe, test } from "node:test";
import { execSync } from "node:child_process";
import { generateZigFingerprint } from "../src/fingerprint.js";

const ZIG_RUN = "zig run test/fingerprint.zig -- ";
const cwd = import.meta.dirname + "/..";

function zigGenerate(name: string): string {
  return execSync(`${ZIG_RUN} generate ${name}`, { cwd, encoding: "utf8" }).trim();
}

function zigValidate(name: string, hex: string): boolean {
  return execSync(`${ZIG_RUN} validate ${name} ${hex}`, { cwd, encoding: "utf8" }).trim() === "true";
}

describe("fingerprint", () => {
  const names = ["my_app", "ziex_app", "zx", "hello_world", "a"];

  for (const name of names) test(`node fingerprint is valid in zig for '${name}'`, () => {
    const nodeFp = generateZigFingerprint(name);
    assert.equal(zigValidate(name, nodeFp), true);
  });

  for (const name of names) test(`zig fingerprint is valid in node for '${name}'`, () => {
    const zigFp = zigGenerate(name);
    const nodeFp = generateZigFingerprint(name);

    // Extract checksum (upper 32 bits) from both - the random id will differ
    const zigChecksum = BigInt(zigFp) >> 32n;
    const nodeChecksum = BigInt(nodeFp) >> 32n;
    assert.equal(nodeChecksum, zigChecksum);
  });

  test("rejects fingerprint with wrong name", () => {
    const fp = generateZigFingerprint("my_app");
    assert.equal(zigValidate("wrong_name", fp), false);
  });
});
