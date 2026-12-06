const server = @import("server/Server.zig");

pub const Event = @import("server/Event.zig");
pub const Action = @import("server/Action.zig");
pub const render = @import("server/render.zig");
pub const tree = @import("core/tree.zig");
pub const handlers = @import("server/handlers.zig");

// Calls a page or layout in any form the router accepts, comptime ones included.
const routing = @import("core/App/Router/routing.zig");
pub const callPage = routing.callPage;
pub const callLayout = routing.callLayout;

// Legacy --- will be renamed
pub const SerilizableAppMeta = server.SerilizableAppMeta;
pub const App = server.ServerApp;
pub const server_app = server.server_app;

// Legacy -- may be kept
pub const Request = @import("core/http/Request.zig");
pub const Response = @import("core/http/Response.zig");
