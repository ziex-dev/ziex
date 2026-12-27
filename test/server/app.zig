const zx = @import("zx");

pub const pages = struct {
    pub const events = @import("pages/events.zig");
    pub const actions = @import("pages/actions.zig");
};

pub const modules = .{
    .{ "pages/events.zig", pages.events, false },
    .{ "pages/actions.zig", pages.actions, false },
};

const auth = @import("routes/auth/routes.zig");
pub const auth_app = @import("routes/auth/app.zig");
pub const mcp_oauth = @import("routes/mcp_oauth.zig");
const proxy = @import("routes/proxy.zig");
const folders = @import("routes/folders.zig");
pub const pipeline = @import("routes/pipeline.zig");
pub const routes_streamed = @import("routes/streamed.zig");

pub const routes = [_]zx.App.Route{
    .{ .path = "/", .route = @import("routes/root.zig") },
    .{ .path = "/echo", .route = @import("routes/echo.zig") },
    .{ .path = "/headers", .route = @import("routes/headers.zig") },
    .{ .path = "/json", .route = @import("routes/json.zig") },
    .{ .path = "/schema", .route = @import("routes/schema.zig") },
    .{ .path = "/redirect", .route = @import("routes/redirect.zig") },
    .{ .path = "/slow", .route = @import("routes/slow.zig") },
    .{ .path = "/streamed", .route = routes_streamed },
    .{ .path = "/ws", .route = @import("routes/ws.zig") },
    .{ .path = "/ai/openai/chat/completions", .route = @import("routes/ai/openai_chat.zig") },
    .{ .path = "/ai/openai/images/generations", .route = @import("routes/ai/openai_images.zig") },
    .{ .path = "/ai/anthropic/messages", .route = @import("routes/ai/anthropic_messages.zig") },
    .{ .path = "/ai/limited/chat/completions", .route = @import("routes/ai/limited.zig") },
    .{ .path = "/flag/ofrep/ofrep/v1/evaluate/flags/:key", .route = @import("routes/flag/ofrep.zig") },
    .{ .path = "/flag/flagship/accounts/:account/flagship/apps/:app/evaluate", .route = @import("routes/flag/flagship.zig") },
    .{ .path = "/email/resend/emails", .route = @import("routes/email/resend.zig") },
    .{ .path = "/s3/*", .route = @import("routes/bucket/s3.zig") },
    .{ .path = "/auth/*", .route = auth.handler },
    .{ .path = "/auth/me", .route = auth.me, .proxy = auth.me },
    .{ .path = "/auth/provider/token", .route = auth.provider_token },
    .{ .path = "/auth/provider/user", .route = auth.provider_user },
    .{ .path = "/mcp", .route = @import("routes/mcp.zig") },
    .{ .path = "/secure/mcp/*", .route = mcp_oauth.api },
    .{ .path = "/.well-known/*", .route = mcp_oauth.api },
    .{ .path = "/secure/consent", .route = mcp_oauth.consent },
    .{ .path = "/proxy", .route = proxy.root, .proxy = proxy.root },
    .{ .path = "/proxy/inner", .route = proxy.inner, .proxy = proxy.inner },
    .{ .path = "/proxy/inner/page", .page = proxy.page, .proxy = proxy.page },
    .{ .path = "/proxy/guard", .route = proxy.guard, .proxy = proxy.guard },
    .{ .path = "/proxy/after", .route = proxy.after, .proxy = proxy.after },
    .{ .path = "/proxy/fail", .route = proxy.fail, .proxy = proxy.fail },
    .{ .path = "/proxy/items/:id", .route = proxy.item, .proxy = proxy.item },
    .{ .path = "/proxy/items/:id/detail", .route = proxy.item_detail },
    .{ .path = "/pipeline/cached", .page = pipeline.cached },
    .{ .path = "/pipeline/broken", .page = pipeline.broken },
    .{ .path = "/pipeline/missing", .page = pipeline.missing },
    .{ .path = "/pipeline/streamed", .page = pipeline.streamed },
    .{ .path = "/pipeline/post", .route = pipeline.post_only },
    .{ .path = "/pipeline/declared", .route = pipeline.declared },
    .{ .path = "/pipeline/referrer", .route = pipeline.referrer },
    .{ .path = "/pipeline/data", .route = pipeline.data },
    .{ .path = "/assets/routed/*", .route = pipeline.routed },
    .{ .path = "/nav", .layout = pipeline.nav, .page = pipeline.nav_page },
    .{ .path = "/nav/a", .page = pipeline.nav_page },
    .{ .path = "/nav/b", .page = pipeline.nav_page },
    .{ .path = "/folders/:name", .page = folders.name },
    .{ .path = "/folders/plain", .layout = folders.plain, .notfound = folders.plain, .@"error" = folders.plain, .proxy = folders.plain },
    .{ .path = "/folders/plain/page", .page = folders.name },
    .{ .path = "/folders/plain/broken", .page = folders.broken },
    .{ .path = "/events", .page = pages.events },
    .{ .path = "/events/other", .page = pages.events },
    .{ .path = "/actions", .page = pages.actions },
    .{ .path = "/actions/guarded", .page = pages.actions, .route = proxy.members, .proxy = proxy.members },
};

pub const RoutePaths = enum {
    @"/",
    @"/echo",
    @"/headers",
    @"/json",
    @"/schema",
    @"/redirect",
    @"/slow",
    @"/streamed",
    @"/ws",
    @"/ai/openai/chat/completions",
    @"/ai/openai/images/generations",
    @"/ai/anthropic/messages",
    @"/ai/limited/chat/completions",
    @"/flag/ofrep/ofrep/v1/evaluate/flags/:key",
    @"/flag/flagship/accounts/:account/flagship/apps/:app/evaluate",
    @"/email/resend/emails",
    @"/s3/*",
    @"/auth/*",
    @"/auth/me",
    @"/auth/provider/token",
    @"/auth/provider/user",
    @"/mcp",
    @"/secure/mcp/*",
    @"/.well-known/*",
    @"/secure/consent",
    @"/proxy",
    @"/proxy/inner",
    @"/proxy/inner/page",
    @"/proxy/guard",
    @"/proxy/after",
    @"/proxy/fail",
    @"/proxy/items/:id",
    @"/proxy/items/:id/detail",
    @"/pipeline/cached",
    @"/pipeline/broken",
    @"/pipeline/missing",
    @"/pipeline/streamed",
    @"/pipeline/post",
    @"/pipeline/declared",
    @"/pipeline/referrer",
    @"/pipeline/data",
    @"/assets/routed/*",
    @"/nav",
    @"/nav/a",
    @"/nav/b",
    @"/events",
    @"/events/other",
    @"/actions",
    @"/actions/guarded",
};

pub const components = [_]zx.client.ComponentMeta{};
