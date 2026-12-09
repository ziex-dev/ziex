// `zx.Ai` calls as telemetry spans named `ai`, with OpenTelemetry GenAI attributes:
//   gen_ai.operation.name       chat, generate_content (images)
//   gen_ai.provider.name        the provider's API format: openai, anthropic
//   server.address, server.port from the base URL; nothing else of the URL is recorded
//   gen_ai.request.model, gen_ai.request.max_tokens, gen_ai.request.temperature
//   gen_ai.usage.input_tokens, gen_ai.usage.output_tokens
//   zx.ai.stream, zx.ai.finish_reason, zx.ai.cancelled (a stream closed before its end)
// Prompts and replies are never recorded.
const std = @import("std");
const Ai = @import("../Ai.zig");
const Telemetry = @import("../Telemetry.zig");

pub const span_name = "ai";

pub const Op = enum { chat, generate_content };

pub fn chat(g: Ai.Gen, options: Ai.Text.Options, streaming: bool) Telemetry.Span {
    var span = start(g, .chat, options.model, streaming);
    span.set("gen_ai.request.max_tokens", options.max_tokens);
    span.set("gen_ai.request.temperature", options.temperature);
    return span;
}

pub fn image(g: Ai.Gen, options: Ai.Image.Options, streaming: bool) Telemetry.Span {
    return start(g, .generate_content, options.model, streaming);
}

fn start(g: Ai.Gen, op: Op, model: ?[]const u8, streaming: bool) Telemetry.Span {
    var span = (g.trace orelse Telemetry.Trace.none).start(span_name, .client);
    if (!span.recording()) return span;
    span.set("gen_ai.operation.name", op);
    span.set("zx.ai.stream", streaming);
    const provider = g.provider orelse {
        span.set("gen_ai.request.model", model);
        return span;
    };
    span.set("gen_ai.provider.name", provider);
    switch (provider) {
        inline else => |tag| {
            const P = tag.Type();
            const p: *const P = @ptrCast(@alignCast(g.userdata));
            const default = switch (op) {
                .chat => p.model,
                .generate_content => if (@hasField(P, "image_model")) p.image_model else null,
            };
            span.set("gen_ai.request.model", model orelse default);
            setServer(&span, p.base_url);
        },
    }
    return span;
}

fn setServer(span: *Telemetry.Span, base_url: []const u8) void {
    const uri = std.Uri.parse(base_url) catch return;
    if (uri.host) |host| span.set("server.address", switch (host) {
        .raw, .percent_encoded => |h| h,
    });
    span.set("server.port", uri.port);
}

pub const Finish = struct {
    reason: ?Ai.Finish = null,
    usage: Ai.Usage = .{},
    err: ?anyerror = null,
    cancelled: bool = false,
};

pub fn fail(span: *Telemetry.Span, err: Ai.Error) Ai.Error {
    finish(span, .{ .err = err });
    return err;
}

pub fn finish(span: *Telemetry.Span, f: Finish) void {
    if (!span.recording()) return;
    span.set("zx.ai.finish_reason", f.reason);
    if (f.usage.input_tokens > 0) span.set("gen_ai.usage.input_tokens", f.usage.input_tokens);
    if (f.usage.output_tokens > 0) span.set("gen_ai.usage.output_tokens", f.usage.output_tokens);
    if (f.cancelled) span.set("zx.ai.cancelled", true);
    if (f.err) |e| span.fail(e);
    span.end();
}
