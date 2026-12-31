const std = @import("std");

// The functions of `M` that `keep` accepts, given each one's name and type.
pub fn names(comptime M: type, comptime keep: fn (comptime []const u8, comptime type) bool) []const [:0]const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var out: []const [:0]const u8 = &.{};
        for (@typeInfo(M).@"struct".decl_names) |name| {
            const F = @TypeOf(@field(M, name));
            if (@typeInfo(F) == .@"fn" and keep(name, F)) out = out ++ .{name};
        }
        const final: [out.len][:0]const u8 = out[0..out.len].*;
        break :blk &final;
    };
}

pub fn params(comptime F: type) []const type {
    return comptime blk: {
        const info = @typeInfo(F).@"fn";
        var types: [info.param_types.len]type = undefined;
        for (info.param_types, &types) |P, *T| T.* = P orelse @compileError("`" ++ @typeName(F) ++ "` has a generic parameter");
        const final = types;
        break :blk &final;
    };
}

pub fn without(comptime types: []const type, comptime left_out: []const type) []const type {
    return comptime blk: {
        var out: []const type = &.{};
        for (types) |T| {
            if (std.mem.indexOfScalar(type, left_out, T) == null) out = out ++ .{T};
        }
        const final: [out.len]type = out[0..out.len].*;
        break :blk &final;
    };
}

// Arguments for `F`: a parameter whose type is in `supplied` gets that value, the others get `sent` in order.
pub fn args(comptime F: type, supplied: anytype, sent: anytype) std.meta.ArgsTuple(F) {
    var out: std.meta.ArgsTuple(F) = undefined;
    comptime var next = 0;
    inline for (comptime params(F), 0..) |P, i| {
        if (comptime indexOf(@TypeOf(supplied), P)) |at| {
            out[i] = supplied[at];
        } else {
            out[i] = sent[next];
            next += 1;
        }
    }
    return out;
}

pub fn find(comptime T: type, tuple: anytype) ?T {
    const at = (comptime indexOf(@TypeOf(tuple), T)) orelse return null;
    return tuple[at];
}

fn indexOf(comptime Tuple: type, comptime T: type) ?usize {
    return for (@typeInfo(Tuple).@"struct".field_types, 0..) |Field, i| {
        if (Field == T) break i;
    } else null;
}

pub fn Payload(comptime R: type) type {
    return switch (@typeInfo(R)) {
        .error_union => |info| info.payload,
        else => R,
    };
}
