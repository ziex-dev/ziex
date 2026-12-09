const std = @import("std");
const camel_json = @import("../../../util/camel_json.zig");

pub const stringify_opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

pub fn stringify(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, stringify_opts);
}

// Embeds pre-serialized JSON as a value (not a string).
pub const RawJson = struct {
    bytes: []const u8,

    pub fn jsonStringify(self: RawJson, jw: anytype) !void {
        try jw.beginWriteRaw();
        try jw.writer.writeAll(self.bytes);
        jw.endWriteRaw();
    }
};

pub const Implementation = struct {
    name: []const u8,
    version: []const u8,
    title: ?[]const u8 = null,
};

pub const ServerCapabilities = struct {
    tools: ?ListChanged = null,
    resources: ?struct {
        subscribe: bool = false,
        list_changed: bool = false,

        const camel = camel_json.Camel(@This());
        pub const jsonStringify = camel.stringify;
        pub const jsonParse = camel.parse;
        pub const jsonParseFromValue = camel.parseFromValue;
    } = null,
    prompts: ?ListChanged = null,

    pub const ListChanged = struct {
        list_changed: bool = false,

        const camel = camel_json.Camel(@This());
        pub const jsonStringify = camel.stringify;
        pub const jsonParse = camel.parse;
        pub const jsonParseFromValue = camel.parseFromValue;
    };
};

pub const ToolAnnotations = struct {
    title: ?[]const u8 = null,
    read_only_hint: ?bool = null,
    destructive_hint: ?bool = null,
    idempotent_hint: ?bool = null,
    open_world_hint: ?bool = null,

    const camel = camel_json.Camel(@This());
    pub const jsonStringify = camel.stringify;
    pub const jsonParse = camel.parse;
    pub const jsonParseFromValue = camel.parseFromValue;
};

pub const empty_object_schema =
    \\{"type":"object","properties":{},"additionalProperties":false}
;

pub const Tool = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    input_schema_json: []const u8 = empty_object_schema,
    annotations: ?ToolAnnotations = null,
};

pub const TextContent = struct {
    type: []const u8 = "text",
    text: []const u8,
};

pub const ToolResult = struct {
    content: []const TextContent,
    is_error: bool = false,
    structured_content: ?RawJson = null,

    pub const jsonStringify = camel_json.Camel(@This()).stringify;

    pub fn text(allocator: std.mem.Allocator, message: []const u8) !ToolResult {
        const owned = try allocator.dupe(u8, message);
        const block = try allocator.alloc(TextContent, 1);
        block[0] = .{ .text = owned };
        return .{ .content = block };
    }

    pub fn err(allocator: std.mem.Allocator, message: []const u8) !ToolResult {
        var r = try text(allocator, message);
        r.is_error = true;
        return r;
    }

    pub fn fromValue(allocator: std.mem.Allocator, value: anytype) !ToolResult {
        const bytes = try stringify(allocator, value);
        var r = try text(allocator, bytes);
        r.structured_content = .{ .bytes = bytes };
        return r;
    }
};

pub const InitializeResult = struct {
    protocol_version: []const u8,
    capabilities: ServerCapabilities,
    server_info: Implementation,
    instructions: ?[]const u8 = null,

    const camel = camel_json.Camel(@This());
    pub const jsonStringify = camel.stringify;
    pub const jsonParse = camel.parse;
    pub const jsonParseFromValue = camel.parseFromValue;
};

pub const ToolsListResult = struct {
    tools: []const ToolDescriptor,
};

pub const ToolDescriptor = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    input_schema: RawJson,
    annotations: ?ToolAnnotations = null,

    pub const jsonStringify = camel_json.Camel(@This()).stringify;
};

pub const CallToolResult = struct {
    content: []const TextContent,
    is_error: bool = false,
    structured_content: ?RawJson = null,

    pub const jsonStringify = camel_json.Camel(@This()).stringify;
};

// Client-side shapes; unknown fields are ignored when parsing.
pub const parse_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

pub const Content = struct {
    type: []const u8,
    text: ?[]const u8 = null,
};

pub const ToolSummary = struct {
    name: []const u8,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    input_schema: std.json.Value = .null,
    annotations: ?ToolAnnotations = null,

    const camel = camel_json.Camel(@This());
    pub const jsonStringify = camel.stringify;
    pub const jsonParse = camel.parse;
    pub const jsonParseFromValue = camel.parseFromValue;
};

pub const CallResult = struct {
    content: []const Content = &.{},
    is_error: bool = false,
    structured_content: ?std.json.Value = null,

    const camel = camel_json.Camel(@This());
    pub const jsonStringify = camel.stringify;
    pub const jsonParse = camel.parse;
    pub const jsonParseFromValue = camel.parseFromValue;

    // Text blocks joined by newlines.
    pub fn text(self: CallResult, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        for (self.content) |c| {
            const t = c.text orelse continue;
            if (out.items.len > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, t);
        }
        return out.toOwnedSlice(allocator);
    }
};
