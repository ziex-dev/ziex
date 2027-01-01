const std = @import("std");
const zx = @import("../../root.zig");
const html_util = zx.util.html;
const handlers = @import("handlers.zig");
const app_opts = @import("app_opts");
const feat_cache = app_opts.feat_cache_server;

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

    pub fn script(self: AsyncComponent, io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
        return templateScript(io, allocator, self.id, self.component, null, false);
    }
};

// `<template for="sN">`; a partial one re-opens the range for the next update.
// The trailing comment tells a streaming reader the template is complete.
fn templateScript(io: std.Io, allocator: std.mem.Allocator, id: u32, component: zx.Component, section: ?*Section, partial: bool) ![]const u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try out.writer.print("<template for=\"s{d}\">", .{id});
    if (partial) try out.writer.print("<?start name=\"s{d}\">", .{id});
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
        s.out.send(templateScript(s.out.io, arena.allocator(), s.id, component, null, true) catch return);
    }
};

fn renderSection(out: *Out, component: AsyncComponent) void {
    var section: Section = .{ .out = out, .id = component.id };
    // The app allocator, unlike page_allocator, doesn't mmap per arena chunk.
    var arena: std.heap.ArenaAllocator = .init(out.allocator);
    defer arena.deinit();
    const bytes = templateScript(out.io, arena.allocator(), component.id, component.component, &section, false) catch |err| {
        std.log.err("rendering async component {d}: {}", .{ component.id, err });
        return;
    };
    out.send(bytes);
}

/// Stream method that renders HTML while collecting async components
/// Writes placeholders for @async={.stream} components and returns them for parallel rendering
pub fn stream(self: zx.Component, allocator: std.mem.Allocator, writer: *std.Io.Writer, options: Options) ![]AsyncComponent {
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

pub const Options = struct {
    escaping: ?zx.attr.Escaping = .html,
    async_components: ?*AsyncCollector = null,
    async_counter: ?*u32 = null,
    base_path: ?[]const u8 = null,
    section: ?*Section = null,
    // Request `Io`, handed to components taking `io` and to the action registry.
    io: ?std.Io = null,
};

// `render` recurses once per level of the tree, so its own frame holds no more than
// walking needs: whatever takes stack (formatting, cache keys, attributes) is in
// `noinline` helpers that return before it recurses. On an 8 KiB task stack, as on
// an ESP32, a frame of over 1 KiB per level overflowed into the heap.
pub fn render(self: zx.Component, writer: *std.Io.Writer, options: Options) anyerror!void {
    switch (self) {
        .none => {},
        .text => |text| try renderText(text, writer, options),
        .@"fn" => |func| {
            if (options.async_components != null and func.async == .stream) return renderStreamed(self, func.fallback, writer, options);
            if (func.island != null) return renderIsland(func, writer, options);
            if (comptime feat_cache) if (func.caching) |caching| if (caching.ttl.nanoseconds > 0) return renderCached(func, writer, options);
            try render(try call(func, options), writer, options);
        },
        .element => |elem| {
            if (options.async_components != null and elem.async == .stream) return renderStreamed(self, elem.fallback, writer, options);
            if (elem.baked) |baked| if (baked.fits(options.base_path)) return writer.writeAll(baked.markup);

            // <><div>...</div></> => <div>...</div>
            const fragment = elem.tag == .fragment;
            if (!fragment) try openTag(&elem, writer, options);
            if (elem.children) |children| {
                var child_options = options;
                child_options.escaping = elem.escaping orelse options.escaping;
                for (children) |child| try render(child, writer, child_options);
            }
            if (!fragment) try closeTag(&elem, writer);
        },
    }
}

noinline fn renderText(text: []const u8, writer: *std.Io.Writer, options: Options) anyerror!void {
    if (options.escaping == .none) {
        try writer.writeAll(text);
    } else {
        try html_util.escapeText(writer, text);
    }
}

// SSR runs here, not at construction, so the component gets the render's `io`.
noinline fn call(func: *const zx.Component.Fn, options: Options) anyerror!zx.Component {
    return func.callIn(options.section, options.io);
}

// Client island: hydration markers around the SSR children.
noinline fn renderIsland(func: *const zx.Component.Fn, writer: *std.Io.Writer, options: Options) anyerror!void {
    const island = func.island.?;
    try writer.writeAll("<!--$");
    try writer.writeAll(island.id);
    if (island.props) |hp| {
        try writer.writeAll(" ");
        try writer.writeAll(hp);
    }
    try writer.writeAll("-->");

    try render(try call(func, options), writer, options);

    try writer.writeAll("<!--/$");
    try writer.writeAll(island.id);
    try writer.writeAll("-->");
}

// On edge, one entry per set of props would be a paid KV write each, and nothing can delete
// them by name: they stay in memory. A one-shot process has only the files.
const unkeyed_in_memory = zx.platform.isWasmServer() and !app_opts.server_wasi_stdio;

// Component-level caching, by the key given or else by call site and props.
noinline fn renderCached(func: *const zx.Component.Fn, writer: *std.Io.Writer, options: Options) anyerror!void {
    const caching = func.caching.?;
    var cache = zx.cache.components();
    if (unkeyed_in_memory and caching.key == null) cache.backend = null;
    // `:` first, to stay apart from the keys given.
    var buf: [64]u8 = undefined;
    const key = caching.key orelse (std.mem.print(&buf, ":{x}:{x}", .{ func.id.asU64(), func.props_hash.? }) catch unreachable);
    // Another build's HTML, or other props' under a shared key, is a miss.
    const props = func.props_hash orelse @as([16]u8, @splat(0));
    const stamp = std.mem.readInt(u64, props[0..8], .little) ^ handlers.build_id;

    // The cache failing never fails the page.
    if (cache.getRendered(func.allocator, key, stamp) catch null) |cached| {
        defer func.allocator.free(cached.bytes);
        return writer.writeAll(cached.bytes);
    }

    const sections = if (options.async_counter) |counter| counter.* else 0;
    var html: std.Io.Writer.Allocating = .init(func.allocator);
    defer html.deinit();
    try render(try call(func, options), &html.writer, options);

    // With a streamed section inside, this holds its fallback, which nothing would replace on a hit.
    const streamed = if (options.async_counter) |counter| counter.* != sections else false;
    if (!streamed) cache.putRendered(key, html.written(), stamp, .{ .ttl = caching.ttl }) catch |err| {
        if (err != error.Unavailable) std.log.warn("caching component {s}: {t}", .{ func.name, err });
    };
    try writer.writeAll(html.written());
}

// With `@async={.stream}`: the fallback now, and `self` collected to render in a
// section of its own.
noinline fn renderStreamed(self: zx.Component, fallback: ?*const zx.Component, writer: *std.Io.Writer, options: Options) anyerror!void {
    const async_id = options.async_counter.?.*;
    options.async_counter.?.* += 1;

    // Range the section's `<template for="sN">` replaces, holding the fallback.
    try writer.print("<?start name=\"s{d}\">", .{async_id});
    if (fallback) |shown| {
        try render(shown.*, writer, .{
            .escaping = options.escaping,
        });
    }
    try writer.writeAll("<?end>");

    const collector = options.async_components.?;
    try collector.list.append(collector.allocator, .{
        .id = async_id,
        .component = self,
    });
}

// The opening tag and its attributes.
noinline fn openTag(elem: *const zx.Element, writer: *std.Io.Writer, options: Options) anyerror!void {
    if (elem.tag == .custom) {
        try writer.writeAll("<");
        try writer.writeAll(elem.tagName());
    } else try writer.writeAll(elem.tag.open());

    const is_self_closing = elem.tag.isSelf();
    const is_no_closing = elem.tag.isVoid();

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
}

noinline fn closeTag(elem: *const zx.Element, writer: *std.Io.Writer) anyerror!void {
    if (elem.tag.isSelf() or elem.tag.isVoid()) return;
    if (elem.tag == .custom) {
        try writer.writeAll("</");
        try writer.writeAll(elem.tagName());
        try writer.writeAll(">");
    } else try writer.writeAll(elem.tag.close());
}
