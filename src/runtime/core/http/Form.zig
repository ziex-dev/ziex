//! A submitted form in either encoding: `request.form()` on the server, or the
//! fields of a client action. `parse(T)` is the one decoder behind
//! `zx.server.Action.form(T)` and `zx.client.Action.form(T)`.
const Form = @This();

const std = @import("std");

const File = @import("File.zig");
const http = @import("../http.zig");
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
        .urlencoded => |t| t.reqFieldGet(name),
        .multipart => |t| if (t.reqPartGet(name)) |p| p.data else null,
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
        .urlencoded => |t| t.reqFieldHas(name),
        .multipart => |t| t.reqPartHas(name),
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
            const parts = t.reqPartGetAll(name, self.arena) orelse return &.{};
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
        .multipart => |t| t.reqPartGet(name),
        else => null,
    };
}

// `Form{ name: "a" }`; a request body can't be listed, so only its encoding.
pub fn format(self: Form, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const entries = switch (self.source) {
        .entries => |e| e,
        else => return w.print("Form{{ {t} }}", .{self.source}),
    };
    try w.writeAll("Form{");
    var i: usize = 0;
    while (i + 1 < entries.len) : (i += 2) {
        try w.print("{s} {s}: \"{s}\"", .{ if (i > 0) "," else "", entries[i], entries[i + 1] });
    }
    try w.writeAll(if (i > 0) " }" else "}");
}

/// `name` as `T`; see `zx.http.parseValue`.
pub fn as(self: Form, name: []const u8, comptime T: type) ?T {
    return http.parseValue(T, self.get(name) orelse return null);
}

/// Each field of `T` from the form field of the same name, decoded with
/// `zx.http.parseValue`; also optionals, `[]const []const u8` for repeated
/// fields and `zx.http.File` / `?zx.http.File` for uploads. A missing or
/// invalid value takes the field's default, else `null`, `""`, `false` or `0`.
pub fn parse(self: Form, comptime T: type) T {
    if (@typeInfo(T) != .@"struct") @compileError("Form.parse needs a struct, got " ++ @typeName(T));
    const info = @typeInfo(T).@"struct";
    var result: T = undefined;
    inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        @field(result, name) = if (F == File)
            self.file(name) orelse File{}
        else if (F == ?File)
            self.file(name)
        else if (F == []const []const u8)
            self.getAll(name)
        else
            self.field(F, name) orelse comptime attrs.defaultValue(F) orelse zero(F, name);
    }
    return result;
}

fn field(self: Form, comptime F: type, name: []const u8) ?F {
    const raw = self.get(name) orelse return null;
    return switch (@typeInfo(F)) {
        .optional => |o| if (http.parseValue(o.child, raw)) |v| v else null,
        else => http.parseValue(F, raw),
    };
}

fn zero(comptime F: type, comptime name: []const u8) F {
    if (F == []const u8) return "";
    return switch (@typeInfo(F)) {
        .optional => null,
        .bool => false,
        .int, .float => 0,
        else => @compileError("Form.parse: give `" ++ name ++ "` a default or make it optional"),
    };
}
