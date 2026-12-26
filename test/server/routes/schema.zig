const std = @import("std");
const zx = @import("zx");

const NewUser = struct { name: []const u8, age: u8 = 18 };
const UserQuery = struct { upsert: bool, page: u32 = 1, tag: ?[]const u8, sort: ?[]const u8 = "name" };
const User = struct { id: u32, name: []const u8 };
const Error = struct { message: []const u8 };
const Responses = union(enum) {
    created: User,
    no_content: void,
    not_found: Error,
    conflict: Error,
};

pub fn GET(route: zx.Route, schema: zx.Route.Schema(.{ .request = .{ .query = UserQuery }, .response = UserQuery })) !void {
    const query = schema.request.query() catch |err| {
        route.response.setStatus(.bad_request);
        return route.response.text(@errorName(err));
    };
    try schema.response.json(query, .{ .emit_null_optional_fields = false });
}

pub fn POST(route: zx.Route, schema: zx.Route.Schema(.{ .request = .{ .body = NewUser }, .response = Responses })) !void {
    const new_user = schema.request.body(.{ .json = .{} }) catch |err| {
        route.response.setStatus(zx.http.errorStatus(err));
        return route.response.text(@errorName(err));
    };
    if (std.mem.eql(u8, new_user.name, "taken")) {
        return schema.response.json(Responses{ .conflict = .{ .message = "name taken" } }, .{});
    }
    route.response.headers.set("x-route", "plain");
    try schema.response.json(User{ .id = new_user.age, .name = new_user.name }, .{});
}

pub fn PUT(_: zx.Route, schema: zx.Route.Schema(.{ .request = .{ .body = NewUser }, .response = NewUser })) !void {
    try schema.response.json(try schema.request.body(.{ .json = .{ .ignore_unknown_fields = true } }), .{});
}

pub fn PATCH(_: zx.Route, schema: zx.Route.Schema(.{ .response = []const User })) !void {
    var users = [_]User{.{ .id = 1, .name = "ada" }};
    const list: []User = &users;
    try schema.response.json(list, .{});
}

// Only the schema: the plain route is `schema.route`.
pub fn DELETE(schema: zx.Route.Schema(.{ .response = Responses })) !void {
    if (schema.route.request.query.get("missing") != null) {
        return schema.response.json(Responses{ .not_found = .{ .message = "no such user" } }, .{});
    }
    try schema.response.json(Responses{ .no_content = {} }, .{});
}
