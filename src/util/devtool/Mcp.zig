/// MCP server of `zx dev`, for coding agents: what the devtool's panels show, as tools. It runs in
/// the dev server rather than the app, so it still answers while a build is broken.
const Mcp = @This();

const std = @import("std");
const server = @import("../../runtime/core/mcp/server.zig");
const types = @import("../../runtime/core/mcp/types.zig");
const services = @import("services.zig");
const trace = @import("trace.zig");
const Bundle = @import("Bundle.zig");

const Allocator = std.mem.Allocator;
const Result = types.ToolResult;

pub const Headers = server.Headers;
pub const Reply = server.Reply;

// Where the answers come from.
pub const Source = struct {
    ptr: *anyopaque,
    // A devtool request to the running app.
    askFn: *const fn (ptr: *anyopaque, arena: Allocator, ask: Ask) anyerror![]const u8,
    // What the dev server knows itself, as JSON.
    localFn: *const fn (ptr: *anyopaque, arena: Allocator, what: Local) anyerror![]const u8,
};

pub const Ask = struct {
    path: []const u8 = "/",
    headers: []const std.http.Header,
    // POSTed when set.
    body: ?[]const u8 = null,
};

pub const Local = enum { build, bundle };

const Context = struct {
    arena: Allocator,
    source: Source,

    fn ask(c: Context, mode: []const u8, body: ?[]const u8) ![]const u8 {
        return c.source.askFn(c.source.ptr, c.arena, .{
            .headers = &.{.{ .name = "x-zx-devtool", .value = mode }},
            .body = body,
        });
    }

    // The service's state after `request`, or its error as the tool's.
    fn service(c: Context, request: services.Request) !services.Response {
        const body = try std.json.Stringify.valueAlloc(c.arena, request, .{});
        return std.json.parseFromSliceLeaky(services.Response, c.arena, try c.ask("services", body), .{ .ignore_unknown_fields = true });
    }

    fn storage(c: Context, request: anytype) !Result {
        const answer = try c.ask("storage", try std.json.Stringify.valueAlloc(c.arena, request, .{}));
        const Failure = struct { err: ?[]const u8 = null };
        const failure = try std.json.parseFromSliceLeaky(Failure, c.arena, answer, .{ .ignore_unknown_fields = true });
        if (failure.err) |e| return .err(c.arena, e);
        return c.text(answer);
    }

    // Long answers are cut: they cost the agent its context.
    fn text(c: Context, body: []const u8) !Result {
        if (body.len <= max_text) return .text(c.arena, body);
        var end: usize = max_text;
        while (end > 0 and body[end] & 0xc0 == 0x80) end -= 1;
        return .text(c.arena, try c.arena.print("{s}\n… cut, {d} bytes in all. Ask for less.", .{ body[0..end], body.len }));
    }

    fn json(c: Context, value: anytype) !Result {
        return c.text(try std.json.Stringify.valueAlloc(c.arena, value, .{ .emit_null_optional_fields = false }));
    }

    fn parse(c: Context, comptime T: type, args: ?std.json.Value) !T {
        return std.json.parseFromValueLeaky(T, c.arena, args orelse .{ .object = .empty }, .{ .ignore_unknown_fields = true });
    }
};

const max_text = 60_000;

const instructions =
    \\Inspects the Ziex app that `zx dev` is running: build errors, routes, rendered components, request traces, stored data, caught email, feature flags, cache, WebSockets and client bundle size. After editing code, call build_status to see whether it compiled. Everything here is development data.
;

const Handler = *const fn (Context, ?std.json.Value) anyerror!Result;
const Entry = struct {
    name: []const u8,
    about: []const u8,
    // JSON Schema of the arguments' `properties`, and which are required.
    properties: []const u8 = "{}",
    required: []const u8 = "[]",
    writes: bool = false,
    handler: Handler,
};

const tools = [_]Entry{
    .{ .name = "build_status", .about = "The current build: errors with file, line and source, or whether it is still building.", .handler = &buildStatus },
    .{ .name = "list_routes", .about = "The app's routes with their kind, methods and rendering options.", .handler = &listRoutes },
    .{
        .name = "component_tree",
        .about = "Renders a page and outlines its components with their props and source locations.",
        .properties =
        \\{"path":{"type":"string","description":"Page path, e.g. /users/1"},"elements":{"type":"boolean","description":"Include plain HTML elements too"}}
        ,
        .required = "[\"path\"]",
        .handler = &componentTree,
    },
    .{
        .name = "list_requests",
        .about = "Recent requests since the app last started, newest first, with status and duration. Static files are left out.",
        .properties =
        \\{"filter":{"type":"string","description":"Only names containing this, e.g. POST or /users"},"limit":{"type":"integer","description":"Default 30"}}
        ,
        .handler = &listRequests,
    },
    .{
        .name = "get_trace",
        .about = "Every span of one request: database queries, fetches, rendering, errors.",
        .properties =
        \\{"id":{"type":"string","description":"An id from list_requests"}}
        ,
        .required = "[\"id\"]",
        .handler = &getTrace,
    },
    .{
        .name = "list_storage",
        .about = "Without arguments, the app's storage sources (database, kv, cache, bucket, files). With a source, what it holds.",
        .properties =
        \\{"source":{"type":"string","description":"A source id, e.g. kv:default"},"path":{"type":"string","description":"Directory or prefix, ending with /"},"cursor":{"type":"string"}}
        ,
        .handler = &listStorage,
    },
    .{
        .name = "read_storage",
        .about = "One stored value or file.",
        .properties =
        \\{"source":{"type":"string"},"path":{"type":"string"}}
        ,
        .required = "[\"source\",\"path\"]",
        .handler = &readStorage,
    },
    .{
        .name = "query_database",
        .about = "Runs one SQL statement that reads, on the app's database. Statements that write are refused.",
        .properties =
        \\{"sql":{"type":"string"},"limit":{"type":"integer","description":"Rows to return, default 100"}}
        ,
        .required = "[\"sql\"]",
        .handler = &queryDatabase,
    },
    .{
        .name = "list_emails",
        .about = "Emails the app sent in development, newest first. They are caught, not delivered, unless delivery is on.",
        .handler = &listEmails,
    },
    .{
        .name = "get_email",
        .about = "One caught email with its text and HTML.",
        .properties =
        \\{"id":{"type":"integer"}}
        ,
        .required = "[\"id\"]",
        .handler = &getEmail,
    },
    .{ .name = "list_flags", .about = "Feature flags the app has evaluated, with their last value and any override.", .handler = &listFlags },
    .{
        .name = "set_flag",
        .about = "Overrides a feature flag in development, for every user, until it is cleared. Null clears it.",
        .properties =
        \\{"key":{"type":"string"},"value":{"description":"A boolean, string, number or object; null clears the override"}}
        ,
        .required = "[\"key\",\"value\"]",
        .writes = true,
        .handler = &setFlag,
    },
    .{ .name = "cache_stats", .about = "Hits, misses and writes for each cached page and zx.cache key since the app last started.", .handler = &cacheStats },
    .{
        .name = "invalidate_cache",
        .about = "Drops one cache entry from cache_stats, or everything cached when no key is given.",
        .properties =
        \\{"key":{"type":"string"},"source":{"type":"string","enum":["page","data"]},"namespace":{"type":"string"}}
        ,
        .writes = true,
        .handler = &invalidateCache,
    },
    .{ .name = "list_connections", .about = "Open WebSockets, pub/sub topics and the latest messages.", .handler = &listConnections },
    .{
        .name = "send_message",
        .about = "Sends a text message to one open WebSocket, or to every subscriber of a topic.",
        .properties =
        \\{"connection":{"type":"integer"},"topic":{"type":"string"},"message":{"type":"string"}}
        ,
        .required = "[\"message\"]",
        .writes = true,
        .handler = &sendMessage,
    },
    .{
        .name = "bundle_size",
        .about = "Client wasm size by source file, largest first, and the change since the last build. Sizes are of the development build, so compare them rather than reading them as what ships.",
        .properties =
        \\{"module":{"type":"string","description":"Only modules containing this, with their functions"},"all":{"type":"boolean","description":"Include Ziex and the standard library"}}
        ,
        .handler = &bundleSize,
    },
};

pub fn reply(arena: Allocator, source: Source, body: []const u8, headers: Headers) !Reply {
    var mcp: server.Server(Context) = .init(arena, .{ .name = "ziex-dev", .title = "Ziex dev server", .instructions = instructions });
    inline for (tools) |t| try mcp.addTool(.{
        .name = t.name,
        .description = t.about,
        .input_schema_json = "{\"type\":\"object\",\"properties\":" ++ t.properties ++ ",\"required\":" ++ t.required ++ "}",
        .annotations = .{ .read_only_hint = !t.writes, .destructive_hint = false, .open_world_hint = false },
    }, &struct {
        fn run(c: Context, args: ?std.json.Value) anyerror!Result {
            return t.handler(c, args) catch |err| .err(c.arena, switch (err) {
                error.AppUnavailable => "The app isn't running. It may still be starting; build_status shows any build errors.",
                error.AppRefused => "The app answered with an error. If this is a page, it may not exist or its render failed; see list_requests.",
                error.InvalidPath => "The path must start with / and be URL-encoded.",
                error.MissingField, error.UnexpectedToken, error.InvalidCharacter => "Invalid arguments.",
                else => |e| try c.arena.print("Failed: {t}", .{e}),
            });
        }
    }.run);
    return mcp.reply(arena, .{ .arena = arena, .source = source }, body, headers);
}

fn buildStatus(c: Context, _: ?std.json.Value) !Result {
    const Diagnostic = struct { file: []const u8, line: u32, col: u32, kind: []const u8, message: []const u8, source: ?[]const u8 = null };
    const Status = struct { type: []const u8, message: ?[]const u8 = null, diagnostics: ?[]const Diagnostic = null };
    const status = try std.json.parseFromSliceLeaky(Status, c.arena, try c.source.localFn(c.source.ptr, c.arena, .build), .{ .ignore_unknown_fields = true });
    if (std.mem.eql(u8, status.type, "building") or std.mem.eql(u8, status.type, "progress")) return c.text("Building. Ask again in a moment.");
    if (!std.mem.eql(u8, status.type, "error")) return c.text("The last build succeeded.");

    var out: std.Io.Writer.Allocating = .init(c.arena);
    const w = &out.writer;
    try w.writeAll("The build failed. The app keeps running its last good build, if it had one.\n");
    if (status.message) |m| try w.print("\n{s}\n", .{m});
    for (status.diagnostics orelse &.{}) |d| {
        try w.print("\n{s}:{d}:{d}: {s}: {s}\n", .{ d.file, d.line, d.col, d.kind, d.message });
        if (d.source) |s| try w.print("{s}\n", .{s});
    }
    return c.text(out.written());
}

fn listRoutes(c: Context, _: ?std.json.Value) !Result {
    return c.text(try c.ask("routes", null));
}

fn componentTree(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { path: []const u8, elements: bool = false }, args);
    if (a.path.len == 0 or a.path[0] != '/') return error.InvalidPath;
    for (a.path) |ch| if (ch <= ' ' or ch >= 0x7f) return error.InvalidPath;
    return c.text(try c.source.askFn(c.source.ptr, c.arena, .{ .path = a.path, .headers = &.{
        .{ .name = "x-zx-devtool", .value = "outline" },
        .{ .name = "x-zx-devtool-include-native", .value = if (a.elements) "1" else "0" },
    } }));
}

fn millis(ns: i128) f64 {
    return @round(@as(f64, @floatFromInt(ns)) / 1e4) / 100;
}

fn listRequests(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { filter: []const u8 = "", limit: usize = 30 }, args);
    const Request = struct { id: []const u8, name: []const u8, status: ?[]const u8, ms: f64, spans: usize, err: ?[]const u8 };
    var out: std.ArrayList(Request) = .empty;
    for (try trace.parse(c.arena, try c.ask("telemetry", null), null)) |t| {
        if (out.items.len >= a.limit) break;
        if (t.spans.len == 0) continue;
        const root = t.spans[0];
        if (std.mem.startsWith(u8, root.attribute("url.path") orelse "", "/assets/")) continue;
        if (a.filter.len > 0 and std.ascii.findIgnoreCase(t.name(), a.filter) == null) continue;
        const err = for (t.spans) |s| {
            if (s.err) |e| break e;
        } else null;
        try out.append(c.arena, .{
            .id = t.id,
            .name = t.name(),
            .status = root.attribute("http.response.status_code"),
            .ms = millis(t.duration),
            .spans = t.spans.len,
            .err = err,
        });
    }
    return c.json(out.items);
}

fn getTrace(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { id: []const u8 }, args);
    const found = try trace.parse(c.arena, try c.ask("telemetry", null), a.id);
    if (found.len == 0) return .err(c.arena, "No such request. Traces are dropped when the app restarts.");
    var out: std.Io.Writer.Allocating = .init(c.arena);
    const w = &out.writer;
    for (found[0].spans) |s| {
        try w.splatByteAll(' ', @as(usize, s.depth) * 2);
        try w.print("{s} {d}ms at +{d}ms\n", .{ s.name, millis(s.duration), millis(s.start - found[0].start) });
        for (s.attributes) |attr| {
            try w.splatByteAll(' ', @as(usize, s.depth) * 2 + 4);
            try w.print("{s}: {s}\n", .{ attr.key, attr.value });
        }
        if (s.err) |e| {
            try w.splatByteAll(' ', @as(usize, s.depth) * 2 + 4);
            try w.print("error: {s}\n", .{e});
        }
    }
    return c.text(out.written());
}

fn listStorage(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { source: []const u8 = "", path: []const u8 = "", cursor: []const u8 = "" }, args);
    if (a.source.len == 0) return c.storage(.{ .op = "sources" });
    return c.storage(.{ .op = "list", .source = a.source, .path = a.path, .cursor = a.cursor });
}

fn readStorage(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { source: []const u8, path: []const u8 }, args);
    return c.storage(.{ .op = "read", .source = a.source, .path = a.path });
}

fn queryDatabase(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { sql: []const u8, limit: usize = 100 }, args);
    return c.storage(.{ .op = "query", .source = "db", .statements = &[_]struct { sql: []const u8 }{.{ .sql = a.sql }}, .readonly = true, .limit = a.limit });
}

fn listEmails(c: Context, _: ?std.json.Value) !Result {
    const s = (try c.service(.{})).state orelse return error.AppRefused;
    if (!s.email_enabled) return c.text("The app doesn't enable the email feature.");
    return c.json(.{ .delivery_on = s.deliver, .emails = s.emails });
}

fn getEmail(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { id: u64 }, args);
    const r = try c.service(.{ .op = .email, .id = a.id });
    if (r.err) |e| return .err(c.arena, e);
    return c.json(r.email);
}

fn listFlags(c: Context, _: ?std.json.Value) !Result {
    const s = (try c.service(.{})).state orelse return error.AppRefused;
    if (!s.flag_enabled) return c.text("The app doesn't enable the flag feature.");
    return c.json(s.flags);
}

fn setFlag(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { key: []const u8, value: std.json.Value }, args);
    const r = try c.service(.{
        .op = .set_flag,
        .name = a.key,
        .value = if (a.value == .null) null else try std.json.Stringify.valueAlloc(c.arena, a.value, .{}),
    });
    if (r.err) |e| return .err(c.arena, e);
    return c.text(if (a.value == .null) "Cleared." else "Set.");
}

fn cacheStats(c: Context, _: ?std.json.Value) !Result {
    return c.json(((try c.service(.{})).state orelse return error.AppRefused).cache);
}

fn invalidateCache(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { key: ?[]const u8 = null, source: services.CacheEntry.Source = .data, namespace: []const u8 = "default" }, args);
    const r = try c.service(if (a.key) |key| .{
        .op = .invalidate,
        .source = a.source,
        .namespace = if (a.source == .page) "" else a.namespace,
        .name = key,
    } else .{ .op = .invalidate_all });
    if (r.err) |e| return .err(c.arena, e);
    return c.text(try c.arena.print("Dropped {d}.", .{r.count orelse 0}));
}

fn listConnections(c: Context, _: ?std.json.Value) !Result {
    const s = (try c.service(.{})).state orelse return error.AppRefused;
    return c.json(.{ .connections = s.connections, .topics = s.topics, .messages = s.messages[s.messages.len -| 50..] });
}

fn sendMessage(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { connection: ?u64 = null, topic: ?[]const u8 = null, message: []const u8 }, args);
    if ((a.connection == null) == (a.topic == null)) return .err(c.arena, "Give either a connection or a topic.");
    const r = try c.service(if (a.connection) |id|
        .{ .op = .send, .id = id, .value = a.message }
    else
        .{ .op = .publish, .name = a.topic.?, .value = a.message });
    if (r.err) |e| return .err(c.arena, e);
    return c.text(try c.arena.print("Reached {d} connection(s).", .{r.count orelse 0}));
}

fn bundleSize(c: Context, args: ?std.json.Value) !Result {
    const a = try c.parse(struct { module: []const u8 = "", all: bool = false }, args);
    const report = try std.json.parseFromSliceLeaky(Bundle.Report, c.arena, try c.source.localFn(c.source.ptr, c.arena, .bundle), .{ .ignore_unknown_fields = true });
    if (report.files.len == 0) return c.text("Nothing measured yet: the app has no client components, or its first build hasn't finished.");
    var out: std.Io.Writer.Allocating = .init(c.arena);
    const w = &out.writer;
    for (report.files) |f| {
        try w.print("{s}: {d} bytes of code, {d} of data", .{ f.path, f.code, f.data });
        try writeChange(w, f.code, f.previous);
        for (f.modules) |m| {
            if (a.module.len > 0) {
                if (std.mem.find(u8, m.name, a.module) == null) continue;
            } else if (!a.all and m.origin != .app) continue;
            try w.print("  {s} ({t}): {d}", .{ m.name, m.origin, m.size });
            try writeChange(w, m.size, m.previous);
            if (a.module.len > 0) for (m.items) |i| {
                try w.print("    {s}: {d}", .{ i.name, i.size });
                try writeChange(w, i.size, i.previous);
            };
        }
    }
    return c.text(out.written());
}

fn writeChange(w: *std.Io.Writer, size: u64, previous: ?u64) !void {
    const before: i64 = @intCast(previous orelse return w.writeByte('\n'));
    const change = @as(i64, @intCast(size)) - before;
    if (change == 0) return w.writeByte('\n');
    try w.print(" ({s}{d})\n", .{ if (change > 0) "+" else "", change });
}
