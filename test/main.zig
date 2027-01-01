const std = @import("std");

test {
    _ = @import("core/ast.zig");
    _ = @import("core/chk.zig");
    _ = @import("core/build.zig");
    _ = @import("cli/fmt.zig");
    _ = @import("cli/transpile.zig");
    _ = @import("cli/cli.zig");
    _ = @import("core/net.zig");
    _ = @import("core/net/http.zig");
    _ = @import("core/server.zig");
    _ = @import("core/server/handlers.zig");
    _ = @import("core/server/static_files.zig");
    _ = @import("core/server/pipeline.zig");
    _ = @import("core/proxy.zig");
    _ = @import("core/schema.zig");
    _ = @import("core/zxon.zig");
    _ = @import("core/html.zig");
    _ = @import("core/props.zig");
    _ = @import("core/component.zig");
    _ = @import("core/comptime.zig");
    _ = @import("core/routing.zig");
    _ = @import("core/static.zig");
    _ = @import("core/vdom.zig");
    _ = @import("core/csr.zig");
    _ = @import("core/dx.zig");
    _ = @import("core/dwarf.zig");
    _ = @import("core/db.zig");
    _ = @import("core/telemetry.zig");
    _ = @import("core/db_postgres.zig");
    _ = @import("core/db_mysql.zig");
    _ = @import("core/wire.zig");
    _ = @import("core/web.zig");
    _ = @import("core/cache.zig");
    _ = @import("core/kv.zig");
    _ = @import("core/heap.zig");
    _ = @import("core/worker.zig");
    _ = @import("core/secrets.zig");
    _ = @import("core/ai.zig");
    _ = @import("core/flag.zig");
    _ = @import("core/email.zig");
    _ = @import("core/queue.zig");
    _ = @import("core/bucket.zig");
    _ = @import("core/storage.zig");
    _ = @import("core/services.zig");
    _ = @import("core/auth.zig");
    _ = @import("core/mcp.zig");
    _ = @import("core/stream.zig");
    _ = @import("core/style.zig");
    _ = @import("core/mdzx.zig");
    _ = @import("core/parse.zig");
    _ = @import("core/pubsub.zig");
    _ = @import("core/websocket.zig");
    _ = @import("cli/lsp.zig");
    _ = @import("cli/dev.zig");
    _ = @import("cli/bundle.zig");
    _ = @import("cli/mcp.zig");
    _ = @import("cli/dap.zig");
    _ = @import("util/sig.zig");
    _ = @import("util/sitemap.zig");
    _ = @import("core/whitespace.zig");
}

pub const std_options = std.Options{
    .log_level = .info,
    .log_scope_levels = &[_]std.log.ScopeLevel{
        .{ .scope = .zx_transpiler, .level = .info },
    },
};
