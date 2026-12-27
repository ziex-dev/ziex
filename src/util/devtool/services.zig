// Protocol of the devtool's Services panel: JSON requests, answered by the dev app
// (App/Server/Services.zig). `zx dev`'s MCP server sends them too.
const std = @import("std");

pub const Op = enum {
    state,
    // One caught message with its bodies.
    email,
    deliver,
    clear_emails,
    set_flag,
    invalidate,
    invalidate_all,
    // Text to one connection, or to a topic's subscribers.
    send,
    publish,
};

pub const Request = struct {
    op: Op = .state,
    // `email` and `send`.
    id: u64 = 0,
    // `set_flag`: the key. `publish`: the topic. `invalidate`: the entry's key.
    name: []const u8 = "",
    // `set_flag`: JSON, or null to drop the override. `send` and `publish`: the message.
    value: ?[]const u8 = null,
    // `deliver`
    on: bool = false,
    // `invalidate`
    source: CacheEntry.Source = .data,
    namespace: []const u8 = "",
};

pub const Response = struct {
    err: ?[]const u8 = null,
    state: ?State = null,
    email: ?Email = null,
    // Connections a message reached, or entries invalidated.
    count: ?usize = null,

    pub fn stringify(self: Response, arena: std.mem.Allocator) ![]const u8 {
        return std.json.Stringify.valueAlloc(arena, self, .{ .emit_null_optional_fields = false });
    }
};

pub const State = struct {
    email_enabled: bool = false,
    // Send for real as well as catching.
    deliver: bool = false,
    // Newest first, without bodies.
    emails: []const Email = &.{},
    flag_enabled: bool = false,
    flags: []const Flag = &.{},
    cache: []const CacheEntry = &.{},
    connections: []const Connection = &.{},
    topics: []const Topic = &.{},
    // Oldest first.
    messages: []const Message = &.{},
};

pub const Email = struct {
    id: u64,
    // Unix milliseconds, like every time here.
    at: i64,
    from: []const u8,
    to: []const []const u8 = &.{},
    cc: []const []const u8 = &.{},
    bcc: []const []const u8 = &.{},
    reply_to: []const []const u8 = &.{},
    subject: []const u8 = "",
    text: ?[]const u8 = null,
    // Inline images (`cid:`) are data URLs.
    html: ?[]const u8 = null,
    headers: []const Header = &.{},
    attachments: []const Attachment = &.{},
    delivered: bool = false,
    err: ?[]const u8 = null,

    pub const Header = struct { name: []const u8, value: []const u8 };
    pub const Attachment = struct { name: []const u8, type: ?[]const u8 = null, size: u64 = 0 };
};

pub const Flag = struct {
    key: []const u8,
    kind: ?Kind = null,
    // JSON of the last evaluation; null when the caller got its default.
    value: ?[]const u8 = null,
    variant: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    err: ?[]const u8 = null,
    evaluations: u64 = 0,
    // JSON.
    override: ?[]const u8 = null,

    pub const Kind = enum { boolean, string, int, float, object };
};

pub const CacheEntry = struct {
    source: Source,
    namespace: []const u8 = "",
    key: []const u8,
    hits: u64 = 0,
    misses: u64 = 0,
    writes: u64 = 0,
    deletes: u64 = 0,
    at: i64 = 0,

    // `page`: responses kept for `caching`. `data`: `zx.cache`.
    pub const Source = enum { page, data };
};

pub const Connection = struct {
    id: u64,
    path: []const u8,
    at: i64,
    topics: []const []const u8 = &.{},
    received: u64 = 0,
    sent: u64 = 0,
};

pub const Topic = struct { name: []const u8, subscribers: usize };

pub const Message = struct {
    id: u64,
    connection: u64,
    at: i64,
    direction: Direction,
    binary: bool = false,
    size: u64 = 0,
    // Text only, and cut at `max_message_len`.
    data: []const u8 = "",

    pub const Direction = enum { in, out };
};

pub const max_message_len = 4096;
