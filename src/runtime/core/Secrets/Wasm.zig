/// Host secret bindings, read as `await env[name].get()` through `secret_get`.
/// Plain string secrets arrive as WASI environ and are served by `Env`.
const Wasm = @This();

const std = @import("std");
const Secrets = @import("../Secrets.zig");
const host = @import("../../wasm/imports.zig");

pub fn secrets(_: *const Wasm) Secrets {
    return .{ .vtable = &.{ .get = &get } };
}

// The host answers with the secret's bytes, or `not_found` when it is null.
fn get(_: ?*anyopaque, allocator: std.mem.Allocator, name: []const u8) anyerror!?[]u8 {
    var out: [*]u8 = undefined;
    const n = host.wait(.secret_get, .{ name, &out });
    if (n == host.missing or n == host.unsupported or n == not_found) return null;
    if (n < 0) return error.Unavailable;

    const owned = host.owned(out, n);
    defer host.free(owned);
    return try allocator.dupe(u8, owned);
}

const not_found: i32 = -1;
