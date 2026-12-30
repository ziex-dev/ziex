/// Request-side HTTP connection state + write-through response VTable.
/// When `out` is set, body writes go to the transport. When unset (API phase),
/// writes accumulate in `deferred_aw` / `deferred_body` for a one-shot flush.
const Conn = @This();

const std = @import("std");
const builtin = @import("builtin");
const zx = @import("../../../root.zig");

const wasm_ext = @import("../../server/wasm/extern.zig");

const websocket = zx.websocket;
const Transport = zx.http.Transport;
const Request = zx.http.Request;
const Response = zx.http.Response;
const CookieOptions = zx.http.CookieOptions;
const ContentType = zx.http.ContentType;
const Form = zx.http.Form;

pub const HeaderEntry = struct { name: []const u8, value: []const u8 };

allocator: std.mem.Allocator,

// --- request inputs --- //
headers: []const HeaderEntry = &.{},
search: []const u8 = "",
body: []const u8 = "",
content_type: []const u8 = "",
cookie_header: []const u8 = "",
// As sent, for a method `Request.Method` can't name.
method_name: ?[]const u8 = null,
route_match: ?Router.RouteMatch = null,
// The app read who is asking (cookies, `Authorization`), so the response isn't shared.
personal: bool = false,

// --- response --- //
status: u16 = 200,
resp_headers: std.ArrayList(HeaderEntry) = .empty,
/// Live write-through target (HTML / streaming). Null during deferred API phase.
out: ?*std.Io.Writer = null,
/// Set while the handler of a streamed route runs.
live: ?*Live = null,
/// Borrowed body from `resSetBody` when `out` was null.
deferred_body: ?[]const u8 = null,
/// Accumulator for `resWriter` / `json` / chunks when `out` is null.
deferred_aw: std.Io.Writer.Allocating,

// --- lazily-parsed query / form data --- //
query: QueryCache = .{},
form: FormCache = .{},
multi: MultiCache = .{},

// --- websocket --- //
upgraded: bool = false,
upgrade_data: ?[]const u8 = null,

const Router = @import("../App/Router.zig");
const Live = @import("Live.zig");

pub fn init(allocator: std.mem.Allocator) Conn {
    return .{ .allocator = allocator, .deferred_aw = .init(allocator) };
}

pub fn deinit(self: *Conn) void {
    self.deferred_aw.deinit();
    self.resp_headers.deinit(self.allocator);
}

pub fn http(self: *Conn) Transport {
    return .{ .userdata = @ptrCast(self), .vtable = &vtable };
}

pub fn request(self: *Conn, method: Request.Method, pathname: []const u8, url: []const u8) Request {
    return .init(.{
        .url = url,
        .method = method,
        .method_name = self.method_name orelse @tagName(method),
        .pathname = pathname,
        .referrer = reqHeaderGet(self, "Referer") orelse "",
        .search = self.search,
        .arena = self.allocator,
        .cookie_header = self.cookie_header,
        .cookies_read = &self.personal,
        .transport = self.http(),
    });
}

pub fn response(self: *Conn) Response {
    return .init(.{
        .arena = self.allocator,
        .transport = self.http(),
    });
}

/// Body for one-shot transports (Std `respond`, Wasm after commit).
pub fn bodySlice(self: *const Conn) []const u8 {
    const written = self.deferred_aw.writer.buffered();
    if (written.len > 0) return written;
    return self.deferred_body orelse "";
}

pub fn setContentTypeStr(self: *Conn, ct: []const u8) void {
    headerSet(self, "Content-Type", ct);
}

const vtable = Transport.VTable{
    .reqText = &reqText,
    .reqHeaderGet = &reqHeaderGet,
    .reqHeaderHas = &reqHeaderHas,
    .reqParam = &reqParam,
    .reqQueryGet = &reqQueryGet,
    .reqQueryHas = &reqQueryHas,
    .reqFieldGet = &reqFieldGet,
    .reqFieldHas = &reqFieldHas,
    .reqPartGet = &reqPartGet,
    .reqPartHas = &reqPartHas,
    .reqPartGetAll = &reqPartGetAll,
    .resSetStatus = &resSetStatus,
    .resGetStatus = &resGetStatus,
    .resSetBody = &resSetBody,
    .resHeaderGet = &resHeaderGet,
    .resHeaderSet = &resHeaderSet,
    .resHeaderAppend = &resHeaderAppend,
    .resWriter = &resWriter,
    .resWrite = &resWrite,
    .resSetCookie = &resSetCookie,
    .wsUpgrade = &wsUpgrade,
    .wsSend = &wsSend,
    .wsRead = &wsRead,
    .wsClose = &wsClose,
    .wsSubscribe = &wsSubscribe,
    .wsUnsubscribe = &wsUnsubscribe,
    .wsPublish = &wsPublish,
    .wsIsSubscribed = &wsIsSubscribed,
    .wsSetPublishToSelf = &wsSetPublishToSelf,
};

fn self_(userdata: ?*anyopaque) *Conn {
    return @ptrCast(@alignCast(userdata.?));
}

fn reqText(userdata: ?*anyopaque) ?[]const u8 {
    const self = self_(userdata);
    if (self.body.len == 0) return null;
    return self.body;
}

fn reqHeaderGet(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
    const self = self_(userdata);
    if (std.ascii.eqlIgnoreCase(name, "cookie") or std.ascii.eqlIgnoreCase(name, "authorization")) self.personal = true;
    for (self.headers) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
    }
    return null;
}

fn reqHeaderHas(userdata: ?*anyopaque, name: []const u8) bool {
    return reqHeaderGet(userdata, name) != null;
}

fn reqParam(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
    const m = self_(userdata).route_match orelse return null;
    return m.getParam(name);
}

fn reqQueryGet(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
    const self = self_(userdata);
    self.query.parse(self);
    for (self.query.keys[0..self.query.count], 0..) |key, i| {
        if (std.mem.eql(u8, key, name)) return self.query.values[i];
    }
    return null;
}

fn reqQueryHas(userdata: ?*anyopaque, name: []const u8) bool {
    return reqQueryGet(userdata, name) != null;
}

fn reqFieldGet(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
    const self = self_(userdata);
    self.form.parse(self);
    for (self.form.keys[0..self.form.count], 0..) |key, i| {
        if (std.mem.eql(u8, key, name)) return self.form.values[i];
    }
    return null;
}

fn reqFieldHas(userdata: ?*anyopaque, name: []const u8) bool {
    return reqFieldGet(userdata, name) != null;
}

fn reqPartGet(userdata: ?*anyopaque, name: []const u8) ?Form.Part {
    const self = self_(userdata);
    self.multi.parse(self);
    for (self.multi.keys[0..self.multi.count], 0..) |key, i| {
        if (std.mem.eql(u8, key, name)) return self.multi.values[i];
    }
    return null;
}

fn reqPartHas(userdata: ?*anyopaque, name: []const u8) bool {
    return reqPartGet(userdata, name) != null;
}

fn reqPartGetAll(userdata: ?*anyopaque, name: []const u8, allocator: std.mem.Allocator) ?[]const Form.Part {
    const self = self_(userdata);
    self.multi.parse(self);
    var cnt: usize = 0;
    for (self.multi.keys[0..self.multi.count]) |key| {
        if (std.mem.eql(u8, key, name)) cnt += 1;
    }
    if (cnt == 0) return null;
    const result = allocator.alloc(Form.Part, cnt) catch return null;
    var idx: usize = 0;
    for (self.multi.keys[0..self.multi.count], 0..) |key, i| {
        if (std.mem.eql(u8, key, name)) {
            result[idx] = self.multi.values[i];
            idx += 1;
        }
    }
    return result;
}

fn resSetStatus(userdata: ?*anyopaque, code: u16) void {
    self_(userdata).status = code;
}

fn resGetStatus(userdata: ?*anyopaque) u16 {
    return self_(userdata).status;
}

fn resSetBody(userdata: ?*anyopaque, content: []const u8) void {
    const self = self_(userdata);
    if (self.live) |live| {
        if (live.started) return live.write(content) catch {};
        // Replaces what is written but not sent.
        live.interface.end = 0;
    }
    if (self.out) |w| {
        w.writeAll(content) catch {};
        self.deferred_body = null;
        self.deferred_aw.clearRetainingCapacity();
    } else {
        self.deferred_body = content;
        self.deferred_aw.clearRetainingCapacity();
    }
}

fn resHeaderGet(userdata: ?*anyopaque, name: []const u8) ?[]const u8 {
    for (self_(userdata).resp_headers.items) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
    }
    return null;
}

fn resHeaderSet(userdata: ?*anyopaque, name: []const u8, value: []const u8) void {
    headerSet(self_(userdata), name, value);
}

fn resHeaderAppend(userdata: ?*anyopaque, name: []const u8, value: []const u8) void {
    const self = self_(userdata);
    self.resp_headers.append(self.allocator, .{ .name = name, .value = value }) catch {};
}

fn resWriter(userdata: ?*anyopaque) ?*std.Io.Writer {
    const self = self_(userdata);
    if (self.live) |live| return &live.interface;
    if (self.out) |w| return w;
    return &self.deferred_aw.writer;
}

fn resWrite(userdata: ?*anyopaque, data: []const u8) anyerror!void {
    const self = self_(userdata);
    if (self.live) |live| return live.write(data);
    if (self.out) |w| {
        try w.writeAll(data);
    } else {
        self.deferred_body = null;
        try self.deferred_aw.writer.writeAll(data);
    }
}

fn resSetCookie(userdata: ?*anyopaque, name: []const u8, value: []const u8, options: CookieOptions) anyerror!void {
    const self = self_(userdata);

    var cookie_buf = std.Io.Writer.Allocating.init(self.allocator);
    defer cookie_buf.deinit();

    try cookie_buf.writer.print("{s}={s}", .{ name, value });
    if (options.path.len > 0) try cookie_buf.writer.print("; Path={s}", .{options.path});
    if (options.domain.len > 0) try cookie_buf.writer.print("; Domain={s}", .{options.domain});
    if (options.maxAgeSeconds()) |max_age| try cookie_buf.writer.print("; Max-Age={d}", .{max_age});
    if (options.secure) try cookie_buf.writer.writeAll("; Secure");
    if (options.http_only) try cookie_buf.writer.writeAll("; HttpOnly");
    if (options.same_site) |ss| try cookie_buf.writer.print("; SameSite={s}", .{switch (ss) {
        .lax => "Lax",
        .strict => "Strict",
        .none => "None",
    }});
    if (options.partitioned) try cookie_buf.writer.writeAll("; Partitioned");

    const cookie_str = try self.allocator.dupe(u8, cookie_buf.written());
    try self.resp_headers.append(self.allocator, .{ .name = "Set-Cookie", .value = cookie_str });
}

fn headerSet(self: *Conn, name: []const u8, value: []const u8) void {
    for (self.resp_headers.items) |*entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) {
            entry.value = value;
            return;
        }
    }
    self.resp_headers.append(self.allocator, .{ .name = name, .value = value }) catch {};
}

// Before the headers are sent. A cache on the way may otherwise keep a response that says
// nothing (Cloudflare's: 2 hours), cookies or not.
pub fn defaultCacheControl(self: *Conn) void {
    for (self.resp_headers.items) |entry| for ([_][]const u8{ "Cache-Control", "Expires" }) |name| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) return;
    };
    headerSet(self, "Cache-Control", "private, no-cache");
}

fn wsUpgrade(userdata: ?*anyopaque, data: ?[]const u8) anyerror!void {
    const self = self_(userdata);
    self.upgraded = true;
    if (data) |bytes| if (bytes.len > 0) {
        self.upgrade_data = try self.allocator.dupe(u8, bytes);
    };
}

fn wsSend(_: ?*anyopaque, message: websocket.Message) anyerror!void {
    if (comptime !zx.platform.isWasm()) return error.WebSocketNotConnected;
    wasm_ext.ws.write(wasm_ext.ws.current, message.bytes(), message == .binary);
}

fn wsRead(_: ?*anyopaque) ?websocket.Message {
    return null;
}

fn wsClose(_: ?*anyopaque, code: u16) void {
    if (comptime !zx.platform.isWasm()) return;
    wasm_ext.ws.close(wasm_ext.ws.current, code, "");
}

fn wsSubscribe(_: ?*anyopaque, topic: []const u8) void {
    if (comptime !zx.platform.isWasm()) return;
    wasm_ext.ws.subscribe(wasm_ext.ws.current, topic);
}

fn wsUnsubscribe(_: ?*anyopaque, topic: []const u8) void {
    if (comptime !zx.platform.isWasm()) return;
    wasm_ext.ws.unsubscribe(wasm_ext.ws.current, topic);
}

fn wsPublish(_: ?*anyopaque, topic: []const u8, message: []const u8) usize {
    if (comptime !zx.platform.isWasm()) return 0;
    return wasm_ext.ws.publish(wasm_ext.ws.current, topic, message);
}

fn wsIsSubscribed(_: ?*anyopaque, topic: []const u8) bool {
    if (comptime !zx.platform.isWasm()) return false;
    return wasm_ext.ws.isSubscribed(wasm_ext.ws.current, topic);
}

fn wsSetPublishToSelf(_: ?*anyopaque, value: bool) void {
    if (comptime !zx.platform.isWasm()) return;
    wasm_ext.ws.setPublishToSelf(wasm_ext.ws.current, value);
}

const QueryCache = struct {
    keys: [32][]const u8 = undefined,
    values: [32][]const u8 = undefined,
    count: usize = 0,
    parsed: bool = false,

    fn parse(self: *QueryCache, b: *Conn) void {
        if (self.parsed) return;
        self.parsed = true;
        self.count = 0;

        const search = b.search;
        const query = if (search.len > 0 and search[0] == '?') search[1..] else search;
        parseUrlEncoded(self, b.allocator, query);
    }

    fn parseUrlEncoded(self: anytype, allocator: std.mem.Allocator, raw: []const u8) void {
        var iter = std.mem.splitScalar(u8, raw, '&');
        while (iter.next()) |pair| {
            if (pair.len == 0) continue;
            if (self.count >= self.keys.len) break;
            const i = self.count;
            if (std.mem.findScalar(u8, pair, '=')) |eq| {
                self.keys[i] = formDecode(allocator, pair[0..eq]) catch pair[0..eq];
                self.values[i] = formDecode(allocator, pair[eq + 1 ..]) catch pair[eq + 1 ..];
            } else {
                self.keys[i] = formDecode(allocator, pair) catch pair;
                self.values[i] = "";
            }
            self.count += 1;
        }
    }
};

const FormCache = struct {
    keys: [32][]const u8 = undefined,
    values: [32][]const u8 = undefined,
    count: usize = 0,
    parsed: bool = false,

    fn parse(self: *FormCache, b: *Conn) void {
        if (self.parsed) return;
        self.parsed = true;
        self.count = 0;

        if (ContentType.fromHeader(b.content_type) != .@"application/x-www-form-urlencoded") return;

        QueryCache.parseUrlEncoded(self, b.allocator, b.body);
    }
};

const MultiCache = struct {
    keys: [32][]const u8 = undefined,
    values: [32]Form.Part = undefined,
    count: usize = 0,
    parsed: bool = false,

    fn getBoundary(ct: []const u8) ?[]const u8 {
        const needle = "boundary=";
        const idx = std.mem.find(u8, ct, needle) orelse return null;
        const rest = ct[idx + needle.len ..];
        const end = std.mem.findAny(u8, rest, "; \t\r\n") orelse rest.len;
        return if (end == 0) null else rest[0..end];
    }

    fn extractParam(directive: []const u8, param: []const u8) ?[]const u8 {
        var i: usize = 0;
        while (i < directive.len) {
            while (i < directive.len and (directive[i] == ' ' or directive[i] == ';' or directive[i] == '\t')) i += 1;
            if (i >= directive.len) break;
            if (i + param.len + 1 <= directive.len and
                std.ascii.eqlIgnoreCase(directive[i .. i + param.len], param) and
                directive[i + param.len] == '=')
            {
                i += param.len + 1;
                if (i >= directive.len) return "";
                if (directive[i] == '"') {
                    i += 1;
                    const start = i;
                    while (i < directive.len and directive[i] != '"') i += 1;
                    return directive[start..i];
                } else {
                    const start = i;
                    while (i < directive.len and directive[i] != ';' and directive[i] != ' ') i += 1;
                    return directive[start..i];
                }
            }
            while (i < directive.len and directive[i] != ';') i += 1;
        }
        return null;
    }

    fn parse(self: *MultiCache, b: *Conn) void {
        if (self.parsed) return;
        self.parsed = true;
        self.count = 0;

        const boundary = getBoundary(b.content_type) orelse return;

        var delim_buf: [256]u8 = undefined;
        if (boundary.len + 2 > delim_buf.len) return;
        delim_buf[0] = '-';
        delim_buf[1] = '-';
        @memcpy(delim_buf[2 .. boundary.len + 2], boundary);
        const delim = delim_buf[0 .. boundary.len + 2];

        const mf_body = b.body;
        var pos: usize = 0;

        const first = std.mem.find(u8, mf_body[pos..], delim) orelse return;
        pos += first + delim.len;
        if (pos < mf_body.len and mf_body[pos] == '\r') pos += 1;
        if (pos < mf_body.len and mf_body[pos] == '\n') pos += 1;

        while (pos < mf_body.len and self.count < self.keys.len) {
            if (pos + delim.len + 2 <= mf_body.len and
                std.mem.eql(u8, mf_body[pos .. pos + delim.len], delim) and
                mf_body[pos + delim.len] == '-') break;

            var name: ?[]const u8 = null;
            var filename: ?[]const u8 = null;

            while (pos < mf_body.len) {
                const line_end = std.mem.find(u8, mf_body[pos..], "\r\n") orelse break;
                const line = mf_body[pos .. pos + line_end];
                pos += line_end + 2;
                if (line.len == 0) break;

                const cd_prefix = "content-disposition:";
                if (line.len > cd_prefix.len and std.ascii.eqlIgnoreCase(line[0..cd_prefix.len], cd_prefix)) {
                    const rest = std.mem.trimStart(u8, line[cd_prefix.len..], " \t");
                    if (extractParam(rest, "name")) |n| name = n;
                    if (extractParam(rest, "filename")) |f| filename = f;
                }
            }

            const part_end = std.mem.find(u8, mf_body[pos..], delim) orelse break;
            var part_body = mf_body[pos .. pos + part_end];
            if (part_body.len >= 2 and part_body[part_body.len - 2] == '\r' and part_body[part_body.len - 1] == '\n') {
                part_body = part_body[0 .. part_body.len - 2];
            }
            pos += part_end + delim.len;
            if (pos < mf_body.len and mf_body[pos] == '\r') pos += 1;
            if (pos < mf_body.len and mf_body[pos] == '\n') pos += 1;

            if (name) |n| {
                const idx = self.count;
                self.keys[idx] = n;
                self.values[idx] = .{ .data = part_body, .filename = filename };
                self.count += 1;
            }
        }
    }
};

fn formDecode(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const buf = try allocator.dupe(u8, input);
    errdefer allocator.free(buf);
    for (buf) |*c| {
        if (c.* == '+') c.* = ' ';
    }
    const decoded = std.Uri.percentDecodeInPlace(buf);
    if (decoded.ptr != buf.ptr) {
        @memmove(buf[0..decoded.len], decoded);
    }
    return try allocator.realloc(buf, decoded.len);
}
