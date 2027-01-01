// TLS client connections over std.Io, for the database drivers.
//
// The work is done by the module imported as `tls_backend`: `std.zig`, `openssl.zig`, or the
// app's own. A backend has:
//
//   buffer_len: usize       what the socket's reader and writer need, and half of `buffers`
//   Context                 what a pool's connections share, like its CA certificates
//     fn init(std.mem.Allocator, Files) Context
//     fn deinit(*Context) void
//   Client                  with the fields `reader: std.Io.Reader` and `writer: std.Io.Writer`
//   fn connect(*Context, std.Io, *std.Io.Reader, *std.Io.Writer, buffers: []u8, Options) !Client
//   fn close(*Client) void  frees it; the socket stays open
//
// `connect` returns `error.ReadFailed` or `error.WriteFailed` when the socket failed. Flushing
// `Client.writer` only has to reach the socket's writer, which the caller flushes.
const std = @import("std");
const backend = @import("tls_backend");

pub const buffer_len: usize = backend.buffer_len;
pub const Context = backend.Context;
pub const Client = backend.Client;
pub const close = backend.close;

// `anyerror`, so that callers can name errors that only some backends have.
pub fn connect(ctx: *Context, io: std.Io, input: *std.Io.Reader, output: *std.Io.Writer, buffers: []u8, options: Options) anyerror!Client {
    return backend.connect(ctx, io, input, output, buffers, options);
}

/// Paths of PEM files.
pub const Files = struct {
    /// Certificates to trust, instead of the system's.
    ca: ?[]const u8 = null,
    /// The client's certificate, with its chain.
    cert: ?[]const u8 = null,
    /// The certificate's private key; null if it's in `cert`'s file.
    key: ?[]const u8 = null,
};

pub const Options = struct {
    host: []const u8,
    verify: Verify,
    /// Tell the server which host is wanted.
    sni: bool = true,

    pub const Verify = enum {
        none,
        /// Signed by a trusted CA.
        ca,
        /// And issued for `host`.
        full,
    };
};

pub const SslMode = enum {
    disable,
    prefer,
    require,
    verify_ca,
    verify_full,

    /// Accepts the Postgres spellings and MySQL's `ssl-mode` values.
    pub fn parse(value: []const u8) ?SslMode {
        const map = std.StaticStringMap(SslMode).initComptime(.{
            .{ "disable", .disable },
            .{ "disabled", .disable },
            .{ "allow", .prefer },
            .{ "prefer", .prefer },
            .{ "preferred", .prefer },
            .{ "require", .require },
            .{ "required", .require },
            .{ "verify-ca", .verify_ca },
            .{ "verify_ca", .verify_ca },
            .{ "verify-full", .verify_full },
            .{ "verify_full", .verify_full },
            .{ "verify_identity", .verify_full },
            .{ "verify-identity", .verify_full },
        });
        var buf: [16]u8 = undefined;
        if (value.len > buf.len) return null;
        const lower = buf[0..value.len];
        _ = std.ascii.lowerString(lower, value);
        return map.get(lower);
    }

    pub fn requiresTls(self: SslMode) bool {
        return self != .disable and self != .prefer;
    }

    pub fn verify(self: SslMode) Options.Verify {
        return switch (self) {
            .disable, .prefer, .require => .none,
            .verify_ca => .ca,
            .verify_full => .full,
        };
    }
};

/// The TLS settings of a connection URL.
pub const Url = struct {
    mode: ?SslMode = null,
    files: Files = .{},
    system_ca: bool = false,

    /// Whether `key` is a TLS setting. `value` is borrowed.
    pub fn set(self: *Url, key: []const u8, value: []const u8) error{InvalidUrl}!bool {
        const Key = enum { mode, ca, cert, key };
        const keys = std.StaticStringMap(Key).initComptime(.{
            .{ "sslmode", .mode },   .{ "ssl-mode", .mode }, .{ "ssl_mode", .mode },
            .{ "sslrootcert", .ca }, .{ "ssl-ca", .ca },     .{ "ssl_ca", .ca },
            .{ "sslcert", .cert },   .{ "ssl-cert", .cert }, .{ "ssl_cert", .cert },
            .{ "sslkey", .key },     .{ "ssl-key", .key },   .{ "ssl_key", .key },
        });
        const setting = keys.get(key) orelse return false;
        if (value.len == 0) return error.InvalidUrl;
        switch (setting) {
            .mode => self.mode = SslMode.parse(value) orelse return error.InvalidUrl,
            .ca => if (std.mem.eql(u8, value, "system")) {
                self.system_ca = true;
            } else {
                self.files.ca = value;
            },
            .cert => self.files.cert = value,
            .key => self.files.key = value,
        }
        return true;
    }

    /// A CA is there to be checked against: without a mode it means `verify_full`, and with
    /// `require`, as in libpq, `verify_ca`.
    pub fn sslMode(self: *const Url) SslMode {
        const has_ca = self.system_ca or self.files.ca != null;
        const mode = self.mode orelse return if (has_ca) .verify_full else .prefer;
        return if (has_ca and mode == .require) .verify_ca else mode;
    }
};

pub fn isIpLiteral(host: []const u8) bool {
    _ = std.Io.net.IpAddress.parse(host, 0) catch return false;
    return true;
}

// --- Tests --- //

const t = std.testing;

test "url settings" {
    var url: Url = .{};
    try t.expectEqual(SslMode.prefer, url.sslMode());
    try t.expect(!try url.set("application_name", "web"));
    try t.expect(try url.set("ssl-ca", "/ca.pem"));
    try t.expectEqualStrings("/ca.pem", url.files.ca.?);
    try t.expectEqual(SslMode.verify_full, url.sslMode());
    try t.expect(try url.set("sslmode", "require"));
    try t.expectEqual(SslMode.verify_ca, url.sslMode());
    try t.expect(try url.set("ssl_mode", "DISABLED"));
    try t.expectEqual(SslMode.disable, url.sslMode());
    try t.expectError(error.InvalidUrl, url.set("sslmode", "bogus"));
    try t.expectError(error.InvalidUrl, url.set("sslrootcert", ""));

    var system: Url = .{};
    try t.expect(try system.set("sslrootcert", "system"));
    try t.expectEqual(null, system.files.ca);
    try t.expectEqual(SslMode.verify_full, system.sslMode());
}
