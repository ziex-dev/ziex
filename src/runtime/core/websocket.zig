pub const Client = @import("websocket/Client.zig");
pub const Socket = @import("websocket/Socket.zig");
pub const broadcast = @import("websocket/broadcast.zig").broadcast;

/// Text the server answers with `pong`, without running the socket handler. Browsers can't
/// send protocol pings. Keep in sync with `pkg/ziex/src/runtime/keepalive.ts`.
pub const ping = "zx:ping";
pub const pong = "zx:pong";

pub const Message = Client.Message;
pub const MessageEvent = Client.MessageEvent;
pub const CloseEvent = Client.CloseEvent;
pub const ErrorEvent = Client.ErrorEvent;
pub const CloseOptions = Client.CloseOptions;
pub const ConnectOptions = Client.ConnectOptions;
pub const ReadyState = Client.ReadyState;
pub const Error = Client.Error;
