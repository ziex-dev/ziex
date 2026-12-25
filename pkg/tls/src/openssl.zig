// The OpenSSL backend, which also fits its forks, like BoringSSL and LibreSSL. OpenSSL only sees
// memory: the socket is read and written here, through std.Io.
const std = @import("std");
const tls = @import("tls");
const Io = std.Io;

const log = std.log.scoped(.tls);

pub const buffer_len = 17 * 1024;

pub const Context = struct {
    gpa: std.mem.Allocator,
    files: tls.Files,
    mutex: Io.Mutex = .init,
    ctx: ?*c.SSL_CTX = null,
    ca_loaded: bool = false,

    pub fn init(gpa: std.mem.Allocator, files: tls.Files) Context {
        return .{ .gpa = gpa, .files = files };
    }

    pub fn deinit(self: *Context) void {
        if (self.ctx) |ctx| c.SSL_CTX_free(ctx);
    }

    fn get(self: *Context, io: Io, verify: bool) !*c.SSL_CTX {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const ctx = self.ctx orelse ctx: {
            const ctx = try self.create();
            self.ctx = ctx;
            break :ctx ctx;
        };
        if (verify and !self.ca_loaded) {
            c.ERR_clear_error();
            const ok = if (self.files.ca) |path| ok: {
                const path_z = try self.gpa.dupeSentinel(u8, path, 0);
                defer self.gpa.free(path_z);
                break :ok c.SSL_CTX_load_verify_locations(ctx, path_z, null);
            } else c.SSL_CTX_set_default_verify_paths(ctx);
            if (ok != 1) {
                logError("unable to load the CA certificates");
                return error.CertificateBundleLoadFailure;
            }
            self.ca_loaded = true;
        }
        return ctx;
    }

    fn create(self: *Context) !*c.SSL_CTX {
        c.ERR_clear_error();
        const ctx = c.SSL_CTX_new(c.TLS_client_method() orelse return error.TlsInitializationFailed) orelse {
            logError("unable to set up OpenSSL");
            return error.TlsInitializationFailed;
        };
        errdefer c.SSL_CTX_free(ctx);
        if (c.zx_tls_set_min_version(ctx) != 1) return error.TlsInitializationFailed;
        // else an encrypted key asks for its password on the terminal
        c.SSL_CTX_set_default_passwd_cb(ctx, noPassword);

        const cert = self.files.cert orelse {
            if (self.files.key == null) return ctx;
            log.err("a client key needs its certificate", .{});
            return error.ClientCertificateLoadFailure;
        };
        const cert_z = try self.gpa.dupeSentinel(u8, cert, 0);
        defer self.gpa.free(cert_z);
        const key_z = try self.gpa.dupeSentinel(u8, self.files.key orelse cert, 0);
        defer self.gpa.free(key_z);
        if (c.SSL_CTX_use_certificate_chain_file(ctx, cert_z) != 1 or
            c.SSL_CTX_use_PrivateKey_file(ctx, key_z, c.SSL_FILETYPE_PEM) != 1)
        {
            logError("unable to load the client certificate");
            return error.ClientCertificateLoadFailure;
        }
        return ctx;
    }

    fn noPassword(_: ?[*]u8, _: c_int, _: c_int, _: ?*anyopaque) callconv(.c) c_int {
        return 0;
    }
};

pub const Client = struct {
    reader: Io.Reader,
    writer: Io.Writer,
    session: Session,

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Client = @alignCast(@fieldParentPtr("reader", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        if (dest.len == 0) return 0;
        const n = try self.session.read(dest);
        w.advance(n);
        return n;
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Client = @alignCast(@fieldParentPtr("writer", w));
        try self.session.write(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.session.write(bytes);
            n += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try self.session.write(last);
        return n + last.len * splat;
    }
};

const Session = struct {
    ssl: *c.SSL,
    /// Owned by `ssl`.
    received: *c.BIO,
    to_send: *c.BIO,
    input: *Io.Reader,
    output: *Io.Writer,

    fn handshake(self: *Session, verify: bool) !void {
        while (true) {
            c.ERR_clear_error();
            const rc = c.SSL_do_handshake(self.ssl);
            const status = c.SSL_get_error(self.ssl, rc);
            if (rc == 1) {
                try self.send();
                return self.output.flush();
            }
            if (status == c.SSL_ERROR_WANT_READ) {
                try self.send();
                try self.output.flush();
                self.receive() catch |err| switch (err) {
                    error.EndOfStream => return error.TlsConnectionTruncated,
                    error.ReadFailed => |e| return e,
                };
                continue;
            }
            const err = self.failure(verify);
            // the alert that tells the server why
            self.send() catch return err;
            self.output.flush() catch return err;
            return err;
        }
    }

    fn failure(self: *Session, verify: bool) anyerror {
        const result = c.SSL_get_verify_result(self.ssl);
        if (verify and result != c.X509_V_OK) {
            log.err("certificate not verified: {s}", .{c.X509_verify_cert_error_string(result)});
            return switch (result) {
                c.X509_V_ERR_CERT_HAS_EXPIRED => error.CertificateExpired,
                c.X509_V_ERR_HOSTNAME_MISMATCH, c.X509_V_ERR_IP_ADDRESS_MISMATCH => error.CertificateHostMismatch,
                else => error.TlsCertificateNotVerified,
            };
        }
        logError("handshake failed");
        return error.TlsHandshakeFailed;
    }

    fn read(self: *Session, dest: []u8) Io.Reader.Error!usize {
        while (true) {
            c.ERR_clear_error();
            const n = c.SSL_read(self.ssl, dest.ptr, @intCast(@min(dest.len, std.math.maxInt(c_int))));
            if (n > 0) return @intCast(n);
            switch (c.SSL_get_error(self.ssl, n)) {
                c.SSL_ERROR_ZERO_RETURN => return error.EndOfStream,
                c.SSL_ERROR_WANT_READ => {
                    if (c.BIO_ctrl_pending(self.to_send) > 0) {
                        self.send() catch return error.ReadFailed;
                        self.output.flush() catch return error.ReadFailed;
                    }
                    // an end without a close_notify may be an attacker's
                    self.receive() catch return error.ReadFailed;
                },
                else => return error.ReadFailed,
            }
        }
    }

    fn write(self: *Session, bytes: []const u8) Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            // at most a record, so that little is held in memory
            const chunk = rest[0..@min(rest.len, 16 * 1024)];
            c.ERR_clear_error();
            const n = c.SSL_write(self.ssl, chunk.ptr, @intCast(chunk.len));
            const status = c.SSL_get_error(self.ssl, n);
            try self.send();
            if (n > 0) {
                rest = rest[@intCast(n)..];
            } else if (status == c.SSL_ERROR_WANT_READ) {
                try self.output.flush();
                self.receive() catch return error.WriteFailed;
            } else return error.WriteFailed;
        }
    }

    fn send(self: *Session) Io.Writer.Error!void {
        while (c.BIO_ctrl_pending(self.to_send) > 0) {
            const dest = try self.output.writableSliceGreedy(1);
            const n = c.BIO_read(self.to_send, dest.ptr, @intCast(@min(dest.len, std.math.maxInt(c_int))));
            if (n <= 0) return error.WriteFailed;
            self.output.advance(@intCast(n));
        }
    }

    fn receive(self: *Session) Io.Reader.Error!void {
        const bytes = try self.input.peekGreedy(1);
        const n = c.BIO_write(self.received, bytes.ptr, @intCast(@min(bytes.len, std.math.maxInt(c_int))));
        if (n <= 0) return error.ReadFailed;
        self.input.toss(@intCast(n));
    }
};

pub fn connect(context: *Context, io: Io, input: *Io.Reader, output: *Io.Writer, buffers: []u8, options: tls.Options) !Client {
    const verify = options.verify != .none;
    const ctx = try context.get(io, verify);
    c.ERR_clear_error();
    const ssl = c.SSL_new(ctx) orelse return error.OutOfMemory;
    errdefer c.SSL_free(ssl);

    const received = c.BIO_new(c.BIO_s_mem()) orelse return error.OutOfMemory;
    const to_send = c.BIO_new(c.BIO_s_mem()) orelse {
        _ = c.BIO_free(received);
        return error.OutOfMemory;
    };
    c.SSL_set_bio(ssl, received, to_send);
    c.SSL_set_connect_state(ssl);

    const host = try context.gpa.dupeSentinel(u8, options.host, 0);
    defer context.gpa.free(host);
    const is_ip = tls.isIpLiteral(host);
    if (options.sni and !is_ip and c.zx_tls_set_host(ssl, host) != 1) return error.TlsInitializationFailed;
    c.SSL_set_verify(ssl, if (verify) c.SSL_VERIFY_PEER else c.SSL_VERIFY_NONE, null);
    if (options.verify == .full) {
        const param = c.SSL_get0_param(ssl) orelse return error.TlsInitializationFailed;
        c.X509_VERIFY_PARAM_set_hostflags(param, c.X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS);
        const ok = if (is_ip) c.X509_VERIFY_PARAM_set1_ip_asc(param, host) else c.X509_VERIFY_PARAM_set1_host(param, host, host.len);
        // never go on unchecked
        if (ok != 1) return error.TlsInitializationFailed;
    }

    var session: Session = .{ .ssl = ssl, .received = received, .to_send = to_send, .input = input, .output = output };
    try session.handshake(verify);
    return .{
        .session = session,
        .reader = .{ .buffer = buffers[0..buffer_len], .vtable = &.{ .stream = Client.stream }, .seek = 0, .end = 0 },
        .writer = .{ .buffer = buffers[buffer_len..][0..buffer_len], .vtable = &.{ .drain = Client.drain } },
    };
}

pub fn close(client: *Client) void {
    c.SSL_free(client.session.ssl);
}

fn logError(what: []const u8) void {
    var buf: [256]u8 = undefined;
    c.zx_tls_last_error(&buf, buf.len);
    log.err("{s}: {s}", .{ what, std.mem.sliceTo(&buf, 0) });
}

const c = struct {
    const SSL_CTX = opaque {};
    const SSL = opaque {};
    const BIO = opaque {};
    const Method = opaque {};
    const VerifyParam = opaque {};

    const SSL_FILETYPE_PEM = 1;
    const SSL_VERIFY_NONE = 0;
    const SSL_VERIFY_PEER = 1;
    const SSL_ERROR_WANT_READ = 2;
    const SSL_ERROR_ZERO_RETURN = 6;
    const X509_V_OK = 0;
    const X509_V_ERR_CERT_HAS_EXPIRED = 10;
    const X509_V_ERR_HOSTNAME_MISMATCH = 62;
    const X509_V_ERR_IP_ADDRESS_MISMATCH = 64;
    const X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS = 4;

    extern fn zx_tls_set_host(*SSL, [*:0]const u8) c_int;
    extern fn zx_tls_set_min_version(*SSL_CTX) c_int;
    extern fn zx_tls_last_error([*]u8, usize) void;

    extern fn ERR_clear_error() void;
    extern fn TLS_client_method() ?*const Method;
    extern fn SSL_CTX_new(*const Method) ?*SSL_CTX;
    extern fn SSL_CTX_free(*SSL_CTX) void;
    extern fn SSL_CTX_set_default_passwd_cb(*SSL_CTX, *const fn (?[*]u8, c_int, c_int, ?*anyopaque) callconv(.c) c_int) void;
    extern fn SSL_CTX_set_default_verify_paths(*SSL_CTX) c_int;
    extern fn SSL_CTX_load_verify_locations(*SSL_CTX, ?[*:0]const u8, ?[*:0]const u8) c_int;
    extern fn SSL_CTX_use_certificate_chain_file(*SSL_CTX, [*:0]const u8) c_int;
    extern fn SSL_CTX_use_PrivateKey_file(*SSL_CTX, [*:0]const u8, c_int) c_int;
    extern fn SSL_new(*SSL_CTX) ?*SSL;
    extern fn SSL_free(*SSL) void;
    extern fn SSL_set_bio(*SSL, *BIO, *BIO) void;
    extern fn SSL_set_connect_state(*SSL) void;
    extern fn SSL_set_verify(*SSL, c_int, ?*const anyopaque) void;
    extern fn SSL_get0_param(*SSL) ?*VerifyParam;
    extern fn SSL_get_verify_result(*const SSL) c_long;
    extern fn SSL_do_handshake(*SSL) c_int;
    extern fn SSL_get_error(*const SSL, c_int) c_int;
    extern fn SSL_read(*SSL, [*]u8, c_int) c_int;
    extern fn SSL_write(*SSL, [*]const u8, c_int) c_int;
    extern fn BIO_s_mem() ?*const anyopaque;
    extern fn BIO_new(?*const anyopaque) ?*BIO;
    extern fn BIO_free(*BIO) c_int;
    extern fn BIO_read(*BIO, [*]u8, c_int) c_int;
    extern fn BIO_write(*BIO, [*]const u8, c_int) c_int;
    extern fn BIO_ctrl_pending(*BIO) usize;
    extern fn X509_VERIFY_PARAM_set_hostflags(*VerifyParam, c_uint) void;
    extern fn X509_VERIFY_PARAM_set1_host(*VerifyParam, [*:0]const u8, usize) c_int;
    extern fn X509_VERIFY_PARAM_set1_ip_asc(*VerifyParam, [*:0]const u8) c_int;
    extern fn X509_verify_cert_error_string(c_long) [*:0]const u8;
};
