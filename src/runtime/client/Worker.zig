// Calls a module's `pub fn`s in a browser Worker. `self`, allocators and `Io` aren't sent:
// each side has its own, and the caller's allocator owns the result.
const std = @import("std");
const zx = @import("../../root.zig");
const host = @import("../wasm/imports.zig");
const js = @import("js.zig");

pub const codec = @import("Worker/codec.zig");
pub const name = @import("Worker/name.zig");

const Allocator = std.mem.Allocator;

pub const Error = error{
    // No JSPI or worker support, or the wasm didn't load.
    WorkerUnavailable,
    // The worker's console has the error; the next call tries again.
    WorkerInitFailed,
    WorkerFailed,
    OutOfMemory,
};

pub const Options = struct {
    instances: Instances = .per_tab,

    pub const Instances = enum(u32) {
        per_tab = 0,
        // One for the whole origin. A call can run twice if its tab closes before replying.
        one = 1,
    };
};

fn optionsOf(comptime M: type) Options {
    if (!@hasDecl(M, "options")) return .{};
    if (@TypeOf(M.options) != Options) @compileError("worker: declare options as `pub const options: zx.client.Worker.Options` in " ++ @typeName(M));
    return M.options;
}

const is_remote = zx.platform.hasDom();

pub fn of(comptime M: type) @TypeOf(if (is_remote) proxy(M, assetUrl(M)) else direct(M)) {
    return if (is_remote) proxy(M, assetUrl(M)) else direct(M);
}

fn assetUrl(comptime M: type) []const u8 {
    return @import("zx_worker_assets").href(@typeName(M));
}

pub fn preload(comptime M: type) zx.Component {
    const assets = @import("zx_worker_assets");
    if (!assets.built) return .none;
    const attributes = comptime blk: {
        var list: []const zx.Element.Attribute = &.{
            .{ .name = "rel", .value = preload_rel },
            .{ .name = "href", .value = assets.href(@typeName(M)) },
        };
        if (optionsOf(M).instances == .one) list = list ++ .{zx.Element.Attribute{ .name = "data-instances", .value = "one" }};
        break :blk list;
    };
    return .{ .element = .{ .tag = .link, .attributes = attributes } };
}

// Read by `startPreloaded` in `pkg/ziex/src/wasm/worker.ts`.
const preload_rel = "zx-worker";

// Reply: one status byte, then the encoded result or the error's name.
const status_ok: u8 = 0;
const status_error: u8 = 1;
const status_failed: u8 = 2;

// `initFailed` in `worker.ts`.
const init_failed: i32 = -3;

pub fn functions(comptime M: type) []const [:0]const u8 {
    return comptime blk: {
        var out: []const [:0]const u8 = &.{};
        for (@typeInfo(M).@"struct".decl_names) |decl| {
            if (std.mem.eql(u8, decl, "init") or std.mem.eql(u8, decl, "deinit")) continue;
            const info = @typeInfo(@TypeOf(@field(M, decl)));
            if (info != .@"fn" or info.@"fn".is_generic) continue;
            out = out ++ .{decl};
        }
        const final: [out.len][:0]const u8 = out[0..out.len].*;
        break :blk &final;
    };
}

fn indexOf(comptime M: type, comptime n: [:0]const u8) u32 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        for (functions(M), 0..) |f, i| {
            if (std.mem.eql(u8, f, n)) break :blk i;
        } else unreachable;
    };
}

fn paramTypes(comptime F: type) []const type {
    return comptime blk: {
        const info = @typeInfo(F).@"fn";
        var params: [info.param_types.len]type = undefined;
        for (info.param_types, &params) |p, *out| out.* = p orelse @compileError("worker: generic parameter");
        const final = params;
        break :blk &final;
    };
}

fn takesSelf(comptime M: type, comptime F: type) bool {
    const params = paramTypes(F);
    return params.len > 0 and (params[0] == *M or params[0] == *const M or params[0] == M);
}

fn callParams(comptime M: type, comptime F: type) []const type {
    return paramTypes(F)[if (takesSelf(M, F)) 1 else 0..];
}

fn takes(comptime F: type, comptime T: type) bool {
    return comptime for (paramTypes(F)) |P| {
        if (P == T) break true;
    } else false;
}

fn isSent(comptime T: type) bool {
    return T != Allocator and T != std.Io;
}

fn find(comptime T: type, args: anytype) ?T {
    inline for (args) |arg| if (@TypeOf(arg) == T) return arg;
    return null;
}

fn Payload(comptime R: type) type {
    return switch (@typeInfo(R)) {
        .error_union => |eu| eu.payload,
        else => R,
    };
}

// `!T` can't be allowed: listing its errors would compile the worker's body into the page.
fn ErrorSet(comptime F: type) type {
    const Own = if (takes(F, std.Io)) Error || std.Io.Cancelable else Error;
    return switch (@typeInfo(@typeInfo(F).@"fn".return_type.?)) {
        .error_union => |eu| eu.error_set || Own,
        else => Own,
    };
}

fn checkErrors(comptime M: type, comptime n: [:0]const u8) void {
    const R = @typeInfo(@TypeOf(@field(M, n))).@"fn".return_type.?;
    if (@typeInfo(R) != .error_union or !isUnlisted(@typeInfo(R).error_union.error_set)) return;
    @compileError("worker: `" ++ n ++ "` in " ++ @typeName(M) ++ " must name its errors, for the page to know them, e.g. `error{SaveFailed}!T` instead of `!T` or `anyerror!T`");
}

fn isUnlisted(comptime E: type) bool {
    return E == anyerror or std.mem.startsWith(u8, @typeName(E), "@typeInfo(");
}

fn Result(comptime F: type) type {
    return ErrorSet(F)!Payload(@typeInfo(F).@"fn".return_type.?);
}

fn errorNamed(comptime E: type, err_name: []const u8) E {
    inline for (@typeInfo(E).error_set.error_names.?) |e| {
        if (std.mem.eql(u8, e, err_name)) return @field(E, e);
    }
    return error.WorkerFailed;
}

fn CallFn(comptime M: type, comptime n: [:0]const u8) type {
    @setEvalBranchQuota(100_000);
    checkErrors(M, n);
    const F = @TypeOf(@field(M, n));
    return @TypeOf(makeFn(callParams(M, F), Result(F), struct {}));
}

fn makeFn(comptime params: []const type, comptime R: type, comptime Impl: type) switch (params.len) {
    0 => fn () R,
    1 => fn (params[0]) R,
    2 => fn (params[0], params[1]) R,
    3 => fn (params[0], params[1], params[2]) R,
    4 => fn (params[0], params[1], params[2], params[3]) R,
    5 => fn (params[0], params[1], params[2], params[3], params[4]) R,
    6 => fn (params[0], params[1], params[2], params[3], params[4], params[5]) R,
    else => @compileError("worker: functions take at most 6 parameters"),
} {
    const P = params;
    return switch (P.len) {
        0 => struct {
            fn f() R {
                return Impl.call(.{});
            }
        }.f,
        1 => struct {
            fn f(a: P[0]) R {
                return Impl.call(.{a});
            }
        }.f,
        2 => struct {
            fn f(a: P[0], b: P[1]) R {
                return Impl.call(.{ a, b });
            }
        }.f,
        3 => struct {
            fn f(a: P[0], b: P[1], c: P[2]) R {
                return Impl.call(.{ a, b, c });
            }
        }.f,
        4 => struct {
            fn f(a: P[0], b: P[1], c: P[2], d: P[3]) R {
                return Impl.call(.{ a, b, c, d });
            }
        }.f,
        5 => struct {
            fn f(a: P[0], b: P[1], c: P[2], d: P[3], e: P[4]) R {
                return Impl.call(.{ a, b, c, d, e });
            }
        }.f,
        6 => struct {
            fn f(a: P[0], b: P[1], c: P[2], d: P[3], e: P[4], g: P[5]) R {
                return Impl.call(.{ a, b, c, d, e, g });
            }
        }.f,
        else => unreachable,
    };
}

fn Handle(comptime M: type, comptime value: fn (comptime [:0]const u8) *const anyopaque) type {
    @setEvalBranchQuota(100_000);
    const names = functions(M);
    var types: [names.len]type = undefined;
    var attrs: [names.len]std.lang.Type.Struct.FieldAttributes = undefined;
    for (names, &types, &attrs) |n, *t, *a| {
        t.* = CallFn(M, n);
        a.* = .{ .@"comptime" = true, .default_value_ptr = value(n) };
    }
    const final_types = types;
    const final_attrs = attrs;
    if (M != void) return @Struct(.auto, null, names, &final_types, &final_attrs);
    // For ZLS, which can't evaluate `@Struct`: the LSP gives it `M` with the functions as fields.
    return M;
}

pub fn direct(comptime M: type) Handle(M, struct {
    fn value(comptime n: [:0]const u8) *const anyopaque {
        return &directFn(M, n);
    }
}.value) {
    return .{};
}

fn directFn(comptime M: type, comptime n: [:0]const u8) CallFn(M, n) {
    @setEvalBranchQuota(100_000);
    const F = @TypeOf(@field(M, n));
    return makeFn(callParams(M, F), Result(F), struct {
        fn call(args: anytype) Result(F) {
            const I = Instance(M);
            const io = find(std.Io, args) orelse zx.io.default();
            // One call at a time, as in a worker.
            if (comptime hasState(M)) {
                if (comptime takes(F, std.Io)) try I.mutex.lock(io) else I.mutex.lockUncancelable(io);
            }
            defer if (comptime hasState(M)) I.mutex.unlock(io);
            if (comptime hasState(M)) I.start(io) catch |err| {
                std.log.err("worker init: {t}", .{err});
                return error.WorkerInitFailed;
            };

            var all: std.meta.ArgsTuple(F) = undefined;
            const skip = comptime @intFromBool(takesSelf(M, F));
            if (skip == 1) all[0] = I.self(@TypeOf(all[0]));
            inline for (args, 0..) |arg, i| all[i + skip] = arg;
            return @call(.auto, @field(M, n), all);
        }
    });
}

fn hasState(comptime M: type) bool {
    if (@hasDecl(M, "init")) return true;
    return comptime for (functions(M)) |n| {
        if (takesSelf(M, @TypeOf(@field(M, n)))) break true;
    } else false;
}

fn Instance(comptime M: type) type {
    return struct {
        var value: M = undefined;
        var is_ready = false;
        var mutex: std.Io.Mutex = .init;

        fn start(io: std.Io) !void {
            if (is_ready) return;
            if (comptime @hasDecl(M, "init")) {
                const F = @TypeOf(M.init);
                var args: std.meta.ArgsTuple(F) = undefined;
                inline for (comptime paramTypes(F), 0..) |P, i| args[i] = switch (P) {
                    Allocator => zx.allocator,
                    std.Io => io,
                    else => @compileError("worker: init takes a std.mem.Allocator and a std.Io, not " ++ @typeName(P)),
                };
                const result = @call(.auto, M.init, args);
                const made = if (@typeInfo(@TypeOf(result)) == .error_union) try result else result;
                value = switch (@TypeOf(made)) {
                    M => made,
                    void => defaults(),
                    else => @compileError("worker: init returns " ++ @typeName(M) ++ " or nothing"),
                };
            } else value = defaults();
            is_ready = true;
        }

        fn defaults() M {
            const info = @typeInfo(M).@"struct";
            inline for (info.field_names, info.field_attrs) |field, attr| {
                if (attr.default_value_ptr == null) @compileError("worker: " ++ @typeName(M) ++ " needs `pub fn init` to return it, as `" ++ field ++ "` has no default");
            }
            return .{};
        }

        fn self(comptime Self: type) Self {
            return if (Self == M) value else &value;
        }
    };
}

pub fn proxy(comptime M: type, comptime url: []const u8) Handle(M, struct {
    fn value(comptime n: [:0]const u8) *const anyopaque {
        return &proxyFn(M, url, n);
    }
}.value) {
    return .{};
}

fn proxyFn(comptime M: type, comptime url: []const u8, comptime n: [:0]const u8) CallFn(M, n) {
    @setEvalBranchQuota(100_000);
    const F = @TypeOf(@field(M, n));
    return makeFn(callParams(M, F), Result(F), struct {
        fn call(args: anytype) Result(F) {
            const io = find(std.Io, args) orelse zx.io.Web.io();
            if (comptime takes(F, std.Io)) try io.checkCancel();

            var aw: std.Io.Writer.Allocating = .init(zx.allocator);
            defer aw.deinit();
            inline for (args) |arg| {
                if (comptime isSent(@TypeOf(arg))) codec.encode(&aw.writer, arg) catch return error.OutOfMemory;
            }

            const pending = try zx.allocator.create(Pending);
            pending.* = .{};
            const cb = js.Callback.bind(pending, Pending.onReply, .{ .once = true });
            const rc = host.call(.worker_post, .{ url, comptime indexOf(M, n), aw.written(), cb.id, @backingInt(comptime optionsOf(M).instances) });
            if (rc < 0) {
                cb.release();
                zx.allocator.destroy(pending);
                return failure(rc);
            }
            if (comptime takes(F, std.Io)) {
                pending.done.wait(io) catch |err| {
                    // The worker still finishes the call; its reply frees `pending`.
                    if (!pending.done.isSet()) pending.is_abandoned = true else pending.destroy();
                    return err;
                };
            } else pending.done.waitUncancelable(io);
            defer pending.destroy();

            const reply = switch (pending.reply) {
                .bytes => |bytes| bytes,
                .code => |code| return failure(code),
                .out_of_memory => return error.OutOfMemory,
            };
            return decodeReply(F, n, reply, find(Allocator, args) orelse .failing);
        }
    });
}

// On the heap: the reply can come after a canceled caller is gone.
const Pending = struct {
    done: std.Io.Event = .unset,
    is_abandoned: bool = false,
    reply: union(enum) { bytes: []u8, code: i32, out_of_memory } = .{ .code = 0 },

    fn onReply(self: *Pending, args: []const js.Value) void {
        if (self.is_abandoned) return self.destroy();
        self.reply = read(if (args.len > 0) args[0] else .undefined);
        self.done.set(zx.io.Web.io());
    }

    fn read(v: js.Value) @FieldType(Pending, "reply") {
        if (v.typeOf() == .number) return .{ .code = @intFromFloat(v.float() catch 0) };
        return .{ .bytes = v.bytesAlloc(zx.allocator) catch return .out_of_memory };
    }

    fn destroy(self: *Pending) void {
        if (self.reply == .bytes) zx.allocator.free(self.reply.bytes);
        zx.allocator.destroy(self);
    }
};

fn failure(code: i32) Error {
    return switch (code) {
        host.unsupported => error.WorkerUnavailable,
        init_failed => error.WorkerInitFailed,
        else => error.WorkerFailed,
    };
}

fn decodeReply(comptime F: type, comptime n: []const u8, reply: []const u8, allocator: Allocator) Result(F) {
    const T = Payload(@typeInfo(F).@"fn".return_type.?);
    if (comptime !takes(F, Allocator) and !codec.isPlain(T))
        @compileError("worker: " ++ n ++ " returns pointers, so it must take a std.mem.Allocator");
    if (reply.len == 0) return error.WorkerFailed;
    switch (reply[0]) {
        status_ok => {
            var r = std.Io.Reader.fixed(reply[1..]);
            return codec.decode(T, &r, allocator) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.WorkerFailed,
            };
        },
        status_error => return errorNamed(ErrorSet(F), reply[1..]),
        else => return error.WorkerFailed,
    }
}

pub fn serve(comptime M: type) void {
    _ = optionsOf(M);
    @export(&Server(M).init, .{ .name = "__zx_worker_init" });
    @export(&Server(M).call, .{ .name = "__zx_worker_call" });
}

pub fn Server(comptime M: type) type {
    return struct {
        pub fn init() callconv(.c) i32 {
            if (comptime !hasState(M)) return 0;
            Instance(M).start(zx.io.default()) catch |err| {
                std.log.err("worker init: {t}", .{err});
                return -1;
            };
            return 0;
        }

        pub fn call(index: u32, ptr: [*]const u8, len: usize, out: *[*]u8) callconv(.c) i32 {
            var arena: std.heap.ArenaAllocator = .init(zx.allocator);
            defer arena.deinit();
            var aw: std.Io.Writer.Allocating = .init(host.allocator);
            defer aw.deinit();
            dispatch(index, ptr[0..len], arena.allocator(), &aw.writer) catch return -1;
            const reply = aw.toOwnedSlice() catch return -1;
            out.* = reply.ptr;
            return @intCast(reply.len);
        }

        fn dispatch(index: u32, input: []const u8, arena: Allocator, w: *std.Io.Writer) !void {
            inline for (comptime functions(M), 0..) |n, i| if (i == index) {
                const f = @field(M, n);
                const F = @TypeOf(f);
                var args: std.meta.ArgsTuple(F) = undefined;
                var r = std.Io.Reader.fixed(input);
                inline for (comptime paramTypes(F), 0..) |P, a| {
                    args[a] = if (comptime a == 0 and takesSelf(M, F))
                        Instance(M).self(P)
                    else if (P == Allocator)
                        arena
                    else if (P == std.Io)
                        zx.io.default()
                    else
                        codec.decode(P, &r, arena) catch {
                            try w.writeByte(status_failed);
                            return;
                        };
                }
                const result = @call(.auto, f, args);
                if (@typeInfo(@TypeOf(result)) == .error_union) {
                    const value = result catch |err| {
                        try w.writeByte(status_error);
                        try w.writeAll(@errorName(err));
                        return;
                    };
                    try w.writeByte(status_ok);
                    try codec.encode(w, value);
                } else {
                    try w.writeByte(status_ok);
                    try codec.encode(w, result);
                }
                return;
            };
            try w.writeByte(status_failed);
        }
    };
}

test {
    _ = codec;
    _ = name;
}
