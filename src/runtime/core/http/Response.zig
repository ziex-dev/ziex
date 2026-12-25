const Response = @This();

const std = @import("std");
const http = @import("../http.zig");
const Transport = @import("Transport.zig");

pub const CookieOptions = http.CookieOptions;

/// The Headers object associated with the response.
///
/// MDN: [Response.headers](https://developer.mozilla.org/en-US/docs/Web/API/Response/headers)
headers: Headers = .{},

/// Cookie accessor for setting/deleting cookies.
cookies: Cookies = .{},

/// Arena allocator for response-scoped allocations.
arena: std.mem.Allocator,

/// Backend transport. All response writes delegate here.
transport: Transport = .{},

/// Sets the HTTP status code.
pub fn setStatus(self: *const Response, stat: http.Status) void {
    self.transport.resSetStatus(@backingInt(stat));
}

/// The HTTP status code set so far (200 unless changed).
pub fn status(self: *const Response) http.Status {
    return @fromBackingInt(@intCast(self.transport.resGetStatus()));
}

// `200 OK`, the status so far.
pub fn format(self: Response, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const s = self.status();
    try w.print("{d}", .{@backingInt(s)});
    if (s.phrase()) |p| try w.print(" {s}", .{p});
}

/// Sets the response body directly.
pub fn text(self: *const Response, content: []const u8) void {
    self.transport.resSetBody(content);
}

/// Sets the response body to a JSON string.
///
/// **Parameters:**
/// - `value`: The value to serialize as JSON.
/// - `options`: Optional JSON stringify options (whitespace, etc.).
pub fn json(self: *const Response, value: anytype, options: std.json.Stringify.Options) !void {
    self.setContentType(.@"application/json");
    if (self.writer()) |w| {
        try std.json.fmt(value, options).format(w);
        return;
    }
    // Stub / no-transport Response (e.g. docs RenderTest): buffer then text().
    var aw = std.Io.Writer.Allocating.init(self.arena);
    defer aw.deinit();
    try std.json.fmt(value, options).format(&aw.writer);
    self.text(try self.arena.dupe(u8, aw.written()));
}

/// Sets the Content-Type header.
pub fn setContentType(self: *const Response, content_type: ContentType) void {
    self.headers.set("Content-Type", @tagName(content_type));
}

/// Creates a redirect response by setting the Location header and status code.
///
/// **Parameters:**
/// - `location`: The URL to redirect to.
/// - `redirect_status`: Optional status code (default: 302 Found).
///
/// MDN: [Response.redirect()](https://developer.mozilla.org/en-US/docs/Web/API/Response/redirect_static)
pub fn redirect(self: *const Response, location: []const u8, redirect_status: ?http.Status) void {
    self.setStatus(redirect_status orelse .found);
    self.headers.set("Location", location);
}

/// Gets the response writer for streaming content.
pub fn writer(self: *const Response) ?*std.Io.Writer {
    return self.transport.resWriter();
}

/// Writes a chunk for chunked transfer encoding.
pub fn write(self: *const Response, data: []const u8) !void {
    try self.transport.resWrite(data);
}

/// The Headers interface of the Fetch API allows you to perform various actions on HTTP request and response headers.
///
/// MDN: [Headers](https://developer.mozilla.org/en-US/docs/Web/API/Headers)
pub const Headers = struct {
    transport: Transport = .{},

    /// Returns the values of a header with the given name.
    ///
    /// MDN: [Headers.get](https://developer.mozilla.org/en-US/docs/Web/API/Headers/get)
    pub fn get(self: *const Headers, name: []const u8) ?[]const u8 {
        return self.transport.resHeaderGet(name);
    }

    /// Sets a new value for an existing header inside a Headers object,
    /// or adds the header if it does not already exist.
    ///
    /// MDN: [Headers.set](https://developer.mozilla.org/en-US/docs/Web/API/Headers/set)
    pub fn set(self: *const Headers, name: []const u8, value: []const u8) void {
        self.transport.resHeaderSet(name, value);
    }

    /// Appends a new value onto an existing header inside a Headers object,
    /// or adds the header if it does not already exist.
    ///
    /// MDN: [Headers.append](https://developer.mozilla.org/en-US/docs/Web/API/Headers/append)
    pub fn append(self: *const Headers, name: []const u8, value: []const u8) void {
        self.transport.resHeaderAppend(name, value);
    }
};

/// Sets and deletes cookies on the response.
pub const Cookies = struct {
    transport: Transport = .{},

    /// Sets a cookie on the response.
    ///
    /// MDN: [Cookies](https://developer.mozilla.org/en-US/docs/Web/HTTP/Cookies)
    pub fn set(self: *const Cookies, name: []const u8, value: []const u8, options: ?CookieOptions) void {
        const cookie_options = options orelse CookieOptions{};
        self.transport.resSetCookie(name, value, cookie_options) catch {};
    }

    /// Deletes a cookie by setting it with an expired max-age.
    pub fn delete(self: *const Cookies, name: []const u8, options: ?CookieOptions) void {
        var cookie_options = options orelse CookieOptions{};
        cookie_options.max_age = .zero;
        self.set(name, "", cookie_options);
    }
};

pub const Init = struct {
    arena: std.mem.Allocator,
    transport: Transport = .{},
};

pub fn init(options: Init) Response {
    return .{
        .arena = options.arena,
        .transport = options.transport,
        .headers = .{ .transport = options.transport },
        .cookies = .{ .transport = options.transport },
    };
}

/// Common MIME content types.
///
/// MDN: https://developer.mozilla.org/en-US/docs/Web/HTTP/Basics_of_HTTP/MIME_types/Common_types
///
pub const ContentType = enum {
    // Application types
    @"application/gzip",
    @"application/javascript",
    @"application/json",
    @"application/octet-stream",
    @"application/pdf",
    @"application/wasm",
    @"application/xhtml+xml",
    @"application/xml",
    @"application/x-www-form-urlencoded",

    // Audio types
    @"audio/aac",
    @"audio/mpeg",
    @"audio/ogg",
    @"audio/wav",
    @"audio/webm",

    // Font types
    @"font/otf",
    @"font/ttf",
    @"font/woff",
    @"font/woff2",

    // Image types
    @"image/avif",
    @"image/bmp",
    @"image/gif",
    @"image/jpeg",
    @"image/png",
    @"image/svg+xml",
    @"image/x-icon",
    @"image/tiff",
    @"image/webp",

    // Multipart types
    @"multipart/form-data",

    // Text types
    @"text/css",
    @"text/csv",
    @"text/html",
    @"text/javascript",
    @"text/markdown",
    @"text/plain",
    @"text/xml",

    // Video types
    @"video/mp4",
    @"video/mpeg",
    @"video/ogg",
    @"video/webm",
    @"video/x-msvideo",

    /// The type for a file name's extension, or null when it isn't one listed here.
    pub fn fromPath(path: []const u8) ?ContentType {
        const ext = std.Io.Dir.path.extension(path);
        for (extensions) |e| if (std.ascii.eqlIgnoreCase(ext, e[0])) return e[1];
        return null;
    }

    /// Whether the type is text, so its `Content-Type` can name a charset.
    pub fn isText(ct: ContentType) bool {
        return switch (ct) {
            .@"application/javascript",
            .@"application/json",
            .@"application/xhtml+xml",
            .@"application/xml",
            .@"image/svg+xml",
            => true,
            else => std.mem.startsWith(u8, @tagName(ct), "text/"),
        };
    }

    const extensions = [_]struct { []const u8, ContentType }{
        .{ ".html", .@"text/html" },
        .{ ".htm", .@"text/html" },
        .{ ".xhtml", .@"application/xhtml+xml" },
        .{ ".css", .@"text/css" },
        .{ ".js", .@"text/javascript" },
        .{ ".mjs", .@"text/javascript" },
        .{ ".json", .@"application/json" },
        .{ ".map", .@"application/json" },
        .{ ".txt", .@"text/plain" },
        .{ ".md", .@"text/markdown" },
        .{ ".csv", .@"text/csv" },
        .{ ".xml", .@"application/xml" },
        .{ ".wasm", .@"application/wasm" },
        .{ ".pdf", .@"application/pdf" },
        .{ ".gz", .@"application/gzip" },
        .{ ".svg", .@"image/svg+xml" },
        .{ ".png", .@"image/png" },
        .{ ".jpg", .@"image/jpeg" },
        .{ ".jpeg", .@"image/jpeg" },
        .{ ".gif", .@"image/gif" },
        .{ ".webp", .@"image/webp" },
        .{ ".avif", .@"image/avif" },
        .{ ".bmp", .@"image/bmp" },
        .{ ".tif", .@"image/tiff" },
        .{ ".tiff", .@"image/tiff" },
        .{ ".ico", .@"image/x-icon" },
        .{ ".woff", .@"font/woff" },
        .{ ".woff2", .@"font/woff2" },
        .{ ".ttf", .@"font/ttf" },
        .{ ".otf", .@"font/otf" },
        .{ ".mp3", .@"audio/mpeg" },
        .{ ".wav", .@"audio/wav" },
        .{ ".aac", .@"audio/aac" },
        .{ ".ogg", .@"audio/ogg" },
        .{ ".oga", .@"audio/ogg" },
        .{ ".weba", .@"audio/webm" },
        .{ ".mp4", .@"video/mp4" },
        .{ ".mpeg", .@"video/mpeg" },
        .{ ".ogv", .@"video/ogg" },
        .{ ".webm", .@"video/webm" },
        .{ ".avi", .@"video/x-msvideo" },
    };
};
