// JSON (de)serialization with snake_case Zig fields mapped to camelCase keys.
const std = @import("std");
const json = std.json;

pub fn key(comptime name: []const u8) []const u8 {
    comptime {
        var out: [name.len]u8 = undefined;
        var len: usize = 0;
        var upper = false;
        for (name) |c| {
            if (c == '_' and len > 0) {
                upper = true;
                continue;
            }
            out[len] = if (upper) std.ascii.toUpper(c) else c;
            upper = false;
            len += 1;
        }
        const final = out[0..len].*;
        return &final;
    }
}

// Usage inside a struct: `const camel = camel_json.Camel(@This());` then
// `pub const jsonStringify = camel.stringify;` and, for parsing,
// `pub const jsonParse = camel.parse; pub const jsonParseFromValue = camel.parseFromValue;`.
pub fn Camel(comptime T: type) type {
    return CamelWith(T, .{});
}

// Like `Camel`, with explicit keys for fields the rule can't produce,
// e.g. `.{ .client_data_json = "clientDataJSON" }`.
pub fn CamelWith(comptime T: type, comptime overrides: anytype) type {
    const info = @typeInfo(T).@"struct";
    return struct {
        fn fieldKey(comptime name: []const u8) []const u8 {
            return if (@hasField(@TypeOf(overrides), name)) @field(overrides, name) else key(name);
        }

        pub fn stringify(self: T, jw: anytype) !void {
            try jw.beginObject();
            inline for (info.field_names, info.field_types) |name, F| {
                const value = @field(self, name);
                const skip = @typeInfo(F) == .optional and value == null and !jw.options.emit_null_optional_fields;
                if (!skip) {
                    try jw.objectField(comptime fieldKey(name));
                    try jw.write(value);
                }
            }
            try jw.endObject();
        }

        pub fn parse(allocator: std.mem.Allocator, source: anytype, options: json.ParseOptions) json.ParseError(@TypeOf(source.*))!T {
            const value = try json.innerParse(json.Value, allocator, source, options);
            return parseFromValue(allocator, value, options);
        }

        pub fn parseFromValue(allocator: std.mem.Allocator, source: json.Value, options: json.ParseOptions) json.ParseFromValueError!T {
            if (source != .object) return error.UnexpectedToken;
            const obj = source.object;
            var result: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                if (obj.get(comptime fieldKey(name))) |v| {
                    @field(result, name) = try json.innerParseFromValue(F, allocator, v, options);
                } else if (comptime attrs.defaultValue(F)) |d| {
                    @field(result, name) = d;
                } else return error.MissingField;
            }
            if (!options.ignore_unknown_fields) {
                var it = obj.iterator();
                outer: while (it.next()) |entry| {
                    inline for (info.field_names) |name| {
                        if (std.mem.eql(u8, entry.key_ptr.*, comptime fieldKey(name))) continue :outer;
                    }
                    return error.UnknownField;
                }
            }
            return result;
        }
    };
}

test key {
    try std.testing.expectEqualStrings("readOnlyHint", comptime key("read_only_hint"));
    try std.testing.expectEqualStrings("name", comptime key("name"));
}

test "round trip" {
    const S = struct {
        is_error: bool = false,
        input_schema: ?[]const u8 = null,
        client_data_json: []const u8 = "",
        const camel = CamelWith(@This(), .{ .client_data_json = "clientDataJSON" });
        pub const jsonStringify = camel.stringify;
        pub const jsonParse = camel.parse;
        pub const jsonParseFromValue = camel.parseFromValue;
    };
    const gpa = std.testing.allocator;
    const out = try json.Stringify.valueAlloc(gpa, S{ .is_error = true }, .{ .emit_null_optional_fields = false });
    defer gpa.free(out);
    try std.testing.expectEqualStrings("{\"isError\":true,\"clientDataJSON\":\"\"}", out);

    const parsed = try json.parseFromSlice(S, gpa, "{\"isError\":true,\"inputSchema\":\"x\",\"clientDataJSON\":\"c\",\"extra\":1}", .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expect(parsed.value.is_error);
    try std.testing.expectEqualStrings("x", parsed.value.input_schema.?);
    try std.testing.expectEqualStrings("c", parsed.value.client_data_json);
}
