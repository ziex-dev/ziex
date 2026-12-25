const builtin = @import("builtin");

const app_opts = @import("app_opts");

pub const Os = enum {
    freestanding,
    wasi,
    linux,
    macos,
    windows,
    ios,
    android,
    other,
};

pub const Role = enum {
    /// Server environment (native binary, edge wasm or bare metal)
    server,
    /// Client environment (browser WASM or future native mobile/desktop)
    client,
};

pub const Platform = struct {
    os: Os,
    role: Role,

    pub inline fn isClient(self: Platform) bool {
        return self.role == .client;
    }

    pub inline fn isServer(self: Platform) bool {
        return self.role == .server;
    }

    pub inline fn isWasm(self: Platform) bool {
        _ = self;
        return builtin.cpu.arch.isWasm();
    }

    /// A server built as wasm, on any wasm target.
    pub inline fn isWasmServer(self: Platform) bool {
        return self.isWasm() and self.role == .server;
    }

    /// No OS and no browser: firmware.
    pub inline fn isBareMetal(self: Platform) bool {
        return self.os == .freestanding and !self.isWasm();
    }

    /// Browser main thread: a client build that isn't a Worker (worker roots declare `zx_worker`).
    pub inline fn hasDom(self: Platform) bool {
        return self.isClient() and !@hasDecl(@import("root"), "zx_worker");
    }
};

/// The platform the code is running on, at comptime: `os` from the build target, `role` from the build's `role` option.
pub const platform: Platform = .{
    .os = switch (builtin.os.tag) {
        .freestanding => .freestanding,
        .wasi => .wasi,
        .linux => .linux,
        .macos => .macos,
        .windows => .windows,
        .ios => .ios,
        else => .other,
    },
    .role = switch (app_opts.role) {
        .server => .server,
        .client => .client,
    },
};
