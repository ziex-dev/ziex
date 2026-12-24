// Stands in for `pkg/ziex`, which needs npm. The preview loads ziex's JS from the site.
const std = @import("std");

pub fn build(b: *std.Build) void {
    _ = b.standardTargetOptions(.{});
    _ = b.standardOptimizeOption(.{});
    for ([_][]const u8{
        "from-source",
        "type-decl",
        "feature-kv-client",
        "feature-kv-server",
        "feature-fs-client",
        "feature-sqlite",
        "feature-wasm-client",
    }) |name| _ = b.option(bool, name, "");
    const files = b.addNamedWriteFiles("ziex_js");
    for ([_][]const u8{ "wasm/init.js", "wasm/init.dev.js", "navigation/segment.js" }) |path| _ = files.add(path, "");
}
