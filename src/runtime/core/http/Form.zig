//! A submitted form in either encoding: `request.form()` on the server, or the
//! fields of a client action. `parse(T)` is the one decoder behind
//! `zx.server.Action.form(T)` and `zx.client.Action.form(T)`.
const Form = @This();

const std = @import("std");

const File = @import("File.zig");
const Transport = @import("Transport.zig");

const Allocator = std.mem.Allocator;

arena: Allocator,
source: Source,

pub const Source = union(enum) {
    // A request body, read through the server backend.
    urlencoded: Transport,
    multipart: Transport,
    // `[k1, v1, k2, v2, ...]`, from the browser's `FormData`.
    entries: []const []const u8,
};

/// One multipart field; `filename` is set for uploads.
pub const Part = struct {
    data: []const u8,
    filename: ?[]const u8 = null,
};

/// The first value of `name`. For an upload, the file's bytes.
pub fn get(self: Form, name: []const u8) ?[]const u8 {
    return switch (self.source) {
        .urlencoded => |t| t.reqFormGet(name),
        .multipart => |t| if (t.reqMultiGet(name)) |p| p.data else null,
        .entries => |entries| {
            var i: usize = 0;
            while (i + 1 < entries.len) : (i += 2) {
                if (std.mem.eql(u8, entries[i], name)) return entries[i + 1];
            }
            return null;
        },
    };
}

pub fn has(self: Form, name: []const u8) bool {
    return switch (self.source) {
        .urlencoded => |t| t.reqFormHas(name),
        .multipart => |t| t.reqMultiHas(name),
        .entries => self.get(name) != null,
    };
}

/// Every value of `name`, in `arena`, e.g. checkboxes sharing a name.
/// A URL-encoded body only gives the first.
pub fn getAll(self: Form, name: []const u8) []const []const u8 {
    switch (self.source) {
        .urlencoded => {
            const v = self.get(name) orelse return &.{};
            return self.arena.dupe([]const u8, &.{v}) catch &.{};
        },
        .multipart => |t| {
            const parts = t.reqMultiGetAll(name, self.arena) orelse return &.{};
            const out = self.arena.alloc([]const u8, parts.len) catch return &.{};
            for (parts, out) |p, *v| v.* = p.data;
            return out;
        },
        .entries => |entries| {
            var list: std.ArrayList([]const u8) = .empty;
            var i: usize = 0;
            while (i + 1 < entries.len) : (i += 2) {
                if (std.mem.eql(u8, entries[i], name)) list.append(self.arena, entries[i + 1]) catch return &.{};
            }
            return list.items;
        },
    }
}

/// The file uploaded as `name`; null without one or outside a multipart body.
pub fn file(self: Form, name: []const u8) ?File {
    const p = self.part(name) orelse return null;
    return File.fromBytes(p.data, p.filename orelse "", "");
}

/// The raw multipart field `name`, with its filename for an upload; null
/// outside a multipart body.
pub fn part(self: Form, name: []const u8) ?Part {
    return switch (self.source) {
        .multipart => |t| t.reqMultiGet(name),
        else => null,
    };
}

/// `name` as `T` (a string, bool, int or float); null when missing or invalid.
pub fn as(self: Form, name: []const u8, comptime T: type) ?T {
    const raw = self.get(name) orelse return null;
    return switch (@typeInfo(T)) {
        .bool => isTrue(raw),
        .int => std.fmt.parseInt(T, raw, 10) catch null,
        .float => std.fmt.parseFloat(T, raw) catch null,
        else => if (T == []const u8) raw else @compileError("Form.as: unsupported type " ++ @typeName(T)),
    };
}

/// Each field of `T` from the form field of the same name: strings, bools,
/// ints, floats, optionals, `[]const []const u8` for repeated fields and
/// `zx.http.File` / `?zx.http.File` for uploads. Missing or invalid values
/// take the zero value (`""`, `false`, `0`, `null`, an empty `File`).
pub fn parse(self: Form, comptime T: type) T {
    if (@typeInfo(T) != .@"struct") @compileError("Form.parse needs a struct, got " ++ @typeName(T));
    var result: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, F| {
        @field(result, name) = if (F == File)
            self.file(name) orelse File{}
        else if (F == ?File)
            self.file(name)
        else if (F == []const []const u8)
            self.getAll(name)
        else
            scalar(F, self.get(name));
    }
    return result;
}

fn scalar(comptime T: type, raw: ?[]const u8) T {
    return switch (@typeInfo(T)) {
        .optional => |o| scalar(o.child, raw orelse return null),
        .bool => if (raw) |v| isTrue(v) else false,
        .int => std.fmt.parseInt(T, raw orelse return 0, 10) catch 0,
        .float => std.fmt.parseFloat(T, raw orelse return 0) catch 0,
        else => if (T == []const u8) raw orelse "" else @compileError("Form.parse: unsupported field type " ++ @typeName(T)),
    };
}

fn isTrue(v: []const u8) bool {
    return std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "on");
}
