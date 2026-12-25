const Wasm = @This();

const std = @import("std");
const zx = @import("../../../root.zig");
const builtin = @import("builtin");
const Email = @import("../Email.zig");
const Wire = @import("../Wire.zig");
const host = @import("../../wasm/imports.zig");

// Sends through a host email binding, e.g. `new Ziex({ email: "EMAIL" })`. The
// message is Cloudflare Email Service's `send()` shape, so its binding works as is
// and any other runtime can provide an object with the same `send`.
binding: []const u8 = "default",

pub const Env = enum {
    binding,

    // The environment variable name.
    pub fn key(self: Env) []const u8 {
        return switch (self) {
            .binding => "EMAIL_BINDING",
        };
    }
};

pub fn email(w: *Wasm) Email {
    return .{ .userdata = w, .vtable = &.{ .send = &send } };
}

// The message as `Wire` rows, one per part, mirrored in `pkg/ziex/src/runtime/email.ts`:
// ["from" | "to" | "cc" | "bcc" | "replyTo", email, name], ["subject" | "text" | "html", value],
// ["header", name, value], ["attachment", bytes, filename, type, disposition, contentId].
// Attachments cross as raw bytes; the host hands bindings the message in `send()`'s shape.
pub const Message = struct {
    pub fn encode(arena: std.mem.Allocator, m: Email.Message) std.mem.Allocator.Error![]const u8 {
        var rows: std.ArrayList([]const Wire.Value) = .empty;
        try rows.append(arena, try row(arena, .{ "from", m.from.email, m.from.name }));
        inline for (.{ "to", "cc", "bcc" }) |kind| {
            for (@field(m, kind)) |a| try rows.append(arena, try row(arena, .{ kind, a.email, a.name }));
        }
        // `send()` takes one Reply-To, so several go as one RFC 5322 address list.
        if (m.reply_to.len == 1) {
            try rows.append(arena, try row(arena, .{ "replyTo", m.reply_to[0].email, m.reply_to[0].name }));
        } else if (m.reply_to.len > 1) {
            var aw: std.Io.Writer.Allocating = .init(arena);
            for (m.reply_to, 0..) |a, i| {
                if (i > 0) aw.writer.writeAll(", ") catch return error.OutOfMemory;
                aw.writer.print("{f}", .{a}) catch return error.OutOfMemory;
            }
            try rows.append(arena, try row(arena, .{ "replyTo", aw.written(), null }));
        }
        try rows.append(arena, try row(arena, .{ "subject", m.subject }));
        if (m.text) |t| try rows.append(arena, try row(arena, .{ "text", t }));
        if (m.html) |h| try rows.append(arena, try row(arena, .{ "html", h }));
        for (m.headers) |h| try rows.append(arena, try row(arena, .{ "header", h.name, h.value }));
        for (m.attachments) |a| try rows.append(arena, try row(arena, .{
            "attachment",
            Wire.Value{ .blob = a.content },
            a.filename,
            a.content_type orelse "application/octet-stream",
            if (a.content_id != null) "inline" else "attachment",
            a.content_id,
        }));

        var aw: std.Io.Writer.Allocating = .init(arena);
        Wire.encodeRows(&aw.writer, rows.items) catch return error.OutOfMemory;
        return aw.written();
    }

    fn row(arena: std.mem.Allocator, values: anytype) std.mem.Allocator.Error![]const Wire.Value {
        const out = try arena.alloc(Wire.Value, values.len);
        inline for (values, 0..) |v, i| out[i] = .of(v);
        return out;
    }
};

// The host replies `[true, messageId]` or `[false, code, message]`.
fn send(userdata: ?*anyopaque, allocator: std.mem.Allocator, m: Email.Message) Email.Error!Email.Sent {
    if (comptime !zx.platform.isWasmServer()) return error.Unavailable;
    const w: *Wasm = @ptrCast(@alignCast(userdata));

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const payload = try Message.encode(arena, m);
    var out: [*]u8 = undefined;
    const n = host.wait(.email_send, .{ w.binding, payload, &out });
    if (n == host.missing or n == host.unsupported) return error.Unavailable;
    if (n <= 0) return error.ApiError;

    const owned = host.owned(out, n);
    defer host.free(owned);
    const reply = Wire.decodeArgs(arena, owned) catch return error.InvalidResponse;
    if (reply.len < 2 or reply[0] != .boolean) return error.InvalidResponse;

    if (!reply[0].boolean) {
        const code = text(reply[1]) orelse "";
        const message = if (reply.len > 2) text(reply[2]) orelse "" else "";
        std.log.scoped(.zx_email).warn("{s}: {s}", .{ code, message });
        return errorFromCode(code);
    }
    return .{ .id = if (text(reply[1])) |id| try allocator.dupe(u8, id) else null };
}

fn text(v: Wire.Value) ?[]const u8 {
    return if (v == .text) v.text else null;
}

// Cloudflare Email Service error codes; other bindings may throw the same.
pub fn errorFromCode(code: []const u8) Email.Error {
    const map = std.StaticStringMap(Email.Error).initComptime(.{
        .{ "E_RATE_LIMIT_EXCEEDED", error.RateLimited },
        .{ "E_DAILY_LIMIT_EXCEEDED", error.RateLimited },
        .{ "E_SENDER_NOT_VERIFIED", error.Unauthorized },
        .{ "E_SENDER_DOMAIN_NOT_AVAILABLE", error.Unauthorized },
        .{ "E_SENDER_DOMAIN_NOT_CONFIGURED", error.Unauthorized },
        .{ "E_RECIPIENT_NOT_ALLOWED", error.Unauthorized },
        .{ "E_RECIPIENT_PLAN_RESTRICTED", error.Unauthorized },
        .{ "E_ACCOUNT_SUSPENDED", error.Unauthorized },
        .{ "E_EMAIL_SENDING_NOT_READY", error.Unavailable },
        .{ "E_INTERNAL_SERVER_ERROR", error.ApiError },
        .{ "E_DELIVERY_FAILED", error.ApiError },
    });
    if (map.get(code)) |err| return err;
    return if (std.mem.startsWith(u8, code, "E_")) error.Rejected else error.ApiError;
}
