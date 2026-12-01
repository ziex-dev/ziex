// sqlite: location parsing. The only accepted forms:
//   sqlite:data/app.db      relative path
//   sqlite:/var/lib/app.db  absolute path (sqlite:///var/lib/app.db parses the same)
//   sqlite::memory:         in-memory database
//   ...?mode=ro|rw|rwc      read-only / read-write / read-write-create
const std = @import("std");

pub const Error = error{InvalidUrl};

pub const memory = ":memory:";

pub const Mode = enum {
    ro,
    rw,
    rwc,
};

pub const Location = struct {
    // Decoded filesystem path, or `memory`. Owned by the allocator given to `parse`.
    path: []u8,
    mode: ?Mode = null,

    pub fn isMemory(self: Location) bool {
        return std.mem.eql(u8, self.path, memory);
    }

    pub fn deinit(self: *Location, gpa: std.mem.Allocator) void {
        gpa.free(self.path);
    }
};

pub fn parse(gpa: std.mem.Allocator, uri: std.Uri) !Location {
    if (!std.mem.eql(u8, uri.scheme, "sqlite")) return Error.InvalidUrl;
    // `sqlite://...` forms carry an authority; a file has none.
    if (uri.host != null or uri.user != null or uri.password != null or uri.port != null) return Error.InvalidUrl;
    if (uri.fragment != null) return Error.InvalidUrl;

    var mode: ?Mode = null;
    if (uri.query) |q| {
        const query = try raw(gpa, q);
        defer gpa.free(query);
        var it = std.mem.tokenizeScalar(u8, query, '&');
        while (it.next()) |pair| {
            const eq = std.mem.findScalar(u8, pair, '=') orelse return Error.InvalidUrl;
            if (!std.mem.eql(u8, pair[0..eq], "mode")) return Error.InvalidUrl;
            mode = std.meta.stringToEnum(Mode, pair[eq + 1 ..]) orelse return Error.InvalidUrl;
        }
    }

    if (uri.path.isEmpty()) return Error.InvalidUrl;
    return .{ .path = try raw(gpa, uri.path), .mode = mode };
}

// Decoded, owned copy.
fn raw(gpa: std.mem.Allocator, component: std.Uri.Component) ![]u8 {
    return std.fmt.allocPrint(gpa, "{f}", .{std.fmt.alt(component, .formatRaw)});
}

// --- Tests --- //

const t = std.testing;

fn parseText(text: []const u8) !Location {
    return parse(t.allocator, std.Uri.parse(text) catch return Error.InvalidUrl);
}

fn expectPath(text: []const u8, path: []const u8) !void {
    var loc = try parseText(text);
    defer loc.deinit(t.allocator);
    try t.expectEqualStrings(path, loc.path);
}

test "paths" {
    try expectPath("sqlite:data/app.db", "data/app.db");
    try expectPath("sqlite:./app.db", "./app.db");
    try expectPath("sqlite:/var/lib/app.db", "/var/lib/app.db");
    // An empty authority is dropped by std.Uri; same absolute path.
    try expectPath("sqlite:///var/lib/app.db", "/var/lib/app.db");
    try expectPath("sqlite:my%20app.db", "my app.db");
}

test "memory" {
    var loc = try parseText("sqlite::memory:");
    defer loc.deinit(t.allocator);
    try t.expect(loc.isMemory());
}

test "mode" {
    var loc = try parseText("sqlite:app.db?mode=ro");
    defer loc.deinit(t.allocator);
    try t.expectEqual(Mode.ro, loc.mode.?);
    try t.expectEqualStrings("app.db", loc.path);
}

test "rejects other forms" {
    for ([_][]const u8{
        "app.db",
        "file:app.db",
        "file:///app.db",
        "sqlite://app.db",
        "sqlite:",
        "mem://",
        "sqlite:app.db?mode=bogus",
        "sqlite:app.db?cache=shared",
        "sqlite:app.db#x",
    }) |text| {
        try t.expectError(Error.InvalidUrl, parseText(text));
    }
}
