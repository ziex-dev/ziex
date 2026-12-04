/// Build Server Protocol backend (`zig build --listen=-`).
const Bsp = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Configuration = std.Build.Configuration;
const Client = std.zig.Client;
const Server = std.zig.Server;

const Builder = @import("../Builder.zig");
const Process = @import("../Process.zig");
const ProgressPty = @import("ProgressPty.zig");
const log = std.log.scoped(.builder_bsp);

const Event = Builder.Event;
const Diagnostic = Builder.Diagnostic;
const InitOptions = Builder.InitOptions;

allocator: Allocator,
io: Io,
child_process: std.process.Child,
multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined,
multi_reader: Io.File.MultiReader = undefined,
stdin_buffer: [256]u8 = undefined,
stdin_writer: Io.File.Writer = undefined,
client: Client = undefined,
/// stderr of the child when available; otherwise stderr is a plain pipe.
progress_pty: ?ProgressPty = null,
conf_arena: std.heap.ArenaAllocator,
configuration: ?Configuration = null,
step_dependants: []const []const Configuration.Step.Index = &.{},
reachable_steps: std.bit_set.Dynamic = .{},
step_scratch: std.ArrayList(Configuration.Step.Index) = .empty,
pending: std.ArrayList(Event) = .empty,
first_build_done: bool = false,
first_cycle_done: bool = false,
previous_had_errors: bool = false,
cycle_started_at: ?Io.Timestamp = null,
/// Accumulated during one build_started…build_completed cycle.
cycle: Cycle = .{},
want_watch: bool = true,
/// Build root the child runs in; its relative paths resolve against it.
cwd: ?[]const u8 = null,
watching: bool = false,
closed: bool = false,

const Cycle = struct {
    server_fresh: bool = false,
    client_fresh: bool = false,
    assets_fresh: bool = false,
    had_failure: bool = false,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    asset_paths: std.ArrayList([]const u8) = .empty,
    running_steps: std.ArrayList(Configuration.Step.Index) = .empty,
    step_starts: std.ArrayList(StepStart) = .empty,
    shown_step: ?Configuration.Step.Index = null,
    shown_step_done: bool = false,
    expected_steps: std.bit_set.Dynamic = .{},
    expected_count: u32 = 0,
    completed_count: u32 = 0,
    /// `Phase.hash` of the last reported phase, to skip unchanged frames.
    phase_hash: u64 = 0,

    fn reset(self: *Cycle, allocator: Allocator) void {
        freeDiagnostics(allocator, &self.diagnostics);
        for (self.asset_paths.items) |p| allocator.free(p);
        self.asset_paths.clearRetainingCapacity();
        self.running_steps.clearRetainingCapacity();
        self.step_starts.clearRetainingCapacity();
        self.shown_step = null;
        self.shown_step_done = false;
        self.expected_steps.unsetAll();
        self.expected_count = 0;
        self.completed_count = 0;
        self.phase_hash = 0;
        self.server_fresh = false;
        self.client_fresh = false;
        self.assets_fresh = false;
        self.had_failure = false;
    }

    fn deinit(self: *Cycle, allocator: Allocator) void {
        freeDiagnostics(allocator, &self.diagnostics);
        self.diagnostics.deinit(allocator);
        for (self.asset_paths.items) |p| allocator.free(p);
        self.asset_paths.deinit(allocator);
        self.running_steps.deinit(allocator);
        self.step_starts.deinit(allocator);
    }
};

pub fn init(self: *Bsp, io: Io, options: InitOptions) !void {
    var argv = try std.ArrayList([]const u8).initCapacity(options.allocator, options.argv.len + 2);
    defer argv.deinit(options.allocator);
    try argv.appendSlice(options.allocator, options.argv);
    if (argv.items.len == 0 or !std.mem.eql(u8, argv.items[argv.items.len - 1], "--listen=-")) {
        try argv.append(options.allocator, "--listen=-");
    }

    log.debug("bsp cmd: {f}", .{std.zig.SubprocessCommand{ .argv = argv.items }});

    var progress_pty: ?ProgressPty = ProgressPty.open(io) catch |err| pty: {
        log.debug("progress pty unavailable: {t}", .{err});
        break :pty null;
    };
    errdefer if (progress_pty) |*pty| pty.deinit(io, options.allocator);

    var child_process = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = options.environ_map,
        .cwd = if (options.cwd) |dir| .{ .path = dir } else .inherit,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = if (progress_pty) |pty| .{ .file = pty.replica.? } else .pipe,
        .pgid = Process.own_group,
    });
    errdefer Process.stop(&child_process, io, 1000);
    if (progress_pty) |*pty| pty.closeReplica(io);

    self.* = .{
        .allocator = options.allocator,
        .io = io,
        .child_process = child_process,
        .conf_arena = .init(options.allocator),
        .want_watch = options.watch,
        .cwd = options.cwd,
        .progress_pty = progress_pty,
    };
    errdefer self.conf_arena.deinit();

    self.multi_reader.init(
        options.allocator,
        io,
        self.multi_reader_buffer.toStreams(),
        &.{ child_process.stdout.?, if (progress_pty) |pty| pty.master else child_process.stderr.? },
    );
    errdefer self.multi_reader.deinit();

    self.stdin_writer = child_process.stdin.?.writerStreaming(io, &self.stdin_buffer);
    self.client = .{
        .in = self.multi_reader.reader(0),
        .out = &self.stdin_writer.interface,
    };

    try self.handshakeAndWatch(io);
}

pub fn builder(self: *Bsp) Builder {
    return .{
        .userdata = self,
        .vtable = &.{
            .deinit = &vtableDeinit,
            .next = &vtableNext,
            .child = &vtableChild,
        },
    };
}

fn vtableDeinit(userdata: ?*anyopaque, io: Io) void {
    const self: *Bsp = @ptrCast(@alignCast(userdata));
    self.deinit(io);
}

fn vtableChild(userdata: ?*anyopaque) *std.process.Child {
    const self: *Bsp = @ptrCast(@alignCast(userdata));
    return &self.child_process;
}

fn vtableNext(userdata: ?*anyopaque, io: Io) anyerror!?Event {
    const self: *Bsp = @ptrCast(@alignCast(userdata));
    return self.nextEvent(io);
}

pub fn deinit(self: *Bsp, io: Io) void {
    if (self.child_process.id != null and !self.closed) {
        self.client.serveBodylessMessage(.exit) catch {};
        self.stdin_writer.interface.flush() catch {};
    }
    // zig build may ignore `exit` after an interrupted compile.
    Process.waitOrKill(&self.child_process, io, 2000);
    for (self.pending.items) |*event| freeEvent(event);
    self.pending.deinit(self.allocator);
    self.step_scratch.deinit(self.allocator);
    self.cycle.deinit(self.allocator);
    self.multi_reader.deinit();
    if (self.progress_pty) |*pty| pty.deinit(io, self.allocator);
    self.conf_arena.deinit();
}

fn handshakeAndWatch(self: *Bsp, io: Io) !void {
    // bsp_handshake
    {
        const message = try self.receiveMessage();
        if (message.tag != .bsp_handshake) return error.UnexpectedMessage;
        var r: Io.Reader = .fixed(message.body);
        const handshake = try r.takeStruct(Server.Message.Handshake, .little);
        if (handshake.version != Server.build_system_version) {
            log.warn("bsp version mismatch: got {d} want {d}", .{ handshake.version, Server.build_system_version });
        }
        if (!handshake.flags.file_system_watch_supported) {
            log.warn("bsp server does not support file watching", .{});
        }
    }

    // bsp_configuration | bsp_configuration_failed
    {
        const message = try self.receiveMessage();
        switch (message.tag) {
            .bsp_configuration => try self.loadConfiguration(io, message.body),
            .bsp_configuration_failed => return self.configurationFailed(message.body),
            else => return error.UnexpectedMessage,
        }
    }

    try self.serveDefaultStep();
}

fn loadConfiguration(self: *Bsp, io: Io, path: []const u8) !void {
    const resolved = if (self.cwd) |dir| try std.Io.Dir.path.resolveAlloc(self.allocator, &.{ dir, path }) else path;
    defer if (self.cwd != null) self.allocator.free(resolved);
    var file = try Io.Dir.cwd().openFile(io, resolved, .{});
    defer file.close(io);
    self.configuration = try Configuration.loadFile(self.conf_arena.allocator(), io, file);
    try self.buildStepGraph();
}

fn configurationFailed(self: *Bsp, body: []const u8) !void {
    var eb = try Server.allocErrorBundle(self.allocator, body);
    defer eb.deinit(self.allocator);
    try self.appendErrorBundle(&eb);
    try self.pending.append(self.allocator, .{ .errors = .{
        .allocator = self.allocator,
        .success = false,
        .diagnostics = try self.cycle.diagnostics.toOwnedSlice(self.allocator),
    } });
    self.cycle.diagnostics = .empty;
    self.previous_had_errors = true;
    // The build runner exits after a failed configure.
    self.closed = true;
}

/// The build runner waits for `bsp_build_steps` after every
/// `bsp_configuration`, including reconfigures triggered by build.zig edits.
fn serveDefaultStep(self: *Bsp) !void {
    const c = &self.configuration.?;
    try self.client.serveBuildSteps(&.{c.default_step}, .{ .watch = self.want_watch });
    self.watching = self.want_watch;
}

fn nextEvent(self: *Bsp, io: Io) !?Event {
    _ = io;
    if (self.pending.items.len > 0) {
        return self.pending.orderedRemove(0);
    }
    if (self.closed) return null;

    while (try self.receive()) |incoming| switch (incoming) {
        .message => |message| {
            if (try self.handleMessage(message.tag, message.body)) |event| return event;
            if (self.pending.items.len > 0) return self.pending.orderedRemove(0);
        },
        .progress_frame => if (self.phaseEvent()) |event| return event,
    };
    self.closed = true;
    if (self.pending.items.len > 0) return self.pending.orderedRemove(0);
    return null;
}

const Message = struct { tag: Server.Message.Tag, body: []const u8 };

const Incoming = union(enum) {
    message: Message,
    /// `progress_pty` latched a new frame.
    progress_frame,
};

/// Waits for the next BSP message or progress frame; null once stdout ends.
/// A message body is valid until the next call.
fn receive(self: *Bsp) !?Incoming {
    const Header = Server.Message.Header;
    const stdout = self.multi_reader.reader(0);
    while (true) {
        if (stdout.bufferedLen() >= @sizeOf(Header)) {
            var header_reader: Io.Reader = .fixed(stdout.buffered()[0..@sizeOf(Header)]);
            const header = header_reader.takeStruct(Header, .little) catch unreachable;
            if (stdout.bufferedLen() - @sizeOf(Header) >= header.bytes_len) {
                stdout.toss(@sizeOf(Header));
                const body = stdout.take(header.bytes_len) catch unreachable;
                log.debug("received {t} ({d} bytes)", .{ header.tag, body.len });
                return .{ .message = .{ .tag = header.tag, .body = body } };
            }
        }
        if (self.progress_pty) |*pty| {
            if (try pty.feed(self.allocator, self.multi_reader.reader(1))) return .progress_frame;
        }
        // Only stdout ends the session; the pty may error (EIO) or outlive it.
        if (self.multi_reader.streams.contexts()[0].err) |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
        self.multi_reader.fill(64, .none) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
    }
}

fn receiveMessage(self: *Bsp) !Message {
    while (try self.receive()) |incoming| switch (incoming) {
        .message => |message| return message,
        .progress_frame => {},
    };
    return error.EndOfStream;
}

fn handleMessage(self: *Bsp, tag: Server.Message.Tag, body: []const u8) !?Event {
    const c = &(self.configuration orelse return error.UnexpectedMessage);

    switch (tag) {
        .bsp_build_started => {
            self.cycle.reset(self.allocator);
            if (self.progress_pty) |*pty| pty.reset();
            self.cycle_started_at = Io.Timestamp.now(self.io, .awake);
            if (!self.first_build_done) {
                self.cycle.expected_steps.setUnion(self.reachable_steps);
                self.cycle.expected_count = @intCast(self.reachable_steps.count());
            }
            if (!self.first_cycle_done) return null;
            log.debug("change_detected", .{});
            return .change_detected;
        },
        .bsp_step_started => {
            var reader: Io.Reader = .fixed(body);
            const step_index: Configuration.Step.Index = @fromBackingInt(@intCast(try reader.takeInt(u32, .little)));
            try self.cycle.running_steps.append(self.allocator, step_index);
            try self.cycle.step_starts.append(self.allocator, .{ .index = step_index, .at = Io.Timestamp.now(self.io, .awake) });
            try self.expectStepAndDependants(step_index);
            if (self.cycle.shown_step == null or self.cycle.shown_step_done) {
                self.cycle.shown_step = step_index;
                self.cycle.shown_step_done = false;
            }
            return self.progressEvent(c);
        },
        .bsp_step_completed => {
            var reader: Io.Reader = .fixed(body);
            const bsc = try reader.takeStruct(Server.Message.BuildStepCompleted, .little);
            const step_name = bsc.step_index.ptr(c).name.slice(c);

            var eb = try std.zig.ErrorBundle.readAlloc(
                &reader,
                self.allocator,
                bsc.error_bundle.extra_len,
                bsc.error_bundle.string_bytes_len,
            );
            defer eb.deinit(self.allocator);

            // Consume generated-file trailer so the reader stays consistent.
            const modified_files: []align(1) Server.Message.GeneratedFile = @ptrCast(
                try reader.take(bsc.generated_files_len * @sizeOf(Server.Message.GeneratedFile)),
            );
            for (modified_files) |modified_file| {
                _ = try reader.takeEnum(Server.Message.PathPrefix, .little);
                _ = try reader.take(modified_file.path_len);
            }

            log.debug("step {q} {t}", .{ step_name, bsc.status });

            switch (bsc.status) {
                .failure => {
                    self.cycle.had_failure = true;
                    try self.appendErrorBundle(&eb);
                },
                .success => {
                    if (isServerStep(step_name)) self.cycle.server_fresh = true;
                    if (isClientStep(step_name)) self.cycle.client_fresh = true;
                    if (isAssetStep(step_name)) {
                        self.cycle.assets_fresh = true;
                        try self.rememberAssetPath(step_name);
                    }
                },
                .skipped, .skipped_oom => {},
            }
            return self.advanceShownStep(c, bsc.step_index, .{
                .name = step_name,
                .status = switch (bsc.status) {
                    .success => .success,
                    .failure => .failure,
                    .skipped, .skipped_oom => .skipped,
                },
                .duration_ms = self.stepDurationMs(bsc.step_index),
            });
        },
        .bsp_build_completed => {
            // One-shot builds (`watch = false`) leave the runner waiting for
            // another message; stop the event loop after this cycle.
            if (!self.watching) self.closed = true;
            self.first_cycle_done = true;

            const duration_ms = self.cycleDurationMs();
            if (self.cycle.had_failure or self.cycle.diagnostics.items.len > 0) {
                self.previous_had_errors = true;
                const diagnostics = try self.cycle.diagnostics.toOwnedSlice(self.allocator);
                self.cycle.diagnostics = .empty;
                return .{ .errors = .{
                    .allocator = self.allocator,
                    .success = false,
                    .diagnostics = diagnostics,
                } };
            }

            const restart = self.cycle.server_fresh or self.cycle.client_fresh;
            if (!self.first_build_done) {
                self.first_build_done = true;
                self.previous_had_errors = false;
                return .{ .should_restart = duration_ms };
            }
            if (restart) {
                self.previous_had_errors = false;
                return .{ .should_restart = duration_ms };
            }
            if (self.cycle.assets_fresh) {
                const files = self.cycle.asset_paths.toOwnedSlice(self.allocator) catch &.{};
                self.cycle.asset_paths = .empty;
                if (self.previous_had_errors) self.previous_had_errors = false;
                return .{ .assets_installed = .{
                    .allocator = self.allocator,
                    .files = files,
                    .build_duration_ms = duration_ms,
                } };
            }
            if (self.previous_had_errors) {
                self.previous_had_errors = false;
                return .resolved;
            }
            return .{ .build_complete_no_change = duration_ms };
        },
        .bsp_configuration => {
            // build.zig inputs changed and the runner reconfigured. Step
            // indices from the old configuration are now meaningless.
            log.debug("reconfigured", .{});
            self.cycle.reset(self.allocator);
            self.step_dependants = &.{};
            self.reachable_steps = .{};
            self.configuration = null;
            _ = self.conf_arena.reset(.retain_capacity);
            try self.loadConfiguration(self.io, body);
            try self.serveDefaultStep();
            return null;
        },
        .bsp_configuration_failed => {
            try self.configurationFailed(body);
            return null;
        },
        else => {
            log.warn("unexpected bsp message: {t}", .{tag});
            return null;
        },
    }
}

/// Drops `finished` from the running set; if it was the step on display,
/// hands the display over to the most recently started step still running.
fn advanceShownStep(self: *Bsp, c: *const Configuration, finished: Configuration.Step.Index, result: Builder.StepFinished) Event {
    const running = &self.cycle.running_steps;
    if (std.mem.findScalar(Configuration.Step.Index, running.items, finished)) |i| {
        _ = running.orderedRemove(i);
        self.cycle.completed_count += 1;
    }
    if (self.cycle.shown_step == finished) {
        if (running.last()) |next_step| {
            self.cycle.shown_step = next_step;
        } else {
            self.cycle.shown_step_done = true;
        }
    }
    var event = self.progressEvent(c);
    event.step_progress.finished = result;
    return event;
}

fn progressEvent(self: *const Bsp, c: *const Configuration) Event {
    return .{ .step_progress = .{
        .step = if (self.cycle.shown_step) |s| s.ptr(c).name.slice(c) else null,
        .completed = self.cycle.completed_count,
        .total = @max(self.cycle.expected_count, self.cycle.completed_count),
        .phase = self.shownPhase(c),
    } };
}

fn shownPhase(self: *const Bsp, c: *const Configuration) ?ProgressPty.Phase {
    const pty = if (self.progress_pty) |*pty| pty else return null;
    const step = self.cycle.shown_step orelse return null;
    if (self.cycle.shown_step_done) return null;
    return pty.phase(step.ptr(c).name.slice(c));
}

/// A progress event when a new frame changed the shown step's phase.
fn phaseEvent(self: *Bsp) ?Event {
    const c = &(self.configuration orelse return null);
    const phase = self.shownPhase(c) orelse return null;
    const hash = phase.hash();
    if (hash == self.cycle.phase_hash) return null;
    self.cycle.phase_hash = hash;
    return self.progressEvent(c);
}

const StepStart = struct { index: Configuration.Step.Index, at: Io.Timestamp };

fn stepDurationMs(self: *Bsp, index: Configuration.Step.Index) u64 {
    for (self.cycle.step_starts.items, 0..) |start, i| {
        if (start.index != index) continue;
        _ = self.cycle.step_starts.swapRemove(i);
        return @intCast(@max(start.at.durationTo(Io.Timestamp.now(self.io, .awake)).toMilliseconds(), 0));
    }
    return 0;
}

/// Precomputes reverse edges for every step reachable from the default step.
fn buildStepGraph(self: *Bsp) !void {
    const c = &self.configuration.?;
    const arena = self.conf_arena.allocator();
    const steps_len = c.steps.len;

    var reachable = try std.bit_set.Dynamic.initEmpty(arena, steps_len);
    const dependants_len = try arena.alloc(u32, steps_len);
    @memset(dependants_len, 0);

    const stack = &self.step_scratch;
    stack.clearRetainingCapacity();
    try stack.append(self.allocator, c.default_step);
    reachable.set(@backingInt(c.default_step));
    while (stack.pop()) |step_index| {
        for (step_index.ptr(c).deps.slice(c)) |dep| {
            dependants_len[@backingInt(dep)] += 1;
            if (reachable.isSet(@backingInt(dep))) continue;
            reachable.set(@backingInt(dep));
            try stack.append(self.allocator, dep);
        }
    }

    const dependants = try arena.alloc([]Configuration.Step.Index, steps_len);
    for (dependants, dependants_len) |*list, len| {
        list.* = try arena.alloc(Configuration.Step.Index, len);
    }
    @memset(dependants_len, 0);
    var it = reachable.iterator(.{});
    while (it.next()) |i| {
        const step_index: Configuration.Step.Index = @fromBackingInt(@intCast(i));
        for (step_index.ptr(c).deps.slice(c)) |dep| {
            const d = @backingInt(dep);
            dependants[d][dependants_len[d]] = step_index;
            dependants_len[d] += 1;
        }
    }

    self.step_dependants = dependants;
    self.reachable_steps = reachable;
    self.cycle.expected_steps = try std.bit_set.Dynamic.initEmpty(arena, steps_len);
}

/// The build system re-runs every dependant of a dirty step, so a started
/// step implies its whole dependant closure will run this cycle.
fn expectStepAndDependants(self: *Bsp, step_index: Configuration.Step.Index) !void {
    const expected = &self.cycle.expected_steps;
    if (@backingInt(step_index) >= expected.bit_length) return;
    if (expected.isSet(@backingInt(step_index))) return;

    const stack = &self.step_scratch;
    stack.clearRetainingCapacity();
    expected.set(@backingInt(step_index));
    self.cycle.expected_count += 1;
    try stack.append(self.allocator, step_index);
    while (stack.pop()) |current| {
        for (self.step_dependants[@backingInt(current)]) |dependant| {
            if (expected.isSet(@backingInt(dependant))) continue;
            expected.set(@backingInt(dependant));
            self.cycle.expected_count += 1;
            try stack.append(self.allocator, dependant);
        }
    }
}

fn cycleDurationMs(self: *const Bsp) u64 {
    const started = self.cycle_started_at orelse return 0;
    const now = Io.Timestamp.now(self.io, .awake);
    return @intCast(started.durationTo(now).toMilliseconds());
}

fn rememberAssetPath(self: *Bsp, step_name: []const u8) !void {
    const web_path = assetWebPath(step_name) orelse return;
    const owned = try self.allocator.dupe(u8, web_path);
    errdefer self.allocator.free(owned);
    try self.cycle.asset_paths.append(self.allocator, owned);
}

fn appendErrorBundle(self: *Bsp, eb: *const std.zig.ErrorBundle) !void {
    if (eb.errorMessageCount() == 0) return;
    for (eb.getMessages()) |msg_index| {
        const msg = eb.getErrorMessage(msg_index);
        const message = try self.allocator.dupe(u8, eb.nullTerminatedString(msg.msg));
        errdefer self.allocator.free(message);

        var file: []const u8 = "";
        var line: u32 = 0;
        var col: u32 = 0;
        var source_line: ?[]const u8 = null;
        if (msg.src_loc != .none) {
            const src = eb.getSourceLocation(msg.src_loc);
            file = try self.allocator.dupe(u8, eb.nullTerminatedString(src.src_path));
            line = src.line + 1;
            col = src.column + 1;
            if (src.source_line != 0) {
                source_line = try self.allocator.dupe(u8, eb.nullTerminatedString(src.source_line));
            }
        } else {
            file = try self.allocator.dupe(u8, "");
        }
        errdefer self.allocator.free(file);
        errdefer if (source_line) |sl| self.allocator.free(sl);

        try self.cycle.diagnostics.append(self.allocator, .{
            .file = file,
            .line = line,
            .col = col,
            .kind = .@"error",
            .message = message,
            .source_line = source_line,
        });

        for (eb.getNotes(msg_index)) |note_index| {
            const note = eb.getErrorMessage(note_index);
            const note_msg = try self.allocator.dupe(u8, eb.nullTerminatedString(note.msg));
            errdefer self.allocator.free(note_msg);
            var note_file: []const u8 = "";
            var note_line: u32 = 0;
            var note_col: u32 = 0;
            if (note.src_loc != .none) {
                const src = eb.getSourceLocation(note.src_loc);
                note_file = try self.allocator.dupe(u8, eb.nullTerminatedString(src.src_path));
                note_line = src.line + 1;
                note_col = src.column + 1;
            } else {
                note_file = try self.allocator.dupe(u8, file);
            }
            errdefer self.allocator.free(note_file);
            try self.cycle.diagnostics.append(self.allocator, .{
                .file = note_file,
                .line = note_line,
                .col = note_col,
                .kind = .note,
                .message = note_msg,
            });
        }
        try self.appendReferenceTrace(eb, msg);
    }
}

// `ErrorBundle.extraData` is private: a SourceLocation (all u32 fields) is
// followed by `reference_trace_len` (decl_name, src_loc) pairs.
fn appendReferenceTrace(self: *Bsp, eb: *const std.zig.ErrorBundle, msg: std.zig.ErrorBundle.ErrorMessage) !void {
    if (msg.src_loc == .none) return;
    const src = eb.getSourceLocation(msg.src_loc);
    const fields = @typeInfo(std.zig.ErrorBundle.SourceLocation).@"struct".field_names.len;
    var index = @backingInt(msg.src_loc) + fields;
    for (0..src.reference_trace_len) |_| {
        if (index + 1 >= eb.extra.len) return;
        const decl_name = eb.extra[index];
        const loc: std.zig.ErrorBundle.SourceLocationIndex = @fromBackingInt(@intCast(eb.extra[index + 1]));
        index += 2;
        if (loc == .none) continue;
        const ref = eb.getSourceLocation(loc);
        const file = try self.allocator.dupe(u8, eb.nullTerminatedString(ref.src_path));
        errdefer self.allocator.free(file);
        const message = try self.allocator.print("referenced by {s}", .{eb.nullTerminatedString(decl_name)});
        errdefer self.allocator.free(message);
        try self.cycle.diagnostics.append(self.allocator, .{
            .file = file,
            .line = ref.line + 1,
            .col = ref.column + 1,
            .kind = .reference,
            .message = message,
        });
    }
}

fn isServerStep(name: []const u8) bool {
    return std.mem.find(u8, name, "server") != null;
}

fn isClientStep(name: []const u8) bool {
    return std.mem.find(u8, name, "client") != null;
}

fn isAssetStep(name: []const u8) bool {
    return std.mem.eql(u8, name, "install public/") or
        std.mem.eql(u8, name, "install assets/") or
        std.mem.startsWith(u8, name, "install public") or
        std.mem.startsWith(u8, name, "install assets");
}

fn assetWebPath(step_name: []const u8) ?[]const u8 {
    if (std.mem.find(u8, step_name, "public")) |_| return "/";
    if (std.mem.find(u8, step_name, "assets")) |_| return "/assets/";
    return null;
}

fn freeDiagnostics(allocator: Allocator, diagnostics: *std.ArrayList(Diagnostic)) void {
    for (diagnostics.items) |d| {
        allocator.free(d.file);
        allocator.free(d.message);
        if (d.source_line) |sl| allocator.free(sl);
        if (d.caret_line) |cl| allocator.free(cl);
    }
    diagnostics.clearRetainingCapacity();
}

fn freeEvent(event: *Event) void {
    switch (event.*) {
        .errors => |*r| r.deinit(),
        .assets_installed => |*a| a.deinit(),
        else => {},
    }
}
