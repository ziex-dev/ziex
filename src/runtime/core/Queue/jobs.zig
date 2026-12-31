const std = @import("std");
const zx = @import("../../../root.zig");
const func = @import("../../../util/func.zig");
const Queue = @import("../Queue.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zx_queue);

const supplied: []const type = &.{ Queue.Job, Io, Allocator };

const Envelope = struct {
    queue: []const u8,
    job: []const u8,
    args: std.json.Value,
};

pub fn encode(gpa: Allocator, comptime M: type, comptime job: anytype, args: Args(M, job)) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, .{
        .queue = @typeName(M),
        .job = comptime nameOf(M, job),
        .args = args,
    }, .{});
}

pub const Outcome = union(enum) {
    done,
    // The server is stopping.
    canceled,
    failed: Failure,

    pub const Failure = struct {
        err: anyerror,
        retry_after: Io.Duration,
        // It has used up `Options.retries`.
        last: bool,
    };
};

// Every `queue.zig` of the app, from the generated `__$app.zig`.
pub fn registered() type {
    const app = @import("app");
    return if (@hasDecl(app, "queues")) app.queues else struct {};
}

pub fn executeRegistered(gpa: Allocator, io: Io, id: []const u8, attempt: u32, body: []const u8) Outcome {
    return execute(registered(), gpa, io, id, attempt, body);
}

// `queues` has a declaration for each queue file.
pub fn execute(comptime queues: type, gpa: Allocator, io: Io, id: []const u8, attempt: u32, body: []const u8) Outcome {
    @setEvalBranchQuota(100_000);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const envelope = std.json.parseFromSliceLeaky(Envelope, arena, body, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("job {s} can't be read: {t}", .{ id, err });
        return failure(.{}, attempt, err);
    };
    inline for (@typeInfo(queues).@"struct".decl_names) |queue_name| {
        const M = @field(queues, queue_name);
        if (std.mem.eql(u8, @typeName(M), envelope.queue)) return executeIn(M, arena, io, id, attempt, envelope);
    }
    log.warn("{s}: no such queue, for its job {s}", .{ envelope.queue, envelope.job });
    return failure(.{}, attempt, error.UnknownJob);
}

fn executeIn(comptime M: type, arena: Allocator, io: Io, id: []const u8, attempt: u32, envelope: Envelope) Outcome {
    const options = comptime optionsOf(M);
    inline for (comptime names(M)) |name| {
        if (std.mem.eql(u8, name, envelope.job)) {
            var span = zx.telemetry.trace(io).start(name, .internal);
            defer span.end();
            span.set("queue.name", @typeName(M));
            span.set("queue.attempt", attempt);

            const job: Queue.Job = .{ .id = id, .attempt = attempt, .trace = span.trace() };
            call(@field(M, name), arena, io, job, envelope.args) catch |err| {
                if (err == error.Canceled) return .canceled;
                span.fail(err);
                const outcome = failure(options, attempt, err);
                logFailure(name, attempt, options, outcome.failed);
                return outcome;
            };
            return .done;
        }
    }
    log.warn("{s}: no such job: {s}", .{ envelope.queue, envelope.job });
    return failure(options, attempt, error.UnknownJob);
}

fn failure(options: Queue.Options, attempt: u32, err: anyerror) Outcome {
    return .{ .failed = .{
        .err = err,
        .retry_after = options.delayAfter(attempt),
        .last = attempt > options.retries,
    } };
}

fn logFailure(name: []const u8, attempt: u32, options: Queue.Options, failed: Outcome.Failure) void {
    if (comptime zx.platform.isWasmServer()) return log.warn("{s} failed on attempt {d}: {t}", .{ name, attempt, failed.err });
    if (failed.last) return log.warn("{s} failed on its last attempt ({d}): {t}", .{ name, attempt, failed.err });
    log.warn("{s} failed on attempt {d} of {d}: {t}; trying again in {f}", .{
        name, attempt, @as(u64, options.retries) + 1, failed.err, failed.retry_after,
    });
}

fn call(comptime f: anytype, arena: Allocator, io: Io, job: Queue.Job, args: std.json.Value) anyerror!void {
    const F = @TypeOf(f);
    const sent = try std.json.parseFromValueLeaky(Sent(F), arena, args, .{ .ignore_unknown_fields = true });
    return @call(.auto, f, func.args(F, .{ job, io, arena }, sent));
}

pub fn optionsOf(comptime M: type) Queue.Options {
    if (!@hasDecl(M, "options")) return .{};
    if (@TypeOf(M.options) != Queue.Options) @compileError("queue: declare options as `pub const options: zx.Queue.Options` in " ++ @typeName(M));
    return M.options;
}

pub fn allNameBinding(comptime queues: type) bool {
    return comptime for (@typeInfo(queues).@"struct".decl_names) |name| {
        if (optionsOf(@field(queues, name)).binding == null) break false;
    } else true;
}

pub fn checkRegistered(comptime M: type) void {
    if (zx.platform.role != .server) return;
    const app = @import("app");
    if (!@hasDecl(app, "queues")) return;
    @setEvalBranchQuota(100_000);
    for (@typeInfo(app.queues).@"struct".decl_names) |name| if (std.mem.eql(u8, @typeName(@field(app.queues, name)), @typeName(M))) return;
    @compileError("queue: " ++ @typeName(M) ++ " is never run: put its jobs in a file named `queue.zig` in the app");
}

fn names(comptime M: type) []const [:0]const u8 {
    return func.names(M, struct {
        fn keep(comptime _: []const u8, comptime F: type) bool {
            return problem(F) == null;
        }
    }.keep);
}

fn nameOf(comptime M: type, comptime job: anytype) []const u8 {
    @setEvalBranchQuota(100_000);
    for (@typeInfo(M).@"struct".decl_names) |name| {
        if (@TypeOf(@field(M, name)) != @TypeOf(job)) continue;
        if (&@field(M, name) == &job) return name;
    }
    @compileError("queue: not a `pub fn` of " ++ @typeName(M));
}

pub fn Args(comptime M: type, comptime job: anytype) type {
    const F = @TypeOf(job);
    if (@typeInfo(F) != .@"fn") @compileError("queue: pass a function of " ++ @typeName(M) ++ ", not " ++ @typeName(F));
    const name = nameOf(M, job);
    if (problem(F)) |why| @compileError("queue: `" ++ name ++ "` can't be a job: " ++ why);
    return Sent(F);
}

fn Sent(comptime F: type) type {
    return @Tuple(func.without(func.params(F), supplied));
}

fn problem(comptime F: type) ?[]const u8 {
    if (@typeInfo(F) != .@"fn") return "it isn't a function";
    const info = @typeInfo(F).@"fn";
    if (info.is_generic or info.attrs.varargs) return "its parameters need plain types, not `anytype` or `comptime`";
    const Result = info.return_type orelse return "its return type isn't known";
    if (func.Payload(Result) != void) return "nothing receives its result, so it must return `!void` or `void`";
    for (func.without(func.params(F), supplied)) |P| {
        if (!isStorable(P, &.{})) return "`" ++ @typeName(P) ++ "` can't be stored: pass an id or a copy of the data";
    }
    return null;
}

fn isStorable(comptime T: type, comptime parents: []const type) bool {
    for (parents) |parent| if (parent == T) return true;
    const inside = parents ++ .{T};
    return switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum" => true,
        .optional => |info| isStorable(info.child, inside),
        .array => |info| isStorable(info.child, inside),
        .pointer => |info| info.size == .slice and isStorable(info.child, inside),
        .@"struct" => |info| {
            if (@hasDecl(T, "jsonParseFromValue") and @hasDecl(T, "jsonStringify")) return true;
            for (info.field_types) |Field| if (!isStorable(Field, inside)) return false;
            return true;
        },
        .@"union" => |info| {
            if (@hasDecl(T, "jsonParseFromValue") and @hasDecl(T, "jsonStringify")) return true;
            if (info.tag_type == null) return false;
            for (info.field_types) |Field| if (Field != void and !isStorable(Field, inside)) return false;
            return true;
        },
        else => false,
    };
}
