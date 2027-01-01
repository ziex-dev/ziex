const Request = @This();

const std = @import("std");

const http = @import("../http.zig");
const Transport = @import("Transport.zig");
const Telemetry = @import("../Telemetry.zig");
const Form = @import("Form.zig");

const ContentType = http.ContentType;

pub const Method = http.Method;
pub const Version = http.Version;
pub const Header = http.Header;

/// Contains the URL of the request.
///
/// MDN: [Request.url](https://developer.mozilla.org/en-US/docs/Web/API/Request/url)
url: []const u8,

/// Contains the request's method (GET, POST, etc.).
///
/// In this implementation, it is represented as a `Method` enum. The original string is available via `method_name`.
///
/// MDN: [Request.method](https://developer.mozilla.org/en-US/docs/Web/API/Request/method)
method: Method,

/// Contains the request's method as a string.
method_name: []const u8 = "",

/// Contains the pathname portion of the URL.
///
/// MDN: [URL.pathname](https://developer.mozilla.org/en-US/docs/Web/API/URL/pathname)
pathname: []const u8,

/// Contains the referrer of the request (e.g., client, no-referrer, or a URL).
///
/// MDN: [Request.referrer](https://developer.mozilla.org/en-US/docs/Web/API/Request/referrer)
referrer: []const u8 = "",

/// Contains the search/query string portion of the URL.
///
/// MDN: [URL.search](https://developer.mozilla.org/en-US/docs/Web/API/URL/search)
search: []const u8 = "",

/// Contains the associated Headers object of the request.
///
/// MDN: [Request.headers](https://developer.mozilla.org/en-US/docs/Web/API/Request/headers)
headers: Headers,

/// Cookie accessor for parsing cookies from the Cookie header.
///
/// MDN: [Cookies](https://developer.mozilla.org/en-US/docs/Web/HTTP/Cookies)
cookies: Cookies = .{ .header_value = "" },

/// URL search parameters accessor.
///
/// MDN: [URLSearchParams](https://developer.mozilla.org/en-US/docs/Web/API/URLSearchParams)
query: Query = .{},

/// URL parameters accessor from route matching.
params: Params = .{},

/// HTTP protocol version (HTTP/1.0 or HTTP/1.1).
version: Version = .@"HTTP/1.1",

/// Arena allocator for request-scoped allocations.
arena: std.mem.Allocator,

// Under the request's `http.server` span; null outside a server request.
trace: ?Telemetry.Trace = null,

/// Backend transport. All request reads delegate here.
transport: Transport = .{},

/// Returns the request body as text.
///
/// MDN: [Request.text](https://developer.mozilla.org/en-US/docs/Web/API/Request/text)
pub fn text(self: *const Request) ?[]const u8 {
    return self.transport.reqText();
}

pub fn json(self: *const Request, comptime T: type, options: std.json.ParseOptions) !?T {
    const raw = self.text() orelse return null;
    const parsed = std.json.parseFromSlice(T, self.arena, raw, options) catch return null;
    return parsed.value;
}

/// The submitted form, URL-encoded or multipart as its `Content-Type` says.
/// `form.parse(T)` decodes it into a struct.
///
/// MDN: [Request.formData](https://developer.mozilla.org/en-US/docs/Web/API/Request/formData)
pub fn form(self: *const Request) Form {
    const content_type = self.headers.get("content-type") orelse "";
    const multipart = ContentType.fromHeader(content_type) == .@"multipart/form-data";
    return .{
        .arena = self.arena,
        .source = if (multipart) .{ .multipart = self.transport } else .{ .urlencoded = self.transport },
    };
}

// `GET /path?q=1`.
pub fn format(self: Request, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const method = if (self.method_name.len > 0) self.method_name else @tagName(self.method);
    try w.print("{s} {s}", .{ method, self.pathname });
    if (self.search.len > 0) {
        if (self.search[0] != '?') try w.writeByte('?');
        try w.writeAll(self.search);
    }
}

/// The URLSearchParams interface defines utility methods to work with the query string of a URL.
///
/// MDN: [URLSearchParams](https://developer.mozilla.org/en-US/docs/Web/API/URLSearchParams)
pub const Query = struct {
    transport: Transport = .{},

    /// Returns the first value associated with the given search parameter.
    /// MDN: [URLSearchParams.get](https://developer.mozilla.org/en-US/docs/Web/API/URLSearchParams/get)
    pub fn get(self: *const Query, name: []const u8) ?[]const u8 {
        return self.transport.reqQueryGet(name);
    }

    /// Returns a boolean indicating if the given parameter exists.
    ///
    /// MDN: [URLSearchParams.has](https://developer.mozilla.org/en-US/docs/Web/API/URLSearchParams/has)
    pub fn has(self: *const Query, name: []const u8) bool {
        return self.transport.reqQueryHas(name);
    }

    /// The parameter as `T`; see `zx.http.parseValue`.
    pub fn as(self: *const Query, name: []const u8, comptime T: type) ?T {
        return http.parseValue(T, self.get(name) orelse return null);
    }
};

/// The Params interface provides utility methods to work with URL parameters.
/// extracted from dynamic routes.
pub const Params = struct {
    transport: Transport = .{},

    /// Returns the value of a URL parameter by name.
    pub fn get(self: *const Params, name: []const u8) ?[]const u8 {
        return self.transport.reqParam(name);
    }

    /// The parameter as `T`; see `zx.http.parseValue`.
    pub fn as(self: *const Params, name: []const u8, comptime T: type) ?T {
        return http.parseValue(T, self.get(name) orelse return null);
    }
};

/// The Headers interface of the Fetch API allows you to perform various actions on HTTP request and response headers.
///
/// MDN: [Headers](https://developer.mozilla.org/en-US/docs/Web/API/Headers)
pub const Headers = struct {
    transport: Transport = .{},

    /// Returns the values of a header with the given name.
    ///
    /// MDN: [Headers.get](https://developer.mozilla.org/en-US/docs/Web/API/Headers/get)
    pub fn get(self: *const Headers, name: []const u8) ?[]const u8 {
        return self.transport.reqHeaderGet(name);
    }

    /// Returns a boolean stating whether a Headers object contains a certain header.
    ///
    /// MDN: [Headers.has](https://developer.mozilla.org/en-US/docs/Web/API/Headers/has)
    pub fn has(self: *const Headers, name: []const u8) bool {
        return self.transport.reqHeaderHas(name);
    }
};

pub const Init = struct {
    url: []const u8 = "",
    method: Method = .GET,
    method_name: []const u8 = "GET",
    pathname: []const u8 = "/",
    referrer: []const u8 = "",
    search: []const u8 = "",
    version: Version = .@"HTTP/1.1",
    arena: std.mem.Allocator,
    cookie_header: []const u8 = "",
    // Set once the app reads a cookie, there or not.
    cookies_read: ?*bool = null,
    transport: Transport = .{},
};

pub fn init(options: Init) Request {
    return .{
        .url = options.url,
        .method = options.method,
        .method_name = options.method_name,
        .pathname = options.pathname,
        .referrer = options.referrer,
        .search = options.search,
        .version = options.version,
        .arena = options.arena,
        .transport = options.transport,
        .headers = .{ .transport = options.transport },
        .cookies = .{ .header_value = options.cookie_header, .read = options.cookies_read },
        .query = .{ .transport = options.transport },
        .params = .{ .transport = options.transport },
    };
}

/// Cookie accessor - parses cookies from the Cookie header.
///
/// In browsers, cookies are accessed via `document.cookie`.
pub const Cookies = struct {
    header_value: []const u8,
    read: ?*bool = null,

    pub fn get(self: Cookies, name: []const u8) ?[]const u8 {
        if (self.read) |read| read.* = true;
        var it = std.mem.splitScalar(u8, self.header_value, ';');
        while (it.next()) |kv| {
            const trimmed = std.mem.trimStart(u8, kv, " ");
            if (name.len >= trimmed.len) continue;
            if (!std.mem.startsWith(u8, trimmed, name)) continue;
            if (trimmed[name.len] != '=') continue;
            return trimmed[name.len + 1 ..];
        }
        return null;
    }

    /// The cookie as `T`; see `zx.http.parseValue`.
    pub fn as(self: Cookies, name: []const u8, comptime T: type) ?T {
        return http.parseValue(T, self.get(name) orelse return null);
    }

    // The raw `Cookie` header.
    pub fn format(self: Cookies, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.read) |read| read.* = true;
        try w.writeAll(self.header_value);
    }
};
