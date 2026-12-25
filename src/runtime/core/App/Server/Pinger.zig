/// Pings a server's WebSockets, so proxies keep quiet ones open, and drops those that
/// stopped answering. One task does it all, started with the first socket.
const Pinger = @This();

const std = @import("std");
const Io = std.Io;

pub const default_interval: Io.Duration = .fromSeconds(45);

interval: Io.Duration = default_interval,
mutex: Io.Mutex = .init,
// Signaled when the task is done with `current`.
idle: Io.Condition = .init,
// Soonest due first: each goes to the end once pinged.
queue: std.DoublyLinkedList = .{},
current: ?*Peer = null,
task: ?Io.Future(void) = null,

pub const Peer = struct {
    ctx: *anyopaque,
    /// False when it sent nothing, as a write is already under way.
    ping: *const fn (ctx: *anyopaque) bool,
    /// Ends the connection's reads, so whoever reads it closes it.
    drop: *const fn (ctx: *anyopaque) void,
    heard: std.atomic.Value(bool) = .init(true),
    due: Io.Timestamp = .zero,
    node: std.DoublyLinkedList.Node = .{},
    added: bool = false,

    /// Call with whatever the client sends.
    pub fn hear(peer: *Peer) void {
        peer.heard.store(true, .monotonic);
    }
};

/// `peer` must stay in place until `remove`.
pub fn add(self: *Pinger, io: Io, peer: *Peer) void {
    if (self.interval.nanoseconds <= 0) return;
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (self.task == null) self.task = io.concurrent(run, .{ self, io }) catch return;
    peer.due = Io.Timestamp.now(io, .awake).addDuration(self.interval);
    peer.added = true;
    self.queue.append(&peer.node);
}

/// Waits out a ping under way.
pub fn remove(self: *Pinger, io: Io, peer: *Peer) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    if (!peer.added) return;
    while (self.current == peer) self.idle.waitUncancelable(io, &self.mutex);
    self.queue.remove(&peer.node);
    peer.added = false;
}

/// Once nothing adds sockets anymore.
pub fn deinit(self: *Pinger, io: Io) void {
    if (self.task) |*task| task.cancel(io);
    self.task = null;
}

fn run(self: *Pinger, io: Io) void {
    // A socket added meanwhile is due after an interval at the earliest.
    while (true) io.sleep(self.pingDue(io), .awake) catch return;
}

// Returns how long until the next is due.
fn pingDue(self: *Pinger, io: Io) Io.Duration {
    // A write would swallow the cancelation `run` ends on.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);

    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    while (self.queue.first) |node| {
        const peer: *Peer = @alignCast(@fieldParentPtr("node", node));
        const now: Io.Timestamp = .now(io, .awake);
        if (peer.due.compare(.gt, now)) return now.durationTo(peer.due);

        self.queue.remove(node);
        peer.due = now.addDuration(self.interval);
        self.queue.append(node);

        // Unlocked, so a slow write doesn't hold up sockets that open or close.
        self.current = peer;
        self.mutex.unlock(io);
        if (!peer.heard.swap(false, .monotonic)) {
            peer.drop(peer.ctx);
        } else if (!peer.ping(peer.ctx)) peer.hear();
        self.mutex.lockUncancelable(io);
        self.current = null;
        self.idle.broadcast(io);
    }
    return self.interval;
}
