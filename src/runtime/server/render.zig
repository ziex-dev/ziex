const std = @import("std");
const zx = @import("../../root.zig");
const html_util = zx.util.html;

/// Applies streamed `<template for>` sections where the parser doesn't (Declarative
/// Partial Updates): a template replaces its `<?start name=…>…<?end>` range, markers
/// included. Natively applied templates never enter the DOM, so this never repeats them.
/// See more: https://github.com/WICG/declarative-partial-updates
/// This is still in development, but latest chrome already ships the feature we need natively
pub const streaming_bootstrap_script = "<script>" ++ @embedFile("template_for.js") ++ "</script>";

/// Async component collected during streaming
pub const AsyncComponent = struct {
    id: u32,
    component: zx.Component,

    pub fn renderScript(self: AsyncComponent, io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
        return script(io, allocator, self.id, self.component, null, false);
    }
};

// `<template for="s-N">`; a partial one re-opens the range for the next update.
// The trailing comment tells a streaming reader the template is complete.
fn script(io: std.Io, allocator: std.mem.Allocator, id: u32, component: zx.Component, section: ?*Section, partial: bool) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try out.writer.print("<template for=\"s-{d}\">", .{id});
    if (partial) try out.writer.print("<?start name=\"s-{d}\">", .{id});
    try render(component, &out.writer, .{ .section = section, .io = io });
    if (partial) try out.writer.writeAll("<?end>");
    try out.writer.writeAll("</template><!---->");
    return out.toOwnedSlice();
}

// Renders `components` and passes each script to `write`, partial ones from
// `ctx.flush` included. Sections run concurrently when `io` allows it, so
// `allocator` (the app's, backing each section arena) must be thread-safe.
pub fn streamAsync(
    io: std.Io,
    allocator: std.mem.Allocator,
    components: []const AsyncComponent,
    context: anytype,
    comptime write: fn (@TypeOf(context), []const u8) anyerror!void,
) void {
    const Context = @TypeOf(context);
    var out: Out = .{
        .io = io,
        .allocator = allocator,
        .context = @ptrCast(@constCast(context)),
        .write = struct {
            fn call(ptr: *anyopaque, bytes: []const u8) anyerror!void {
                return write(@as(Context, @ptrCast(@alignCast(ptr))), bytes);
            }
        }.call,
    };

    var group: std.Io.Group = .init;
    for (components) |c| {
        group.concurrent(io, renderSection, .{ &out, c }) catch renderSection(&out, c);
    }
    group.await(io) catch {};
}

const Out = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    closed: bool = false,
    context: *anyopaque,
    write: *const fn (context: *anyopaque, bytes: []const u8) anyerror!void,

    fn send(out: *Out, bytes: []const u8) void {
        out.mutex.lockUncancelable(out.io);
        defer out.mutex.unlock(out.io);
        if (out.closed) return;
        out.write(out.context, bytes) catch {
            out.closed = true;
        };
    }
};

pub const Section = struct {
    out: *Out,
    id: u32,
    last: ?std.Io.Timestamp = null,

    const flush_interval_ms = 50;

    // Throttled; the final render always follows.
    pub fn flush(s: *Section, component: zx.Component) void {
        const now = std.Io.Timestamp.now(s.out.io, .awake);
        if (s.last) |last| if (last.durationTo(now).toMilliseconds() < flush_interval_ms) return;
        s.last = now;

        var arena: std.heap.ArenaAllocator = .init(s.out.allocator);
        defer arena.deinit();
        s.out.send(script(s.out.io, arena.allocator(), s.id, component, null, true) catch return);
    }
};

fn renderSection(out: *Out, component: AsyncComponent) void {
    var section: Section = .{ .out = out, .id = component.id };
    // The app allocator, unlike page_allocator, doesn't mmap per arena chunk.
    var arena: std.heap.ArenaAllocator = .init(out.allocator);
    defer arena.deinit();
    const bytes = script(out.io, arena.allocator(), component.id, component.component, &section, false) catch |err| {
        std.log.err("rendering async component {d}: {}", .{ component.id, err });
        return;
    };
    out.send(bytes);
}

/// Stream method that renders HTML while collecting async components
/// Writes placeholders for @async={.stream} components and returns them for parallel rendering
pub fn stream(self: zx.Component, allocator: std.mem.Allocator, writer: *std.Io.Writer, options: RenderOptions) ![]AsyncComponent {
    var async_components: AsyncCollector = .{ .allocator = allocator };
    errdefer async_components.list.deinit(allocator);

    var counter: u32 = 0;
    try render(self, writer, .{
        .escaping = .html,
        .async_components = &async_components,
        .async_counter = &counter,
        .base_path = options.base_path,
        .io = options.io,
    });
    return async_components.list.toOwnedSlice(allocator);
}

const AsyncCollector = struct {
    list: std.ArrayList(AsyncComponent) = .empty,
    allocator: std.mem.Allocator,
};

pub const RenderOptions = struct {
    escaping: ?zx.BuiltinAttribute.Escaping = .html,
    async_components: ?*AsyncCollector = null,
    async_counter: ?*u32 = null,
    base_path: ?[]const u8 = null,
    section: ?*Section = null,
    // Request `Io`, handed to `*ComponentContext(T)` and the action registry.
    io: ?std.Io = null,
};

pub fn render(self: zx.Component, writer: *std.Io.Writer, options: RenderOptions) !void {
    switch (self) {
        .none => {
            // Render nothing
        },
        .text => |text| {
            if (options.escaping == .none) {
                try writer.writeAll(text);
            } else {
                try html_util.escapeText(writer, text);
            }
        },
        .component_fn => |func| {
            // Client island: emit hydration markers + SSR children
            if (func.island) |island| {
                try writer.writeAll("<!--$");
                try writer.writeAll(island.id);
                if (island.props) |hp| {
                    try writer.writeAll(" ");
                    try writer.writeAll(hp);
                }
                try writer.writeAll("-->");

                // SSR runs here, not at construction, so the component gets the render's `io`.
                try render(try func.callIn(options.section, options.io), writer, options);

                try writer.writeAll("<!--/$");
                try writer.writeAll(island.id);
                try writer.writeAll("-->");
                return;
            }

            // Check for component-level caching
            if (func.caching) |caching| {
                const cmp_cache = zx.cache.scoped(.cmp);

                if (caching.ttl.nanoseconds > 0) {
                    // A custom key is used as-is (documented as `cmp:<key>`, for invalidation);
                    // otherwise the call site's id (stable across builds) and props.
                    var key_buf: [128]u8 = undefined;
                    const generated_key = if (caching.key) |custom_key|
                        try std.mem.print(&key_buf, "cmp:{s}", .{custom_key})
                    else
                        try std.mem.print(&key_buf, "cmp:{x}:{x}", .{
                            if (func.id != .undef) func.id.asU64() else @intFromPtr(func.vtable.call),
                            @intFromPtr(func.data),
                        });

                    // Try to get from cache
                    const cached = cmp_cache.get(func.allocator, generated_key) catch |err| switch (err) {
                        error.Unavailable => null,
                        else => return err,
                    };
                    if (cached) |cached_html| {
                        defer func.allocator.free(cached_html);
                        try writer.writeAll(cached_html);
                        return;
                    }

                    // Render to buffer for caching
                    var buf_writer = std.Io.Writer.Allocating.init(func.allocator);
                    const component = try func.callIn(options.section, options.io);
                    try render(component, &buf_writer.writer, options);

                    const rendered = buf_writer.written();
                    cmp_cache.put(generated_key, rendered, .{ .ttl = caching.ttl }) catch |err| switch (err) {
                        error.Unavailable => {},
                        else => return err,
                    };

                    try writer.writeAll(rendered);
                    return;
                }
            }

            // No caching or cache miss - render directly
            const component = try func.callIn(options.section, options.io);
            try render(component, writer, options);
        },
        .element => |elem| {
            // Check if this element is async and we're collecting async components
            if (options.async_components != null and elem.async == .stream) {
                const async_id = options.async_counter.?.*;
                options.async_counter.?.* += 1;

                // Range the section's `<template for="s-N">` replaces, holding the fallback.
                try writer.print("<?start name=\"s-{d}\">", .{async_id});
                if (elem.fallback) |fallback| {
                    try render(fallback.*, writer, .{
                        .escaping = options.escaping,
                    });
                }
                try writer.writeAll("<?end>");

                // Collect for async rendering
                const collector = options.async_components.?;
                try collector.list.append(collector.allocator, .{
                    .id = async_id,
                    .component = self,
                });
                return;
            }

            if (elem.baked) |baked| if (baked.fits(options.base_path)) return writer.writeAll(baked.markup);

            // <><div>...</div></> => <div>...</div>
            if (elem.tag == .fragment) {
                if (elem.children) |children| {
                    const child_options = RenderOptions{
                        .escaping = elem.escaping orelse options.escaping,
                        .async_components = options.async_components,
                        .async_counter = options.async_counter,
                        .base_path = options.base_path,
                        .section = options.section,
                        .io = options.io,
                    };
                    for (children) |child| {
                        try render(child, writer, child_options);
                    }
                }
                return;
            }

            // Otherwise, render normally
            // Opening tag
            if (elem.tag == .custom) {
                try writer.writeAll("<");
                try writer.writeAll(elem.tagName());
            } else try writer.writeAll(elem.tag.open());

            const is_self_closing = elem.tag.isSelf();
            const is_no_closing = elem.tag.isVoid();

            // Handle attributes
            var has_action_handler = false;
            var action_id: u64 = 0;
            const base_path_normalized = if (options.base_path) |bp|
                html_util.normalizeBasePathForPrefixing(bp)
            else
                null;
            if (elem.attributes) |attributes| {
                var has_method = false;

                for (attributes) |attribute| {
                    if (attribute.handler) |handler| {
                        // Server actions are dispatched by their static registry id.
                        if (handler.action_fn != null) {
                            action_id = handler.handler_id;
                            has_action_handler = true;
                        }
                    } else {
                        if (std.mem.eql(u8, attribute.name, "method")) {
                            has_method = true;
                        }
                        // defaultValue is a DOM property; the HTML attribute equivalent is "value"
                        const attr_name = if (std.mem.eql(u8, attribute.name, "defaultValue")) "value" else attribute.name;
                        try writer.writeAll(" ");
                        try writer.writeAll(attr_name);
                    }
                    if (attribute.value) |value| {
                        try writer.writeAll("=\"");
                        // Prefix href/src/action attributes with base_path when applicable
                        if (base_path_normalized) |nb| {
                            const name = attribute.name;
                            const is_prefixable = std.mem.eql(u8, name, "href") or
                                std.mem.eql(u8, name, "src") or
                                std.mem.eql(u8, name, "action");
                            if (is_prefixable and html_util.shouldPrefixPathWithBasePath(nb, value)) {
                                try writer.writeAll(nb);
                            }
                        }
                        try html_util.escapeAttr(writer, value);
                        try writer.writeAll("\"");
                    }
                }

                // Auto-inject method="post" enctype="multipart/form-data"
                // on form elements with an action handler
                if (elem.tag == .form and has_action_handler and !has_method) {
                    try writer.writeAll(" method=\"post\" enctype=\"multipart/form-data\"");
                }
            }

            // Closing bracket
            if (!is_self_closing or is_no_closing) {
                try writer.writeAll(">");
            } else {
                try writer.writeAll(" />");
            }

            // Inject hidden field so no-JS form submissions can be identified as action requests
            if (elem.tag == .form and has_action_handler) {
                try writer.writeAll("<input type=\"hidden\" name=\"" ++ zx.EventHandler.Constants.handler_id_field ++ "\" value=\"");
                try writer.writeAll(&zx.server.handlers.idString(action_id));
                try writer.writeAll("\">");
            }

            // Render children
            if (elem.children) |children| {
                const child_options = RenderOptions{
                    .escaping = elem.escaping orelse options.escaping,
                    .async_components = options.async_components,
                    .async_counter = options.async_counter,
                    .base_path = options.base_path,
                    .section = options.section,
                    .io = options.io,
                };
                for (children) |child| {
                    try render(child, writer, child_options);
                }
            }

            // Closing tag
            if (!is_self_closing and !is_no_closing) {
                if (elem.tag == .custom) {
                    try writer.writeAll("</");
                    try writer.writeAll(elem.tagName());
                    try writer.writeAll(">");
                } else try writer.writeAll(elem.tag.close());
            }
        },
    }
}
