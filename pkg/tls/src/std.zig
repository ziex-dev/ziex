// The default backend: `std.crypto.tls`, patched by `tls.patch`.
const std = @import("std");
const tls = @import("tls");
const patched = @import("std_tls");
const Io = std.Io;
const Bundle = std.crypto.Certificate.Bundle;

const log = std.log.scoped(.tls);

pub const buffer_len = patched.Client.min_buffer_len;
pub const Client = patched.Client;

pub const Context = struct {
    gpa: std.mem.Allocator,
    files: tls.Files,
    lock: Io.RwLock = .init,
    bundle: Bundle = .empty,
    loaded: bool = false,

    pub fn init(gpa: std.mem.Allocator, files: tls.Files) Context {
        return .{ .gpa = gpa, .files = files };
    }

    pub fn deinit(self: *Context) void {
        self.bundle.deinit(self.gpa);
    }

    // On the first verified connect
    fn ensureLoaded(self: *Context, io: Io) !void {
        {
            try self.lock.lockShared(io);
            defer self.lock.unlockShared(io);
            if (self.loaded) return;
        }
        var bundle: Bundle = .empty;
        defer bundle.deinit(self.gpa);
        self.load(io, &bundle) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| {
                log.err("unable to load the CA certificates of {s}: {t}", .{ self.files.ca orelse "the system", e });
                return error.CertificateBundleLoadFailure;
            },
        };
        try self.lock.lock(io);
        defer self.lock.unlock(io);
        if (self.loaded) return;
        std.mem.swap(Bundle, &self.bundle, &bundle);
        self.loaded = true;
    }

    fn load(self: *Context, io: Io, bundle: *Bundle) !void {
        const now = Io.Clock.real.now(io);
        const path = self.files.ca orelse return bundle.rescan(self.gpa, io, now);
        try bundle.addCertsFromFilePath(self.gpa, io, now, .cwd(), path);
        if (bundle.map.count() == 0) return error.NoValidCertificate;
    }
};

pub fn connect(ctx: *Context, io: Io, input: *Io.Reader, output: *Io.Writer, buffers: []u8, options: tls.Options) !Client {
    if (ctx.files.cert != null or ctx.files.key != null) {
        log.err("client certificates need the OpenSSL backend", .{});
        return error.ClientCertificateUnsupported;
    }
    if (options.verify != .none) try ctx.ensureLoaded(io);

    var entropy: [Client.Options.entropy_len]u8 = undefined;
    io.random(&entropy);
    // std sends a host only if it also checks it
    const named = options.sni and !tls.isIpLiteral(options.host);
    return Client.init(input, output, .{
        .host = if (options.verify == .full or named) .{ .explicit = options.host } else .no_verification,
        .ca = if (options.verify != .none) .{ .bundle = .{
            .gpa = ctx.gpa,
            .io = io,
            .lock = &ctx.lock,
            .bundle = &ctx.bundle,
        } } else .no_verification,
        .read_buffer = buffers[0..buffer_len],
        .write_buffer = buffers[buffer_len..][0..buffer_len],
        .entropy = &entropy,
        .realtime_now = Io.Clock.real.now(io),
    });
}

pub fn close(_: *Client) void {}
