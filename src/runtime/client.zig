pub const Event = @import("client/Event.zig");
pub const Action = @import("client/Action.zig");
pub const Worker = @import("client/Worker.zig");
pub const events = @compileError("zx.client.events is gone: use zx.event, e.g. `zx.event.Keyboard`");
pub const jsx = @import("client/jsx.zig").component;
/// Typed browser APIs generated from WebIDL (`zig build gen -- web`).
pub const web = if (js.enabled) @import("client/web.zig") else @compileError("zx.client.web is browser-only: guard with `if (zx.platform.isClient())`");
pub const Callback = js.Callback;

pub const js = @import("client/js.zig");
pub const rerender = @import("client/reactivity.zig").rerender;
// TODO: this should have it's own place, it's not related to client only
pub const ComponentMeta = @import("client/Client.zig").ComponentMeta;
