pub const Client = @import("websocket/Client.zig");
pub const Conn = @import("websocket/Conn.zig");
pub const Socket = @compileError("zx.websocket.Socket is gone: use `zx.websocket.Conn`, or `zx.Route.Socket` in `Socket*` handlers");
pub const broadcast = @import("websocket/broadcast.zig").broadcast;

pub const Message = Client.Message;
pub const MessageEvent = Client.MessageEvent;
pub const CloseEvent = Client.CloseEvent;
pub const ErrorEvent = Client.ErrorEvent;
pub const CloseOptions = Client.CloseOptions;
pub const ConnectOptions = Client.ConnectOptions;
pub const Keepalive = Client.Keepalive;
pub const ReadyState = Client.ReadyState;
pub const Error = Client.Error;
