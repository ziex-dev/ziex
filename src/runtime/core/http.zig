const std = @import("std");

pub const Transport = @import("http/Transport.zig");
pub const Request = @import("http/Request.zig");
pub const Response = @import("http/Response.zig");
pub const Client = @import("http/Client.zig");
pub const Form = @import("http/Form.zig");
pub const File = @import("http/File.zig");
pub const Conn = @import("http/Conn.zig");

/// `raw` as `T`: `[]const u8`, an int, a float, a bool (`true`/`1`/`on` or
/// `false`/`0`/`off`) or an enum tag name. Null when it doesn't parse. Behind
/// every `as(name, T)` on `Query`, `Params`, `Cookies` and `Form`.
pub fn parseValue(comptime T: type, raw: []const u8) ?T {
    if (T == []const u8) return raw;
    return switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, raw, 10) catch null,
        .float => std.fmt.parseFloat(T, raw) catch null,
        .bool => if (oneOf(raw, &.{ "true", "1", "on" })) true else if (oneOf(raw, &.{ "false", "0", "off" })) false else null,
        .@"enum" => std.meta.stringToEnum(T, raw),
        else => @compileError("parseValue: unsupported type " ++ @typeName(T)),
    };
}

fn oneOf(raw: []const u8, comptime options: []const []const u8) bool {
    inline for (options) |o| if (std.mem.eql(u8, raw, o)) return true;
    return false;
}

/// HTTP request methods - re-exported from std.http.Method for convenience.
///
/// https://developer.mozilla.org/en-US/docs/Web/HTTP/Methods
///
/// Includes useful methods:
/// - `requestHasBody()`: Returns true if request of this method can have a body
/// - `responseHasBody()`: Returns true if response to this method can have a body
/// - `safe()`: Returns true if this method doesn't alter server state
/// - `idempotent()`: Returns true if identical requests have the same effect
/// - `cacheable()`: Returns true if response can be cached
///
/// **Note:** Unlike some HTTP libraries, std.http.Method does not have an "OTHER"
/// variant for unknown methods. All standard HTTP methods are supported.
/// TODO: move to using own custom Method type that includes an "OTHER" variant for non-standard methods.
pub const Method = std.http.Method;

/// HTTP protocol versions.
pub const Version = std.http.Version;

/// HTTP status codes - re-exported from std.http.Status for convenience.
///
/// https://developer.mozilla.org/en-US/docs/Web/HTTP/Status
///
/// Includes useful methods:
/// - `phrase()`: Returns the status message (e.g., "OK", "Not Found")
/// - `class()`: Returns the status class (.informational, .success, .redirect, .client_error, .server_error)
pub const Status = std.http.Status;

// What reading a bad request fails with. Uncaught, it is sent with its `errorStatus`.
pub const RequestError = error{
    MissingBody,
    // Not valid in its format, e.g. a JSON syntax error.
    MalformedBody,
    // Well-formed, but doesn't fit the type.
    InvalidBody,
    MissingContentType,
    UnsupportedMediaType,
    MissingQueryParam,
    InvalidQueryParam,
};

// The status an uncaught error is sent with: 500 unless it is a `RequestError`.
pub fn errorStatus(err: anyerror) Status {
    return switch (err) {
        error.MissingBody, error.MalformedBody, error.MissingQueryParam, error.InvalidQueryParam => .bad_request,
        error.MissingContentType, error.UnsupportedMediaType => .unsupported_media_type,
        error.InvalidBody => .unprocessable_content,
        else => .internal_server_error,
    };
}

/// HTTP header name/value pair.
pub const Header = std.http.Header;

/// Options for setting cookies.
///
/// https://developer.mozilla.org/en-US/docs/Web/HTTP/Cookies
pub const CookieOptions = struct {
    /// Specifies the URL path that must exist in the requested URL.
    path: []const u8 = "",
    /// Specifies allowed hosts to receive the cookie.
    domain: []const u8 = "",
    /// The cookie's lifetime, sent as whole seconds. Zero or negative expires it now.
    max_age: ?std.Io.Duration = null,
    /// Indicates that the cookie is sent only over HTTPS.
    secure: bool = false,
    /// Forbids JavaScript from accessing the cookie.
    http_only: bool = false,
    /// Indicates the cookie should be stored using partitioned storage.
    partitioned: bool = false,
    /// Controls whether the cookie is sent with cross-site requests.
    same_site: ?SameSite = null,

    pub fn maxAgeSeconds(self: CookieOptions) ?i32 {
        const age = self.max_age orelse return null;
        return std.math.lossyCast(i32, age.toSeconds());
    }

    pub const SameSite = enum {
        lax,
        strict,
        none,
    };
};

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

    // The media type of a `Content-Type` header, without its parameters.
    pub fn essence(header: []const u8) []const u8 {
        const end = std.mem.findScalar(u8, header, ';') orelse header.len;
        return std.mem.trim(u8, header[0..end], " \t");
    }

    // The listed type a `Content-Type` header names, ignoring case and parameters.
    pub fn fromHeader(header: []const u8) ?ContentType {
        const media_type = essence(header);
        for (std.enums.values(ContentType)) |ct| if (std.ascii.eqlIgnoreCase(media_type, @tagName(ct))) return ct;
        return null;
    }

    // https://mimesniff.spec.whatwg.org/#json-mime-type
    pub fn isJson(header: []const u8) bool {
        const media_type = essence(header);
        const slash = std.mem.findScalar(u8, media_type, '/') orelse return false;
        if (slash == 0) return false;
        return std.ascii.eqlIgnoreCase(media_type, "application/json") or
            std.ascii.eqlIgnoreCase(media_type, "text/json") or
            std.ascii.endsWithIgnoreCase(media_type[slash + 1 ..], "+json");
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
