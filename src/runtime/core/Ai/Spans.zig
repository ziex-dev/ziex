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

pub fn start(g: Ai.Gen, op: Op, model: ?[]const u8) Telemetry.Span {
    var span = (g.trace orelse Telemetry.Trace.none).start(span_name, .client);
    span.set("gen_ai.operation.name", op);
    span.set("gen_ai.provider.name", g.provider);
    span.set("gen_ai.request.model", model);
    if (g.base_url) |url| if (std.Uri.parse(url)) |uri| {
        if (uri.host) |host| span.set("server.address", switch (host) {
            .raw, .percent_encoded => |h| h,
        });
        span.set("server.port", uri.port);
    } else |_| {};
    return span;
}

pub const Finish = struct {
    reason: ?Ai.Finish = null,
    usage: Ai.Usage = .{},
    err: ?anyerror = null,
};

pub fn finish(span: *Telemetry.Span, f: Finish) void {
    if (!span.recording()) return;
    span.set("zx.ai.finish_reason", f.reason);
    if (f.usage.input_tokens > 0) span.set("gen_ai.usage.input_tokens", f.usage.input_tokens);
    if (f.usage.output_tokens > 0) span.set("gen_ai.usage.output_tokens", f.usage.output_tokens);
    if (f.err) |e| span.fail(e);
    span.end();
}
