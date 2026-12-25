//! Values bound to a handler with `hooks.bind(f, .{...})`, passed after the event.
//!
//! On the wire each bound arg takes one slot, a `zx.States(T)` one per field.
//! States travel both ways, a `zx.State(T).Setter` only back; other values only to the server.

const std = @import("std");
const zx = @import("../../../root.zig");

const EventHandler = @import("../EventHandler.zig");

const Allocator = std.mem.Allocator;
const zxon = zx.util.zxon;

/// `T` when `A` is `*zx.State(T)`.
pub fn StateValue(comptime A: type) ?type {
    const p = switch (@typeInfo(A)) {
        .pointer => |p| p,
        else => return null,
    };
    if (p.size != .one or @typeInfo(p.child) != .@"struct" or !@hasDecl(p.child, "ValueType")) return null;
    const T = p.child.ValueType;
    return if (A == *zx.State(T)) T else null;
}

/// `T` when `A` is `zx.State(T).Setter`.
pub fn SetterValue(comptime A: type) ?type {
    if (@typeInfo(A) != .@"struct" or !@hasField(A, "state")) return null;
    const T = StateValue(@FieldType(A, "state")) orelse return null;
    return if (A == zx.State(T).Setter) T else null;
}

/// Whether `A` is a `zx.States(T)`: a struct of `*zx.State` fields.
pub fn isStates(comptime A: type) bool {
    const s = switch (@typeInfo(A)) {
        .@"struct" => |s| s,
        else => return false,
    };
    if (s.is_tuple or s.field_types.len == 0) return false;
    for (s.field_types) |F| if (StateValue(F) == null) return false;
    return true;
}

/// Whether `A` holds state, so a server handler can change it.
pub fn isStateArg(comptime A: type) bool {
    return StateValue(A) != null or SetterValue(A) != null or isStates(A);
}

/// The params of `F` from `start` on, as a tuple.
pub fn Rest(comptime F: type, comptime start: usize) type {
    const params = @typeInfo(F).@"fn".param_types;
    var types: [params.len - start]type = undefined;
    for (params[start..], &types) |P, *T| T.* = P orelse @compileError("bound handler params can't be `anytype`");
    return @Tuple(&types);
}

/// `args` as `R`, in `allocator`; a compile error when they don't fit the handler.
pub fn pack(allocator: Allocator, comptime R: type, comptime Handler_: type, args: anytype) *const R {
    const n = @typeInfo(R).@"struct".field_types.len;
    const given = @typeInfo(@TypeOf(args)).@"struct".field_types.len;
    if (given != n) @compileError(std.fmt.comptimePrint(
        "`{s}` takes {d} bound arg(s) after the event, got {d}",
        .{ @typeName(Handler_), n, given },
    ));
    const r = allocator.create(R) catch @panic("OOM");
    inline for (@typeInfo(R).@"struct".field_types, 0..) |A, i| {
        // A state is bound as itself; the handler's param makes it a setter.
        r[i] = if (comptime SetterValue(A) != null and @TypeOf(args[i]) != A) .{ .state = args[i] } else args[i];
    }
    return r;
}

/// Client side: what to send for each slot of `rest`, and where to apply replies.
pub fn collect(allocator: Allocator, comptime R: type, rest: *const R) []const EventHandler.Bound {
    if (zx.platform.role != .client) return &.{};
    const types = @typeInfo(R).@"struct".field_types;
    const n = comptime blk: {
        var sum: usize = 0;
        for (types) |A| sum += width(A);
        break :blk sum;
    };
    const out = allocator.alloc(EventHandler.Bound, n) catch @panic("OOM");
    var k: usize = 0;
    inline for (types, 0..) |A, i| {
        if (comptime StateValue(A) != null) {
            out[k] = stateBound(rest[i]);
            k += 1;
        } else if (comptime SetterValue(A) != null) {
            out[k] = stateBound(rest[i].state);
            out[k].encode = &encodeNothing;
            k += 1;
        } else if (comptime isStates(A)) {
            inline for (@typeInfo(A).@"struct".field_names) |name| {
                out[k] = stateBound(@field(rest[i], name));
                k += 1;
            }
        } else {
            out[k] = .{ .ptr = @ptrCast(@constCast(&rest[i])), .encode = &Encode(A).f };
            k += 1;
        }
    }
    return out;
}

fn width(comptime A: type) usize {
    if (!isStates(A)) return 1;
    return @typeInfo(A).@"struct".field_types.len;
}

fn stateBound(s: anytype) EventHandler.Bound {
    const S = @typeInfo(@TypeOf(s)).pointer.child;
    return .{ .ptr = @ptrCast(s), .encode = &S.encode, .apply = &S.apply };
}

fn encodeNothing(_: Allocator, _: *anyopaque) []const u8 {
    return "null";
}

fn Encode(comptime A: type) type {
    return struct {
        fn f(a: Allocator, ptr: *anyopaque) []const u8 {
            const v: *const A = @ptrCast(@alignCast(ptr));
            var aw = std.Io.Writer.Allocating.init(a);
            zxon.serialize(v.*, &aw.writer, .{}) catch return "null";
            return aw.written();
        }
    };
}

/// Server side: calls `handler` with `first` and its bound args decoded from
/// `inputs`. Returns the reply body, `[[slot, value], ...]` for the states it
/// changed, or null when none changed.
pub fn call(comptime handler: anytype, first: anytype, arena: Allocator, inputs: []const zxon.Raw) ?[]u8 {
    const F = @TypeOf(handler);
    const params = @typeInfo(F).@"fn".param_types;
    var args: std.meta.ArgsTuple(F) = undefined;
    args[0] = first;
    var slot: usize = 0;
    inline for (1..params.len) |i| args[i] = decode(params[i].?, arena, inputs, &slot);

    @call(.auto, handler, args);

    var changes: std.ArrayList(EventHandler.StateChange) = .empty;
    slot = 0;
    inline for (1..params.len) |i| diff(params[i].?, args[i], arena, inputs, &slot, &changes) catch return null;
    if (changes.items.len == 0) return null;
    var aw = std.Io.Writer.Allocating.init(arena);
    zxon.serialize(changes.items, &aw.writer, .{}) catch return null;
    return aw.written();
}

fn decode(comptime A: type, arena: Allocator, inputs: []const zxon.Raw, slot: *usize) A {
    if (comptime StateValue(A)) |T| {
        const cell = arena.create(zx.State(T)) catch @panic("OOM");
        cell.* = .init(parse(T, arena, inputs, slot), "");
        return cell;
    }
    if (comptime SetterValue(A)) |T| {
        slot.* += 1;
        const cell = arena.create(zx.State(T)) catch @panic("OOM");
        cell.* = .init(undefined, "");
        const is_set = arena.create(bool) catch @panic("OOM");
        is_set.* = false;
        return .{ .state = cell, .is_set = is_set };
    }
    if (comptime isStates(A)) {
        var s: A = undefined;
        inline for (@typeInfo(A).@"struct".field_names, @typeInfo(A).@"struct".field_types) |name, F|
            @field(s, name) = decode(F, arena, inputs, slot);
        return s;
    }
    return parse(A, arena, inputs, slot);
}

fn parse(comptime T: type, arena: Allocator, inputs: []const zxon.Raw, slot: *usize) T {
    const i = slot.*;
    slot.* += 1;
    if (i < inputs.len) {
        if (zxon.parse(T, arena, inputs[i].bytes, .{})) |v| return v else |_| {}
    }
    return std.mem.zeroes(T);
}

fn diff(
    comptime A: type,
    a: A,
    arena: Allocator,
    inputs: []const zxon.Raw,
    slot: *usize,
    changes: *std.ArrayList(EventHandler.StateChange),
) !void {
    if (comptime StateValue(A) != null) {
        const i = slot.*;
        slot.* += 1;
        var aw = std.Io.Writer.Allocating.init(arena);
        try zxon.serialize(a.value, &aw.writer, .{});
        if (i < inputs.len and std.mem.eql(u8, aw.written(), inputs[i].bytes)) return;
        try changes.append(arena, .{ .index = @intCast(i), .value = .{ .bytes = aw.written() } });
    } else if (comptime SetterValue(A) != null) {
        const i = slot.*;
        slot.* += 1;
        if (!a.is_set.?.*) return;
        var aw = std.Io.Writer.Allocating.init(arena);
        try zxon.serialize(a.state.value, &aw.writer, .{});
        try changes.append(arena, .{ .index = @intCast(i), .value = .{ .bytes = aw.written() } });
    } else if (comptime isStates(A)) {
        inline for (@typeInfo(A).@"struct".field_names, @typeInfo(A).@"struct".field_types) |name, F|
            try diff(F, @field(a, name), arena, inputs, slot, changes);
    } else slot.* += 1;
}
