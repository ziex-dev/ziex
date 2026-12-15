const server = @import("server/Server.zig");

pub const Event = @import("server/Event.zig");
pub const Action = @import("server/Action.zig");
pub const render = @import("server/render.zig");
pub const tree = @import("core/tree.zig");
pub const handlers = @import("server/handlers.zig");

// Legacy --- will be renamed
pub const AppMeta = server.AppMeta;
pub const App = server.App;
pub const app = server.app;

// Legacy -- may be kept
pub const Request = @import("core/http/Request.zig");
pub const Response = @import("core/http/Response.zig");
