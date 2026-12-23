const Build = @This();

const std = @import("std");

const element = @import("element.zig");

pub const Manifest = @import("build/Manifest.zig");
pub const Config = @import("build/init/Config.zig");
pub const Testing = @import("build/testing.zig");
pub const webglue = @import("build/webglue.zig");

pub const AddElementOptions = struct {
    id: ?[]const u8 = null,
    parent: Parent,
    position: Position,
    element: ElementDef,
    priority: u8 = 128,
    pathname: Pathname = .{},

    /// Injections the build manages; `id` holds the tag name.
    pub const Id = enum {
        app_js,
        app_wasm,
        /// The `.segment` client router script.
        router,
        /// The stylesheet of the app's `style.zig` files.
        styles,

        pub fn of(injection: AddElementOptions) ?Id {
            return std.meta.stringToEnum(Id, injection.id orelse return null);
        }

        /// The element's DOM id, e.g. `__$app-wasm`.
        pub fn domId(comptime self: Id) []const u8 {
            comptime {
                var name = @tagName(self)[0..].*;
                std.mem.replaceScalar(u8, &name, '_', '-');
                const final = name;
                return "__$" ++ &final;
            }
        }
    };

    /// The element for a managed asset at `href`.
    pub fn managed(allocator: std.mem.Allocator, id: Id, href: []const u8) std.mem.Allocator.Error!AddElementOptions {
        const attributes: []const ElementDef.Attribute = switch (id) {
            .app_js => &.{
                .{ .name = "defer" },
                .{ .name = "src", .value = href },
            },
            .app_wasm => &.{
                .{ .name = "id", .value = comptime Id.app_wasm.domId() },
                .{ .name = "rel", .value = "preload" },
                .{ .name = "as", .value = "fetch" },
                .{ .name = "href", .value = href },
                .{ .name = "crossorigin" },
            },
            .router => &.{
                .{ .name = "type", .value = "module" },
                .{ .name = "src", .value = href },
            },
            .styles => &.{
                .{ .name = "rel", .value = "stylesheet" },
                .{ .name = "href", .value = href },
            },
        };
        return .{
            .parent = .head,
            .position = .ending,
            .id = @tagName(id),
            .element = .{
                .tag = switch (id) {
                    .app_js, .router => .script,
                    .app_wasm, .styles => .link,
                },
                .attributes = try allocator.dupe(ElementDef.Attribute, attributes),
            },
        };
    }

    pub const ElementDef = struct {
        tag: element.Tag,
        children: ?[]const Child = null,
        attributes: []const Attribute = &.{},

        pub const Attribute = struct {
            name: []const u8,
            value: ?[]const u8 = null,
        };
        pub const Child = union(enum) {
            text: []const u8,
            element: ElementDef,
        };
    };

    pub const Parent = enum { body, head };
    pub const Position = enum { starting, ending };

    /// Pathname filter for when this injection should apply.
    /// - `excludes` win: any match skips the injection
    /// - empty `includes` means all pathnames
    /// - non-empty `includes` requires at least one match
    /// Patterns ending in `*` are prefix matches; otherwise exact.
    pub const Pathname = struct {
        includes: []const []const u8 = &.{},
        excludes: []const []const u8 = &.{},

        pub fn matches(self: Pathname, pathname: []const u8) bool {
            for (self.excludes) |pattern| {
                if (matchPattern(pattern, pathname)) return false;
            }
            if (self.includes.len == 0) return true;
            for (self.includes) |pattern| {
                if (matchPattern(pattern, pathname)) return true;
            }
            return false;
        }

        fn matchPattern(pattern: []const u8, pathname: []const u8) bool {
            if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
                return std.mem.startsWith(u8, pathname, pattern[0 .. pattern.len - 1]);
            }
            return std.mem.eql(u8, pattern, pathname);
        }
    };
};
