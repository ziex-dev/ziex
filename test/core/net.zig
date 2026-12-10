const std = @import("std");
const zx = @import("zx");

const Request = zx.server.Request;
const Response = zx.server.Response;

// --- Type Re-exports --- //
test "req > method" {
    try std.testing.expect(Request.Method == std.http.Method);
}

test "req > version" {
    try std.testing.expect(Request.Version == std.http.Version);
}

test "req > header" {
    try std.testing.expect(Request.Header == std.http.Header);
}

// --- Request Instance (without backend) --- //

test "req > init default" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{ .arena = fba.allocator() });

    try std.testing.expectEqualStrings("", req.url);
    try std.testing.expectEqualStrings("/", req.pathname);
    try std.testing.expectEqualStrings("", req.search);
    try std.testing.expectEqualStrings("", req.referrer);
    try std.testing.expectEqual(Request.Method.GET, req.method);
    try std.testing.expectEqual(Request.Version.@"HTTP/1.1", req.version);
}

test "req > text no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{ .arena = fba.allocator() });
    try std.testing.expect(req.text() == null);
}

test "req > params.get no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{ .arena = fba.allocator() });
    try std.testing.expect(req.params.get("id") == null);
}

test "req > cookies accessor" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{
        .arena = fba.allocator(),
        .cookie_header = "session=abc123; count=42",
    });

    try std.testing.expectEqualStrings("abc123", req.cookies.get("session").?);
    try std.testing.expectEqual(@as(i32, 42), req.cookies.as("count", i32).?);
}

// --- Headers --- //

test "req > headers.get no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{ .arena = fba.allocator() });
    try std.testing.expect(req.headers.get("Content-Type") == null);
}

test "req > headers.has no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{ .arena = fba.allocator() });
    try std.testing.expect(!req.headers.has("Content-Type"));
}

// --- Query --- //

test "req > query.get no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{ .arena = fba.allocator() });
    try std.testing.expect(req.query.get("q") == null);
}

test "req > query.has no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{ .arena = fba.allocator() });
    try std.testing.expect(!req.query.has("q"));
}

test "conn > query.get percent-decodes values" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var conn = zx.http.Conn.init(arena);
    defer conn.deinit();
    conn.search = "?msg=hello%20world&q=a+b&flag";

    const req = conn.request(.GET, "/", "/?msg=hello%20world&q=a+b&flag");
    try std.testing.expectEqualStrings("hello world", req.query.get("msg").?);
    try std.testing.expectEqualStrings("a b", req.query.get("q").?);
    try std.testing.expectEqualStrings("", req.query.get("flag").?);
    try std.testing.expect(req.query.has("msg"));
    try std.testing.expect(!req.query.has("missing"));
}

// --- Init --- //

test "req > init custom" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{
        .url = "/api/users",
        .method = .POST,
        .pathname = "/api/users",
        .search = "?page=1",
        .referrer = "https://example.com",
        .version = .@"HTTP/1.0",
        .cookie_header = "session=xyz",
        .arena = fba.allocator(),
    });

    try std.testing.expectEqualStrings("/api/users", req.url);
    try std.testing.expectEqual(Request.Method.POST, req.method);
    try std.testing.expectEqualStrings("/api/users", req.pathname);
    try std.testing.expectEqualStrings("?page=1", req.search);
    try std.testing.expectEqualStrings("https://example.com", req.referrer);
    try std.testing.expectEqual(Request.Version.@"HTTP/1.0", req.version);
    try std.testing.expectEqualStrings("xyz", req.cookies.get("session").?);
}

// --- Type Re-exports --- //

test "res > status" {
    try std.testing.expect(zx.http.Status == std.http.Status);
}

test "res > content type" {
    // Verify it exists and has expected variants
    try std.testing.expectEqualStrings("text/html", @tagName(Response.ContentType.@"text/html"));
}

test "res > cookie options" {
    const opts = Response.CookieOptions{};
    try std.testing.expectEqualStrings("", opts.path);
}

test "res > headers" {
    const headers = Response.Headers{};
    // Response.Headers has get, set, append methods
    try std.testing.expect(headers.get("X-Test") == null);
}

// --- Methods (without backend) --- //

test "res > set status no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const res = Response.init(.{ .arena = fba.allocator() });

    // Should not crash
    res.setStatus(.not_found);
}

test "res > text no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const res = Response.init(.{ .arena = fba.allocator() });

    res.text("Hello");
}

test "res > redirect no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const res = Response.init(.{ .arena = fba.allocator() });

    res.redirect("/new", null);
    res.redirect("/permanent", .moved_permanently);
}

// --- Headers --- //

test "res > headers.get no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const res = Response{ .arena = fba.allocator() };
    try std.testing.expect(res.headers.get("Content-Type") == null);
}

test "res > headers.set no backend" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const res = Response{ .arena = fba.allocator() };
    // These should not crash (no-op without backend)
    res.headers.set("X-Test", "value");
    res.headers.append("X-Test", "value2");
}

// --- Cookies (accessed via Request) --- //

test "cookies > get value" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{
        .arena = fba.allocator(),
        .cookie_header = "session=abc123; user=john",
    });

    try std.testing.expectEqualStrings("abc123", req.cookies.get("session").?);
    try std.testing.expectEqualStrings("john", req.cookies.get("user").?);
}

test "cookies > get missing" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{
        .arena = fba.allocator(),
        .cookie_header = "session=abc123",
    });

    try std.testing.expectEqual(null, req.cookies.get("missing"));
}

test "cookies > empty header" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{
        .arena = fba.allocator(),
        .cookie_header = "",
    });

    try std.testing.expectEqual(null, req.cookies.get("session"));
}

test "cookies > spaces" {
    var buffer: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const req = Request.init(.{
        .arena = fba.allocator(),
        .cookie_header = "a=1; b=2;  c=3",
    });

    try std.testing.expectEqualStrings("1", req.cookies.get("a").?);
    try std.testing.expectEqualStrings("2", req.cookies.get("b").?);
    try std.testing.expectEqualStrings("3", req.cookies.get("c").?);
}

// --- CookieOptions (accessed via Response) --- //

test "cookie opts > default" {
    const opts = Response.CookieOptions{};
    try std.testing.expectEqualStrings("", opts.path);
    try std.testing.expectEqualStrings("", opts.domain);
    try std.testing.expectEqual(null, opts.max_age);
    try std.testing.expect(!opts.secure);
    try std.testing.expect(!opts.http_only);
    try std.testing.expect(!opts.partitioned);
    try std.testing.expectEqual(null, opts.same_site);
}

test "cookie opts > all values" {
    const opts = Response.CookieOptions{
        .path = "/api",
        .domain = "example.com",
        .max_age = .fromSeconds(3600),
        .secure = true,
        .http_only = true,
        .partitioned = true,
        .same_site = .strict,
    };
    try std.testing.expectEqualStrings("/api", opts.path);
    try std.testing.expectEqualStrings("example.com", opts.domain);
    try std.testing.expectEqual(@as(?i32, 3600), opts.maxAgeSeconds());
    try std.testing.expect(opts.secure);
    try std.testing.expect(opts.http_only);
    try std.testing.expect(opts.partitioned);
    try std.testing.expectEqual(Response.CookieOptions.SameSite.strict, opts.same_site.?);
}

test "cookie opts > same site" {
    const values = [_]Response.CookieOptions.SameSite{ .lax, .strict, .none };
    try std.testing.expectEqual(3, values.len);
}

// --- ContentType (accessed via Response) --- //

test "content type > to string" {
    try std.testing.expectEqualStrings("text/html", @tagName(Response.ContentType.@"text/html"));
    try std.testing.expectEqualStrings("application/json", @tagName(Response.ContentType.@"application/json"));
    try std.testing.expectEqualStrings("application/wasm", @tagName(Response.ContentType.@"application/wasm"));
    try std.testing.expectEqualStrings("image/png", @tagName(Response.ContentType.@"image/png"));
}

// --- Form --- //

const Form = zx.http.Form;
const form_entries = [_][]const u8{ "name", "Ada", "age", "36", "admin", "on", "tag", "a", "tag", "b", "ratio", "x" };

fn testForm(arena: std.mem.Allocator) Form {
    return .{ .arena = arena, .source = .{ .entries = &form_entries } };
}

test "form > get, has and getAll" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const form = testForm(arena.allocator());
    try std.testing.expectEqualStrings("Ada", form.get("name").?);
    try std.testing.expectEqualStrings("a", form.get("tag").?);
    try std.testing.expect(form.has("admin"));
    try std.testing.expect(!form.has("missing"));
    const tags = form.getAll("tag");
    try std.testing.expectEqual(2, tags.len);
    try std.testing.expectEqualStrings("b", tags[1]);
    try std.testing.expectEqual(0, form.getAll("missing").len);
    // Uploads only come in a multipart body.
    try std.testing.expectEqual(null, form.file("name"));
    try std.testing.expectEqual(null, form.part("name"));
}

test "form > as" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const form = testForm(arena.allocator());
    try std.testing.expectEqual(36, form.as("age", u32).?);
    try std.testing.expectEqual(true, form.as("admin", bool).?);
    try std.testing.expectEqualStrings("Ada", form.as("name", []const u8).?);
    try std.testing.expectEqual(null, form.as("ratio", f32));
    try std.testing.expectEqual(null, form.as("missing", u32));
}

test "form > enums and defaults" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const entries = [_][]const u8{ "role", "admin", "bad_role", "root", "count", "x", "off", "off" };
    const form: Form = .{ .arena = arena.allocator(), .source = .{ .entries = &entries } };
    const Role = enum { user, admin };
    try std.testing.expectEqual(.admin, form.as("role", Role).?);
    try std.testing.expectEqual(false, form.as("off", bool).?);
    const v = form.parse(struct {
        role: Role = .user,
        bad_role: Role = .user,
        missing_role: ?Role,
        count: u32 = 7,
        limit: u32 = 10,
    });
    try std.testing.expectEqual(.admin, v.role);
    try std.testing.expectEqual(.user, v.bad_role);
    try std.testing.expectEqual(null, v.missing_role);
    try std.testing.expectEqual(7, v.count);
    try std.testing.expectEqual(10, v.limit);
}

test "parse value" {
    const parseValue = zx.http.parseValue;
    try std.testing.expectEqual(42, parseValue(u8, "42").?);
    try std.testing.expectEqual(null, parseValue(u8, "300"));
    try std.testing.expectEqual(1.5, parseValue(f32, "1.5").?);
    try std.testing.expectEqual(true, parseValue(bool, "on").?);
    try std.testing.expectEqual(false, parseValue(bool, "0").?);
    try std.testing.expectEqual(null, parseValue(bool, "yes"));
    try std.testing.expectEqualStrings("hi", parseValue([]const u8, "hi").?);
}

test "form > parse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const v = testForm(arena.allocator()).parse(struct {
        name: []const u8,
        age: i32,
        admin: bool,
        tag: []const []const u8,
        ratio: f32,
        nickname: ?[]const u8,
        subscribe: bool,
        missing: []const u8,
        avatar: ?zx.http.File,
    });
    try std.testing.expectEqualStrings("Ada", v.name);
    try std.testing.expectEqual(36, v.age);
    try std.testing.expect(v.admin);
    try std.testing.expectEqual(2, v.tag.len);
    // Missing or invalid values take the zero value.
    try std.testing.expectEqual(0, v.ratio);
    try std.testing.expectEqual(null, v.nickname);
    try std.testing.expect(!v.subscribe);
    try std.testing.expectEqualStrings("", v.missing);
    try std.testing.expectEqual(null, v.avatar);
}

// --- format --- //

fn expectFmt(expected: []const u8, value: anytype) !void {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buf, "{f}", .{value}));
}

test "format > request, cookies, form and file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const req = Request.init(.{ .arena = arena.allocator(), .method_name = "POST", .pathname = "/todos", .search = "?q=1", .cookie_header = "a=1" });
    try expectFmt("POST /todos?q=1", req);
    try expectFmt("a=1", req.cookies);

    const entries = [_][]const u8{ "name", "Ada", "age", "36" };
    const form: Form = .{ .arena = arena.allocator(), .source = .{ .entries = &entries } };
    try expectFmt("Form{ name: \"Ada\", age: \"36\" }", form);
    try expectFmt("Form{}", Form{ .arena = arena.allocator(), .source = .{ .entries = &.{} } });
    try expectFmt("File{ name: \"a.png\", content_type: \"image/png\", size: 3 }", zx.http.File.fromBytes("abc", "a.png", "image/png"));
}

test "format > server and client event, action" {
    try expectFmt("Event{ kind: .input, value: \"hi\" }", zx.server.Event{ .kind = .input, .dom = .{ .value = "hi" } });
    try expectFmt("Event{ kind: .click }", zx.server.Event{ .kind = .click });
    try expectFmt("Event{ kind: .{ .custom = \"my-x\" } }", zx.server.Event{ .kind = .{ .custom = "my-x" } });
    try expectFmt("Event{ kind: .keydown }", zx.server.Event.Keyboard{ .kind = .keydown, .dom = .{} });

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const action: zx.server.Action = .{ .request = Request.init(.{ .arena = arena.allocator(), .method_name = "POST", .pathname = "/a" }) };
    try expectFmt("Action{ POST /a }", action);

    const entries = [_][]const u8{ "email", "a@b.c" };
    try expectFmt("Action{ Form{ email: \"a@b.c\" } }", zx.client.Action{ .source = .{ .entries = &entries } });
    try expectFmt("Event{}", zx.client.Event.init(1));
    _ = Response.format;
}

test "format > state, websocket message and trace" {
    try expectFmt("State(i32){ 3 }", zx.State(i32).init(3, ""));
    try expectFmt("State([]const u8){ \"hi\" }", zx.State([]const u8).init("hi", ""));
    try expectFmt("text: \"hi\"", zx.websocket.Message{ .text = "hi" });
    try expectFmt("binary: 3 bytes", zx.websocket.Message{ .binary = "abc" });
    try expectFmt("Trace{ root }", zx.Telemetry.Trace.none);
    var t = zx.Telemetry.Trace.none;
    t.parent = .{ .trace_id = @splat(0xab), .span_id = @splat(0x01) };
    try expectFmt("Trace{ abababababababababababababababab-0101010101010101 }", t);
}
