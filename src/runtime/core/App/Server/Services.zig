// Server side of the devtool's Services panel, in dev builds only: catches email, overrides flags,
// counts cache hits and lists WebSockets. Answers `zx.util.devtool.services` requests.
const std = @import("std");
const builtin = @import("builtin");

const zx = @import("../../../../root.zig");
const PubSub = @import("PubSub.zig");
const PageCache = @import("../../../server/PageCache.zig");

const protocol = zx.util.devtool.services;
const Request = protocol.Request;
const Response = protocol.Response;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.devtool);

const max_emails = 100;
const max_flags = 500;
const max_cache_entries = 1000;
const max_messages = 300;

// Not the app's allocator: what's recorded here isn't the app's memory use, or its leak.
const gpa = if (zx.platform.isWasm() or zx.platform.isBareMetal()) zx.allocator else if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;

pub const Options = struct {
    // Caught email and overrides are kept here, as each rebuild restarts the app.
    data_dir: ?[]const u8 = null,
    email: bool = false,
    flag: bool = false,
};

const Email = struct { arena: std.heap.ArenaAllocator, view: protocol.Email };

const Socket = struct {
    id: u64,
    path: []const u8,
    at: i64,
    subscriber: *PubSub.Subscriber,
    received: u64 = 0,
    sent: u64 = 0,
};

var io: std.Io = undefined;
// Held for bookkeeping only, never while calling a service or writing to a socket.
var mutex: std.Io.Mutex = .init;
var started = false;
var options: Options = .{};
var dir: ?[]const u8 = null;
var email_backend: zx.Email = .failing;
var flag_backend: zx.Flag = .failing;
var deliver = false;
var emails: std.ArrayList(Email) = .empty;
// Keys are the entries' own.
var flags: std.StringArrayHashMapUnmanaged(protocol.Flag) = .empty;
var cache: std.ArrayList(protocol.CacheEntry) = .empty;
var sockets: std.ArrayList(Socket) = .empty;
var messages: std.ArrayList(protocol.Message) = .empty;
var next_id: u64 = 1;

fn lock() void {
    mutex.lockUncancelable(io);
}

fn unlock() void {
    mutex.unlock(io);
}

pub fn start(app_io: std.Io, opts: Options) void {
    stop();
    io = app_io;
    options = opts;
    started = true;
    if (opts.data_dir) |d| dir = std.Io.Dir.path.join(gpa, &.{ d, "devtool" }) catch null;
    load();
    if (opts.email) {
        email_backend = zx.email;
        zx.email = .{ .vtable = &.{ .send = &sendEmail } };
    }
    if (opts.flag) {
        flag_backend = zx.flag;
        zx.flag = .{ .vtable = &.{ .resolve = &resolveFlag } };
    }
    zx.cache.observer = &cacheAccess;
}

pub fn stop() void {
    if (!started) return;
    started = false;
    if (options.email) zx.email = email_backend;
    if (options.flag) zx.flag = flag_backend;
    zx.cache.observer = null;

    for (emails.items) |*e| e.arena.deinit();
    emails.clearAndFree(gpa);
    for (flags.values()) |f| freeFlag(f);
    flags.clearAndFree(gpa);
    for (cache.items) |e| freeEntry(e);
    cache.clearAndFree(gpa);
    for (messages.items) |m| gpa.free(m.data);
    messages.clearAndFree(gpa);
    for (sockets.items) |s| gpa.free(s.path);
    sockets.clearAndFree(gpa);
    if (dir) |d| gpa.free(d);
    dir = null;
    deliver = false;
    options = .{};
}

pub fn handle(arena: Allocator, request_io: std.Io, body: []const u8, pages: ?*PageCache) ![]const u8 {
    _ = request_io;
    const response = respond(arena, body, pages) catch |err| Response{ .err = describe(err) };
    return response.stringify(arena);
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.NotFound => "Not found. The app may have restarted since.",
        error.InvalidValue => "The value isn't valid JSON of the flag's type.",
        error.TooMany => "Too many flags are tracked already.",
        else => @errorName(err),
    };
}

fn respond(arena: Allocator, body: []const u8, pages: ?*PageCache) !Response {
    if (!started) return error.Unavailable;
    const request = try std.json.parseFromSliceLeaky(Request, arena, body, .{ .ignore_unknown_fields = true });
    var response: Response = .{};
    switch (request.op) {
        .state => {},
        .email => {
            lock();
            defer unlock();
            for (emails.items) |e| {
                if (e.view.id == request.id) response.email = try dupe(arena, e.view);
            }
            if (response.email == null) return error.NotFound;
            return response;
        },
        .deliver => {
            lock();
            defer unlock();
            deliver = request.on;
            saveSettings(arena);
        },
        .clear_emails => {
            lock();
            defer unlock();
            for (emails.items) |*e| e.arena.deinit();
            emails.clearRetainingCapacity();
            saveEmails(arena);
        },
        .set_flag => {
            lock();
            defer unlock();
            try setFlag(arena, request.name, request.value);
            saveSettings(arena);
        },
        .invalidate => response.count = @intFromBool(try invalidate(request.source, request.namespace, request.name, pages)),
        .invalidate_all => response.count = try invalidateAll(arena, pages),
        .send => response.count = try sendTo(request.id, request.value orelse ""),
        .publish => response.count = PubSub.publishAll(io, request.name, request.value orelse ""),
    }
    response.state = try state(arena);
    return response;
}

fn state(arena: Allocator) !protocol.State {
    lock();
    defer unlock();

    const mails = try arena.alloc(protocol.Email, emails.items.len);
    for (mails, 0..) |*m, i| {
        m.* = emails.items[emails.items.len - 1 - i].view;
        m.text = null;
        m.html = null;
        m.* = try dupe(arena, m.*);
    }

    const connections = try arena.alloc(protocol.Connection, sockets.items.len);
    const names = try arena.alloc(std.ArrayList([]const u8), sockets.items.len);
    @memset(names, .empty);
    var topics: std.ArrayList(protocol.Topic) = .empty;
    if (PubSub.hub()) |hub| {
        hub.lock.lockUncancelable(io);
        defer hub.lock.unlock(io);
        var it = hub.topics.iterator();
        while (it.next()) |entry| {
            const name = try arena.dupe(u8, entry.key_ptr.*);
            try topics.append(arena, .{ .name = name, .subscribers = entry.value_ptr.count() });
            for (sockets.items, names) |s, *list| {
                if (entry.value_ptr.contains(s.subscriber)) try list.append(arena, name);
            }
        }
    }
    std.mem.sort(protocol.Topic, topics.items, {}, struct {
        fn lessThan(_: void, a: protocol.Topic, b: protocol.Topic) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    for (connections, sockets.items, names) |*c, s, list| c.* = .{
        .id = s.id,
        .path = try arena.dupe(u8, s.path),
        .at = s.at,
        .topics = list.items,
        .received = s.received,
        .sent = s.sent,
    };

    return .{
        .email_enabled = options.email,
        .deliver = deliver,
        .emails = mails,
        .flag_enabled = options.flag,
        .flags = try dupe(arena, @as([]const protocol.Flag, flags.values())),
        .cache = try dupe(arena, @as([]const protocol.CacheEntry, cache.items)),
        .connections = connections,
        .topics = topics.items,
        .messages = try dupe(arena, @as([]const protocol.Message, messages.items)),
    };
}

// --- Email --- //

fn sendEmail(_: ?*anyopaque, allocator: Allocator, message: zx.Email.Message) zx.Email.Error!zx.Email.Sent {
    lock();
    const forward = deliver;
    unlock();

    var err: ?zx.Email.Error = null;
    var sent: zx.Email.Sent = .{};
    if (forward) {
        if (email_backend.vtable.send(email_backend.userdata, allocator, message)) |s| sent = s else |e| err = e;
    }
    const id = catchEmail(message, forward and err == null, err);
    if (err) |e| return e;
    if (!forward) {
        log.info("caught email \"{s}\"; see it in Ziex DevTools > Services", .{message.subject});
        sent.id = try allocator.print("dev-{d}", .{id});
    }
    return sent;
}

fn catchEmail(message: zx.Email.Message, delivered: bool, err: ?anyerror) u64 {
    lock();
    defer unlock();
    const id = next_id;
    next_id += 1;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    const view = viewOf(arena.allocator(), message, .{
        .id = id,
        .at = now(),
        .from = "",
        .delivered = delivered,
        .err = if (err) |e| @errorName(e) else null,
    }) catch {
        arena.deinit();
        return id;
    };
    emails.append(gpa, .{ .arena = arena, .view = view }) catch {
        arena.deinit();
        return id;
    };
    if (emails.items.len > max_emails) {
        var oldest = emails.orderedRemove(0);
        oldest.arena.deinit();
    }
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    saveEmails(scratch.allocator());
    return id;
}

fn viewOf(arena: Allocator, message: zx.Email.Message, base: protocol.Email) !protocol.Email {
    var view = base;
    view.from = try arena.print("{f}", .{message.from});
    view.to = try addresses(arena, message.to);
    view.cc = try addresses(arena, message.cc);
    view.bcc = try addresses(arena, message.bcc);
    view.reply_to = try addresses(arena, message.reply_to);
    view.subject = try arena.dupe(u8, message.subject);
    if (message.text) |t| view.text = try arena.dupe(u8, t);
    if (message.html) |h| view.html = try inlineImages(arena, h, message.attachments);

    const headers = try arena.alloc(protocol.Email.Header, message.headers.len);
    for (headers, message.headers) |*d, h| d.* = .{ .name = try arena.dupe(u8, h.name), .value = try arena.dupe(u8, h.value) };
    view.headers = headers;
    const attachments = try arena.alloc(protocol.Email.Attachment, message.attachments.len);
    for (attachments, message.attachments) |*d, a| d.* = .{
        .name = try arena.dupe(u8, a.filename),
        .type = if (a.content_type) |t| try arena.dupe(u8, t) else null,
        .size = a.content.len,
    };
    view.attachments = attachments;
    return view;
}

fn addresses(arena: Allocator, list: []const zx.Email.Address) ![]const []const u8 {
    const out = try arena.alloc([]const u8, list.len);
    for (out, list) |*d, a| d.* = try arena.print("{f}", .{a});
    return out;
}

fn inlineImages(arena: Allocator, html: []const u8, attachments: []const zx.Email.Attachment) ![]const u8 {
    var out: []const u8 = try arena.dupe(u8, html);
    for (attachments) |a| {
        const cid = try arena.print("cid:{s}", .{a.content_id orelse continue});
        if (a.content.len > 1024 * 1024 or std.mem.find(u8, out, cid) == null) continue;
        const encoder = std.base64.standard.Encoder;
        const data = encoder.encode(try arena.alloc(u8, encoder.calcSize(a.content.len)), a.content);
        const url = try arena.print("data:{s};base64,{s}", .{ a.content_type orelse "application/octet-stream", data });
        out = try std.mem.replaceOwned(u8, arena, out, cid, url);
    }
    return out;
}

// --- Flags --- //

fn resolveFlag(_: ?*anyopaque, arena: Allocator, key: []const u8, kind: zx.Flag.Kind, context: zx.Flag.Context) zx.Flag.Error!zx.Flag.Resolution {
    const wanted = std.meta.stringToEnum(protocol.Flag.Kind, @tagName(kind)).?;
    const override: ?[]const u8 = blk: {
        lock();
        defer unlock();
        const f = flags.get(key) orelse break :blk null;
        break :blk arena.dupe(u8, f.override orelse break :blk null) catch return error.General;
    };
    const result: zx.Flag.Error!zx.Flag.Resolution = if (override) |json| .{
        .value = try .fromJson(std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return error.ParseError),
        .variant = "devtool",
        .reason = .static,
    } else flag_backend.vtable.resolve(flag_backend.userdata, arena, key, kind, context);
    recordFlag(arena, key, wanted, result) catch {};
    return result;
}

fn recordFlag(arena: Allocator, key: []const u8, kind: protocol.Flag.Kind, result: zx.Flag.Error!zx.Flag.Resolution) !void {
    var seen: protocol.Flag = .{ .key = key, .kind = kind };
    if (result) |r| {
        if (r.value) |v| seen.value = try std.json.Stringify.valueAlloc(arena, v, .{});
        seen.variant = r.variant;
        seen.reason = @tagName(r.reason);
    } else |err| seen.err = @errorName(err);

    lock();
    defer unlock();
    const f = try flagFor(key);
    const old = f.*;
    seen.key = old.key;
    seen.override = old.override;
    seen.evaluations = old.evaluations + 1;
    // Owns all but the key and the override, which it keeps.
    const value = if (seen.value) |v| try gpa.dupe(u8, v) else null;
    errdefer if (value) |v| gpa.free(v);
    const variant = if (seen.variant) |v| try gpa.dupe(u8, v) else null;
    seen.value = value;
    seen.variant = variant;
    if (old.value) |v| gpa.free(v);
    if (old.variant) |v| gpa.free(v);
    f.* = seen;
}

fn flagFor(key: []const u8) !*protocol.Flag {
    if (flags.getPtr(key)) |f| return f;
    if (flags.count() >= max_flags) return error.TooMany;
    const owned = try gpa.dupe(u8, key);
    errdefer gpa.free(owned);
    try flags.put(gpa, owned, .{ .key = owned });
    return flags.getPtr(owned).?;
}

fn setFlag(arena: Allocator, key: []const u8, json: ?[]const u8) !void {
    if (key.len == 0) return error.InvalidValue;
    const text = json orelse {
        const f = flags.getPtr(key) orelse return;
        if (f.override) |o| gpa.free(o);
        f.override = null;
        return;
    };
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return error.InvalidValue;
    const parsed = zx.Flag.Value.fromJson(value) catch return error.InvalidValue;
    const f = try flagFor(key);
    if (f.kind) |kind| {
        const given = std.meta.stringToEnum(protocol.Flag.Kind, @tagName(parsed)).?;
        if (given != kind and !(kind == .float and given == .int)) return error.InvalidValue;
    }
    const owned = try gpa.dupe(u8, text);
    if (f.override) |o| gpa.free(o);
    f.override = owned;
}

fn freeFlag(f: protocol.Flag) void {
    if (f.value) |v| gpa.free(v);
    if (f.variant) |v| gpa.free(v);
    if (f.override) |v| gpa.free(v);
    gpa.free(f.key);
}

// --- Cache --- //

fn cacheAccess(access: zx.Cache.Access, namespace: []const u8, key: []const u8) void {
    recordAccess(.data, access, namespace, key);
}

pub fn pageAccess(access: zx.Cache.Access, path: []const u8) void {
    recordAccess(.page, access, "", path);
}

fn recordAccess(source: protocol.CacheEntry.Source, access: zx.Cache.Access, namespace: []const u8, key: []const u8) void {
    // JSON can't carry it.
    if (!started or !std.unicode.utf8ValidateSlice(key)) return;
    lock();
    defer unlock();
    const entry = findEntry(source, namespace, key) orelse new: {
        if (cache.items.len >= max_cache_entries) return;
        const name = gpa.dupe(u8, key) catch return;
        const ns = gpa.dupe(u8, namespace) catch return gpa.free(name);
        cache.append(gpa, .{ .source = source, .namespace = ns, .key = name }) catch {
            gpa.free(name);
            return gpa.free(ns);
        };
        break :new &cache.items[cache.items.len - 1];
    };
    switch (access) {
        .hit => entry.hits += 1,
        .miss => entry.misses += 1,
        .write => entry.writes += 1,
        .delete => entry.deletes += 1,
    }
    entry.at = now();
}

fn findEntry(source: protocol.CacheEntry.Source, namespace: []const u8, key: []const u8) ?*protocol.CacheEntry {
    for (cache.items) |*e| {
        if (e.source == source and std.mem.eql(u8, e.key, key) and std.mem.eql(u8, e.namespace, namespace)) return e;
    }
    return null;
}

fn freeEntry(e: protocol.CacheEntry) void {
    gpa.free(e.namespace);
    gpa.free(e.key);
}

fn invalidate(source: protocol.CacheEntry.Source, namespace: []const u8, key: []const u8, pages: ?*PageCache) !bool {
    {
        // The filesystem backend joins these to a path, so only ones the app used.
        lock();
        defer unlock();
        if (findEntry(source, namespace, key) == null) return error.NotFound;
    }
    switch (source) {
        .page => {
            const removed = (pages orelse return error.NotFound).del(key);
            pageAccess(.delete, key);
            return removed;
        },
        .data => {
            var c = zx.cache;
            c.namespace = namespace;
            return c.delete(key);
        },
    }
}

fn invalidateAll(arena: Allocator, pages: ?*PageCache) !usize {
    const tracked = blk: {
        lock();
        defer unlock();
        break :blk try dupe(arena, @as([]const protocol.CacheEntry, cache.items));
    };
    var count: usize = if (pages) |p| p.delPath("") else 0;
    var done: std.StringHashMapUnmanaged(void) = .empty;
    for (tracked) |e| {
        if (e.source != .data or (try done.getOrPut(arena, e.namespace)).found_existing) continue;
        var c = zx.cache;
        c.namespace = e.namespace;
        count += try c.deletePrefix("");
    }
    return count;
}

// --- Live connections --- //

pub fn opened(subscriber: *PubSub.Subscriber, path: []const u8) void {
    if (!started) return;
    lock();
    defer unlock();
    const owned = gpa.dupe(u8, path) catch return;
    sockets.append(gpa, .{ .id = next_id, .path = owned, .at = now(), .subscriber = subscriber }) catch return gpa.free(owned);
    next_id += 1;
}

// After this nothing here touches `subscriber`, but a write already holding it may still run.
pub fn closed(subscriber: *PubSub.Subscriber) void {
    if (!started) return;
    lock();
    defer unlock();
    for (sockets.items, 0..) |s, i| if (s.subscriber == subscriber) {
        gpa.free(s.path);
        _ = sockets.orderedRemove(i);
        return;
    };
}

pub fn exchanged(subscriber: *PubSub.Subscriber, direction: protocol.Message.Direction, content: zx.websocket.Message) void {
    if (!started) return;
    lock();
    defer unlock();
    const socket = for (sockets.items) |*s| {
        if (s.subscriber == subscriber) break s;
    } else return;
    switch (direction) {
        .in => socket.received += 1,
        .out => socket.sent += 1,
    }
    const bytes = switch (content) {
        inline else => |b| b,
    };
    const shown = if (content == .text) cut(bytes) else "";
    const data = gpa.dupe(u8, shown) catch return;
    messages.append(gpa, .{
        .id = next_id,
        .connection = socket.id,
        .at = now(),
        .direction = direction,
        .binary = content == .binary,
        .size = bytes.len,
        .data = data,
    }) catch return gpa.free(data);
    next_id += 1;
    if (messages.items.len > max_messages) gpa.free(messages.orderedRemove(0).data);
}

// Whole characters only; nothing when it isn't text after all.
fn cut(text: []const u8) []const u8 {
    var end = @min(text.len, protocol.max_message_len);
    if (end < text.len) while (end > 0 and text[end] & 0xc0 == 0x80) {
        end -= 1;
    };
    return if (std.unicode.utf8ValidateSlice(text[0..end])) text[0..end] else "";
}

fn sendTo(id: u64, text: []const u8) !usize {
    const subscriber = blk: {
        lock();
        defer unlock();
        for (sockets.items) |s| if (s.id == id) {
            s.subscriber.hold();
            break :blk s.subscriber;
        };
        return error.NotFound;
    };
    defer subscriber.release(io);
    try subscriber.deliver(text);
    return 1;
}

// --- Kept across restarts --- //

const Settings = struct {
    deliver: bool = false,
    flags: []const Override = &.{},

    const Override = struct { key: []const u8, value: []const u8 };
};

const settings_file = "services.json";
const emails_file = "emails.json";

fn load() void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (read(Settings, arena, settings_file)) |saved| {
        deliver = saved.deliver;
        for (saved.flags) |f| setFlag(arena, f.key, f.value) catch {};
    }
    for (read([]const protocol.Email, arena, emails_file) orelse &.{}) |e| {
        var own: std.heap.ArenaAllocator = .init(gpa);
        const view = dupe(own.allocator(), e) catch {
            own.deinit();
            continue;
        };
        emails.append(gpa, .{ .arena = own, .view = view }) catch {
            own.deinit();
            continue;
        };
        next_id = @max(next_id, e.id + 1);
    }
}

fn read(comptime T: type, arena: Allocator, name: []const u8) ?T {
    const path = std.Io.Dir.path.join(arena, &.{ dir orelse return null, name }) catch return null;
    const json = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024 * 1024)) catch return null;
    return std.json.parseFromSliceLeaky(T, arena, json, .{ .ignore_unknown_fields = true }) catch null;
}

fn write(arena: Allocator, name: []const u8, value: anytype) void {
    const root = dir orelse return;
    const json = std.json.Stringify.valueAlloc(arena, value, .{ .emit_null_optional_fields = false }) catch return;
    const path = std.Io.Dir.path.join(arena, &.{ root, name }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, root) catch return;
    cwd.writeFile(io, .{ .sub_path = path, .data = json }) catch |err| log.warn("can't save {s}: {t}", .{ path, err });
}

fn saveSettings(arena: Allocator) void {
    var overrides: std.ArrayList(Settings.Override) = .empty;
    for (flags.values()) |f| overrides.append(arena, .{ .key = f.key, .value = f.override orelse continue }) catch return;
    write(arena, settings_file, Settings{ .deliver = deliver, .flags = overrides.items });
}

fn saveEmails(arena: Allocator) void {
    const views = arena.alloc(protocol.Email, emails.items.len) catch return;
    for (views, emails.items) |*v, e| v.* = e.view;
    write(arena, emails_file, views);
}

fn now() i64 {
    return @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

// Deep copy of plain data.
fn dupe(arena: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .optional => return if (value) |v| try dupe(arena, v) else null,
        .pointer => |p| {
            const out = try arena.alloc(p.child, value.len);
            for (out, value) |*d, v| d.* = if (p.child == u8) v else try dupe(arena, v);
            return out;
        },
        .@"struct" => {
            var out = value;
            inline for (comptime std.meta.fieldNames(T)) |name| @field(out, name) = try dupe(arena, @field(value, name));
            return out;
        },
        else => return value,
    }
}
