const PubSub = @This();

const std = @import("std");
const zx = @import("../../../../root.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_topic_len: usize = 256;
pub const max_topics_per_subscriber: usize = 128;
const stack_targets_max: usize = 32;

pub const WriteFn = *const fn (ctx: *anyopaque, message: []const u8) anyerror!void;

pub const Subscriber = struct {
    topics: std.StringHashMapUnmanaged(void) = .empty,
    publish_to_self: bool = false,
    alive: bool = true,
    allocator: Allocator,
    io: Io,
    hub: *Hub,
    ctx: *anyopaque,
    writeFn: WriteFn,
    // Publishers writing to it, and `closing` once it waits for them to finish.
    refs: std.atomic.Value(u32) = .init(0),

    const closing: u32 = 1 << 31;

    pub fn init(
        allocator: Allocator,
        io: Io,
        ctx: *anyopaque,
        writeFn: WriteFn,
    ) Allocator.Error!Subscriber {
        return initWithHub(allocator, io, ctx, writeFn, try Hub.getInstance(allocator));
    }

    pub fn initWithHub(
        allocator: Allocator,
        io: Io,
        ctx: *anyopaque,
        writeFn: WriteFn,
        topic_hub: *Hub,
    ) Subscriber {
        return .{
            .allocator = allocator,
            .io = io,
            .hub = topic_hub,
            .ctx = ctx,
            .writeFn = writeFn,
        };
    }

    pub fn deinit(self: *Subscriber) void {
        var iter = self.topics.keyIterator();
        while (iter.next()) |key| self.allocator.free(key.*);
        self.topics.deinit(self.allocator);
        self.topics = .empty;
    }

    pub fn deliver(self: *Subscriber, message: []const u8) anyerror!void {
        if (!self.alive) return error.Closed;
        try self.writeFn(self.ctx, message);
    }

    // Keeps it alive until `release`; it must still be attached.
    pub fn hold(self: *Subscriber) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Subscriber, io: Io) void {
        if (self.refs.fetchSub(1, .release) == closing | 1) io.futexWake(u32, &self.refs.raw, 1);
    }

    // Waits out publishers still writing to it; it must be detached from the hub.
    fn awaitPublishers(self: *Subscriber) void {
        var refs = self.refs.fetchOr(closing, .acquire) | closing;
        while (refs != closing) {
            self.io.futexWaitUncancelable(u32, &self.refs.raw, refs);
            refs = self.refs.load(.acquire);
        }
    }

    pub fn subscribe(self: *Subscriber, topic: []const u8) void {
        if (!validTopic(topic)) return;
        if (!self.alive) return;
        if (self.topics.contains(topic)) return;
        if (self.topics.count() >= max_topics_per_subscriber) return;

        const owned = self.allocator.dupe(u8, topic) catch return;
        self.topics.put(self.allocator, owned, {}) catch {
            self.allocator.free(owned);
            return;
        };
        if (!self.hub.addSubscriber(owned, self)) {
            if (self.topics.fetchRemove(owned)) |entry| {
                self.allocator.free(entry.key);
            }
        }
    }

    pub fn unsubscribe(self: *Subscriber, topic: []const u8) void {
        self.hub.removeSubscriber(topic, self);
        if (self.topics.fetchRemove(topic)) |entry| {
            self.allocator.free(entry.key);
        }
    }

    pub fn unsubscribeAll(self: *Subscriber) void {
        self.hub.detachSubscriber(self);
        self.awaitPublishers();
        self.deinit();
    }

    pub fn isSubscribed(self: *const Subscriber, topic: []const u8) bool {
        return self.topics.contains(topic);
    }
};

const SubscriberSet = std.AutoHashMapUnmanaged(*Subscriber, void);

pub const Hub = struct {
    topics: std.StringHashMapUnmanaged(SubscriberSet) = .empty,
    lock: Io.Mutex = .init,
    allocator: Allocator,

    var instance: ?*Hub = null;

    pub fn init(allocator: Allocator) Hub {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Hub) void {
        var it = self.topics.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.topics.deinit(self.allocator);
        self.topics = .empty;
    }

    pub fn getInstance(fallback: Allocator) Allocator.Error!*Hub {
        if (@atomicLoad(?*Hub, &instance, .acquire)) |existing| return existing;

        const allocator = processAllocator(fallback);
        const created = try allocator.create(Hub);
        created.* = .init(allocator);

        if (@cmpxchgStrong(?*Hub, &instance, null, created, .acq_rel, .acquire)) |existing| {
            allocator.destroy(created);
            return existing.?;
        }
        return created;
    }

    pub fn addSubscriber(self: *Hub, topic: []const u8, subscriber: *Subscriber) bool {
        self.lock.lockUncancelable(subscriber.io);
        defer self.lock.unlock(subscriber.io);

        if (!subscriber.alive) return false;

        const gop = self.topics.getOrPut(self.allocator, topic) catch return false;
        if (!gop.found_existing) {
            const owned = self.allocator.dupe(u8, topic) catch {
                _ = self.topics.remove(topic);
                return false;
            };
            gop.key_ptr.* = owned;
            gop.value_ptr.* = .empty;
        }
        gop.value_ptr.put(self.allocator, subscriber, {}) catch return false;
        return true;
    }

    pub fn removeSubscriber(self: *Hub, topic: []const u8, subscriber: *Subscriber) void {
        self.lock.lockUncancelable(subscriber.io);
        defer self.lock.unlock(subscriber.io);
        self.removeSubscriberLocked(topic, subscriber);
    }

    pub fn detachSubscriber(self: *Hub, subscriber: *Subscriber) void {
        self.lock.lockUncancelable(subscriber.io);
        defer self.lock.unlock(subscriber.io);

        subscriber.alive = false;

        var stack_keys: [max_topics_per_subscriber][]const u8 = undefined;
        var n: usize = 0;
        var iter = subscriber.topics.keyIterator();
        while (iter.next()) |key| {
            if (n == stack_keys.len) break;
            stack_keys[n] = key.*;
            n += 1;
        }
        for (stack_keys[0..n]) |topic| {
            self.removeSubscriberLocked(topic, subscriber);
        }
    }

    fn removeSubscriberLocked(self: *Hub, topic: []const u8, subscriber: *Subscriber) void {
        const set = self.topics.getPtr(topic) orelse return;
        _ = set.remove(subscriber);
        if (set.count() == 0) {
            set.deinit(self.allocator);
            if (self.topics.fetchRemove(topic)) |entry| {
                self.allocator.free(entry.key);
            }
        }
    }

    // Writes outside the lock, so a slow subscriber holds up only the publishers
    // writing to it.
    pub fn publish(self: *Hub, io: Io, sender: ?*Subscriber, topic: []const u8, message: []const u8) usize {
        if (!validTopic(topic)) return 0;

        var stack: [stack_targets_max]*Subscriber = undefined;
        const targets = self.acquire(io, topic, &stack) catch return 0;
        defer if (targets.len > stack.len) self.allocator.free(targets);

        var sent: usize = 0;
        for (targets) |subscriber| {
            defer subscriber.release(io);
            if (subscriber == sender and !subscriber.publish_to_self) continue;
            subscriber.deliver(message) catch continue;
            sent += 1;
        }
        return sent;
    }

    // Holds each subscriber of `topic`, in `stack` when it has room.
    fn acquire(self: *Hub, io: Io, topic: []const u8, stack: []*Subscriber) Allocator.Error![]*Subscriber {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const set = self.topics.getPtr(topic) orelse return stack[0..0];
        const count = set.count();
        const targets = if (count <= stack.len) stack[0..count] else try self.allocator.alloc(*Subscriber, count);
        var iter = set.keyIterator();
        for (targets) |*target| {
            target.* = iter.next().?.*;
            target.*.hold();
        }
        return targets;
    }

    pub fn subscriberCount(self: *Hub, topic: []const u8, io: Io) usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        if (self.topics.get(topic)) |set| return set.count();
        return 0;
    }
};

/// The hub, once a subscriber has created it.
pub fn hub() ?*Hub {
    return @atomicLoad(?*Hub, &Hub.instance, .acquire);
}

// The hub outlives every server (and test) that uses it, so it allocates from the
// process heap; `fallback` only where there is none, as on freestanding targets.
fn processAllocator(fallback: Allocator) Allocator {
    if (zx.platform.isWasm()) return zx.allocator;
    if (zx.platform.isBareMetal() or builtin.single_threaded) return fallback;
    return std.heap.smp_allocator;
}

pub fn publish(sender: *Subscriber, topic: []const u8, message: []const u8) usize {
    return sender.hub.publish(sender.io, sender, topic, message);
}

pub fn publishAll(io: Io, topic: []const u8, message: []const u8) usize {
    // No hub yet: nobody has subscribed.
    const h = hub() orelse return 0;
    return h.publish(io, null, topic, message);
}

fn validTopic(topic: []const u8) bool {
    return topic.len > 0 and topic.len <= max_topic_len;
}
