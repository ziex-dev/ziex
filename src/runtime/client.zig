pub const Event = @import("client/Event.zig");
pub const Action = @import("client/Action.zig");
pub const events = @compileError("zx.client.events is gone: use zx.event, e.g. `zx.event.Keyboard`");
pub const jsx = @import("client/jsx.zig").component;
/// Typed browser APIs generated from WebIDL (`zig build gen -- web`).
pub const web = @import("client/web.zig");
pub const Callback = web.Callback;

pub const js = @import("client/js.zig");
pub const rerender = @import("client/reactivity.zig").rerender;
// TODO: this should have it's own place, it's not related to client only
pub const ComponentMeta = @import("client/Client.zig").ComponentMeta;
