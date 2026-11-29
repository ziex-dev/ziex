const std = @import("std");
const zx = @import("zx");
const data = @import("data.zig");

const web = zx.client.web;

pub const Status = enum {
    /// No fetch attempted yet this session.
    idle,
    /// At least one fetch in flight.
    loading,
    /// Last fetch succeeded.
    connected,
    /// Last fetch failed (app down, CORS, mixed content, etc.).
    unavailable,
};

pub var status: Status = .idle;

/// Human-readable reason shown in the fallback UI (static string, not owned).
pub var detail: []const u8 = "";

pub fn markLoading() void {
    if (status != .connected) status = .loading;
}

pub fn markConnected() void {
    status = .connected;
    detail = "";
}

pub fn markUnavailable(reason: []const u8) void {
    status = .unavailable;
    detail = reason;
}

pub const unreachable_app =
    "Cannot reach the app. Check the host/port, or start it with `zx dev` / `zig build dev`.";

pub fn defaultUnavailableReason(allocator: std.mem.Allocator) []const u8 {
    if (mixedContentHint(allocator)) |hint| return hint;
    return unreachable_app;
}

pub fn isUnavailable() bool {
    return status == .unavailable;
}

pub fn isLoading() bool {
    return status == .loading;
}

pub fn reset() void {
    status = .idle;
    detail = "";
}

/// Applies `?host=` / `?port=` from the page URL to `data.host`; true when one did.
pub fn applyUrlConfig(allocator: std.mem.Allocator) bool {
    if (comptime zx.platform.isServer()) return false;
    const location = web.window().location();
    defer location.deinit();
    const search = location.search(allocator) catch return false;
    defer allocator.free(search);
    const params = web.URLSearchParams.new(search);
    defer params.deinit();

    if (params.get(allocator, "host") catch null) |host| {
        defer allocator.free(host);
        const trimmed = std.mem.trim(u8, host, " ");
        if (trimmed.len == 0) return false;
        data.setHost(allocator.dupe(u8, trimmed) catch return false);
        return true;
    }
    const port_raw = (params.get(allocator, "port") catch null) orelse return false;
    defer allocator.free(port_raw);
    const port = std.fmt.parseInt(u16, port_raw, 10) catch return false;
    if (port == 0) return false;
    data.setHost(allocator.print("localhost:{d}", .{port}) catch return false);
    return true;
}

/// Suggest a helpful message when the page is HTTPS but the target is HTTP localhost.
pub fn mixedContentHint(allocator: std.mem.Allocator) ?[]const u8 {
    if (comptime zx.platform.isServer()) return null;
    const location = web.window().location();
    defer location.deinit();
    const protocol = location.protocol(allocator) catch return null;
    defer allocator.free(protocol);
    if (!std.mem.eql(u8, protocol, "https:")) return null;

    const host = data.host;
    const is_local = std.mem.find(u8, host, "localhost") != null or std.mem.find(u8, host, "127.0.0.1") != null;
    const is_http = !std.mem.startsWith(u8, host, "https://");
    if (is_local and is_http) {
        return "Safari and some browsers block HTTPS pages from reaching http://localhost. Use the Chrome extension, or open this UI over HTTP.";
    }
    return null;
}
