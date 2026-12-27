// Sends `zx.util.devtool.storage` requests over any transport and hands each reply to its callback.
const std = @import("std");
const zx = @import("zx");

const storage = zx.util.devtool.storage;
const gpa = zx.allocator;

pub const Request = storage.Request;
pub const Response = storage.Response;
pub const Side = storage.Side;

// The last render's tree points at the text it showed until the next one replaces it, so what the
// UI shows is freed a task later, after the render that follows every change.
const retired = struct {
    var replies: std.ArrayList(*Reply) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    var arenas: std.ArrayList(std.heap.ArenaAllocator) = .empty;
    var scheduled = false;

    fn schedule() void {
        if (comptime !zx.platform.isClient()) return;
        if (scheduled) return;
        scheduled = true;
        _ = zx.client.web.window().setTimeout(zx.client.js.Callback.fromFn(sweep, .{ .once = true }), 0, .{});
    }

    fn sweep(_: []const zx.client.js.Value) void {
        scheduled = false;
        for (replies.items) |r| r.deinit();
        replies.clearRetainingCapacity();
        for (texts.items) |t| gpa.free(t);
        texts.clearRetainingCapacity();
        for (arenas.items) |a| a.deinit();
        arenas.clearRetainingCapacity();
    }
};

pub fn retireText(text: []const u8) void {
    if (text.len == 0) return;
    // Out of memory: leaking beats freeing too early.
    retired.texts.append(gpa, text) catch return;
    retired.schedule();
}

// `arena` may live inside itself.
pub fn retireArena(arena: std.heap.ArenaAllocator) void {
    retired.arenas.append(gpa, arena) catch return;
    retired.schedule();
}

// Owned by the callback that receives it, until `deinit`, or `retire` once it has been shown.
pub const Reply = struct {
    id: u32,
    arena: std.heap.ArenaAllocator,
    response: Response,

    pub fn retire(reply: *Reply) void {
        retired.replies.append(gpa, reply) catch return;
        retired.schedule();
    }

    pub fn deinit(reply: *Reply) void {
        reply.arena.deinit();
        gpa.destroy(reply);
    }
};

pub const Callback = *const fn (reply: *Reply) void;

// `send(side, id, json)` delivers a request; its transport answers with `receive(id, body)`,
// where a null body means it never got through. `json` is only valid during the call.
pub fn Client(comptime send: fn (Side, u32, []const u8) void) type {
    return struct {
        const Pending = struct { id: u32, callback: Callback };

        var pending: std.ArrayList(Pending) = .empty;
        var next_id: u32 = 1;

        // `latest` gets the request's id, to tell a reply to an older one by its `id`.
        pub fn request(side: Side, req: Request, callback: Callback, latest: ?*u32) void {
            if (!zx.platform.isClient()) return;
            const id = next_id;
            next_id +%= 1;
            if (latest) |slot| slot.* = id;
            pending.append(gpa, .{ .id = id, .callback = callback }) catch return;
            const json = std.json.Stringify.valueAlloc(gpa, req, .{}) catch return receive(id, null);
            defer gpa.free(json);
            send(side, id, json);
        }

        // Forgets every request, so late replies are dropped.
        pub fn reset() void {
            pending.clearRetainingCapacity();
        }

        pub fn receive(id: u32, body: ?[]const u8) void {
            const callback = for (pending.items, 0..) |p, i| {
                if (p.id == id) break pending.swapRemove(i).callback;
            } else return;
            const reply = gpa.create(Reply) catch return;
            reply.* = .{ .id = id, .arena = .init(gpa), .response = .{ .err = "No response. Is the app still running?" } };
            if (body) |text| {
                reply.response = std.json.parseFromSliceLeaky(Response, reply.arena.allocator(), text, .{
                    .ignore_unknown_fields = true,
                    .allocate = .alloc_always,
                }) catch .{ .err = "Unexpected response. The app may use an older Ziex without the Storage panel." };
            }
            callback(reply);
        }
    };
}

// Requests for a transport that takes one at a time.
pub const Calls = struct {
    pub const Call = struct { id: u32, json: []const u8 };

    items: std.ArrayList(Call) = .empty,

    pub fn push(calls: *Calls, id: u32, json: []const u8) !void {
        const owned = try gpa.dupe(u8, json);
        errdefer gpa.free(owned);
        try calls.items.append(gpa, .{ .id = id, .json = owned });
    }

    pub fn clear(calls: *Calls) void {
        for (calls.items.items) |c| gpa.free(c.json);
        calls.items.clearRetainingCapacity();
    }

    // Free `json` after use.
    pub fn next(calls: *Calls) ?Call {
        return if (calls.items.items.len > 0) calls.items.orderedRemove(0) else null;
    }
};
