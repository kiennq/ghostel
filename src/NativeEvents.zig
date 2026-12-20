//! Native terminal producers publish complete event batches. The pipe only wakes Emacs.
const std = @import("std");
const emacs = @import("emacs");
const RefCount = @import("RefCount.zig").RefCount;
const Effect = @import("NativeHandoff.zig").Effect;

const Self = @This();
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.NativeEvents);
const max_pending = 32 * 1024 * 1024;
const max_reason = 512;

const Completion = union(enum) {
    pty: struct { pid: i64, status: u32 },
    stream: struct { offset: u64, reason: [max_reason]u8, len: usize },
};

const PendingEvent = union(enum) {
    batch: []u8,
    terminal_open,
    terminal_effect: Effect,
    terminal_reply: struct { id: ?u64, bytes: []u8 },
    terminal_control: struct { id: u64, bytes: []u8 },
    terminal_resize: struct { id: u64, cols: u16, rows: u16, x: u32, y: u32 },
    terminal_snapshot: u64,
    terminal_fence: u64,
    terminal_close: struct { id: ?u64, reason: []u8 },
    terminal_redraw,
    terminal_wire: []u8,
};

const Delivery = union(enum) {
    batch: []const u8,
    terminal_open,
    terminal_effect: Effect,
    terminal_reply: struct { id: ?u64, bytes: []const u8 },
    terminal_control: struct { id: u64, bytes: []const u8 },
    terminal_resize: struct { id: u64, cols: u16, rows: u16, x: u32, y: u32 },
    terminal_snapshot: u64,
    terminal_fence: u64,
    terminal_close: struct { id: ?u64, reason: []const u8 },
    terminal_redraw,
    terminal_wire: []const u8,
    completed: Completion,
    ended,
    idle,
};

fn pendingEventBytes(event: PendingEvent) usize {
    return switch (event) {
        .batch => |bytes| bytes.len,
        .terminal_effect => |effect| effect.storage.len,
        .terminal_reply => |reply| reply.bytes.len,
        .terminal_control => |control| control.bytes.len,
        .terminal_close => |close| close.reason.len,
        .terminal_wire => |wire| wire.len,
        else => 0,
    };
}

fn eventFree(alloc: Allocator, event: PendingEvent) void {
    switch (event) {
        .batch => |bytes| if (bytes.len != 0) alloc.free(bytes),
        .terminal_effect => |effect| alloc.free(effect.storage),
        .terminal_reply => |reply| if (reply.bytes.len != 0) alloc.free(reply.bytes),
        .terminal_control => |control| if (control.bytes.len != 0) alloc.free(control.bytes),
        .terminal_close => |close| if (close.reason.len != 0) alloc.free(close.reason),
        .terminal_wire => |wire| if (wire.len != 0) alloc.free(wire),
        else => {},
    }
}

alloc: Allocator,
io: std.Io,
refcount: RefCount(Self) = .init(1),
mutex: std.Io.Mutex = .init,
space: std.Io.Event = .unset,
backpressure_waiting: std.Io.Event = .unset,
pending: std.ArrayList(PendingEvent) = .empty,
pending_bytes: usize = 0,
pending_limit: usize = max_pending,
completion: ?Completion = null,
notified: bool = false,
closed: bool = false,
producer_cancelled: bool = false,
draining: bool = false,
pipe_ended: bool = false,
last_taken: ?PendingEvent = null,

pub fn create(alloc: Allocator, io: std.Io) !*Self {
    const self = try alloc.create(Self);
    self.* = .{ .alloc = alloc, .io = io };
    return self;
}

pub fn destroy(self: *Self) void {
    if (self.last_taken) |event| eventFree(self.alloc, event);
    for (self.pending.items) |event| eventFree(self.alloc, event);
    self.pending.deinit(self.alloc);
    self.alloc.destroy(self);
}

pub fn stop(self: *Self) void {
    self.mutex.lockUncancelable(self.io);
    self.closed = true;
    if (self.last_taken) |event| eventFree(self.alloc, event);
    self.last_taken = null;
    for (self.pending.items) |event| eventFree(self.alloc, event);
    self.pending.clearRetainingCapacity();
    self.pending_bytes = 0;
    self.completion = null;
    self.mutex.unlock(self.io);
    self.space.set(self.io);
}

pub fn cancelPublish(self: *Self) void {
    self.mutex.lockUncancelable(self.io);
    self.producer_cancelled = true;
    self.mutex.unlock(self.io);
    self.space.set(self.io);
}

pub fn publish(self: *Self, writer: anytype, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    while (true) {
        self.space.reset();
        const notify = try self.append(bytes) orelse {
            self.backpressure_waiting.set(self.io);
            self.space.wait(self.io) catch |err| {
                self.backpressure_waiting.reset();
                return err;
            };
            self.backpressure_waiting.reset();
            continue;
        };
        if (notify) writer.write("!") catch return error.NativeEventWakeFailed;
        return;
    }
}

fn append(self: *Self, bytes: []const u8) !?bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.closed or self.producer_cancelled) return error.NativeEventQueueClosed;
    // Let an already contiguous producer batch through by itself, even at the limit.
    if (self.pending_bytes != 0 and bytes.len > self.pending_limit -| self.pending_bytes)
        return null;
    if (self.pending.items.len != 0) {
        const last = &self.pending.items[self.pending.items.len - 1];
        switch (last.*) {
            .batch => |batch| {
                const new_len = std.math.add(usize, batch.len, bytes.len) catch
                    return error.OutOfRange;
                const grown = try self.alloc.realloc(batch, new_len);
                @memcpy(grown[batch.len..], bytes);
                last.* = .{ .batch = grown };
            },
            else => {
                const copy = try self.alloc.dupe(u8, bytes);
                errdefer self.alloc.free(copy);
                try self.pending.append(self.alloc, .{ .batch = copy });
            },
        }
    } else {
        const copy = try self.alloc.dupe(u8, bytes);
        errdefer self.alloc.free(copy);
        try self.pending.append(self.alloc, .{ .batch = copy });
    }
    self.pending_bytes += bytes.len;
    const wake = !self.notified;
    self.notified = true;
    return wake;
}

fn appendTerminalEvent(self: *Self, event: PendingEvent) !?bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.closed or self.producer_cancelled) return error.NativeEventQueueClosed;
    const bytes = pendingEventBytes(event);
    if (bytes != 0 and self.pending_bytes != 0 and
        bytes > self.pending_limit -| self.pending_bytes)
        return null;
    try self.pending.append(self.alloc, event);
    self.pending_bytes += bytes;
    const wake = !self.notified;
    self.notified = true;
    return wake;
}

fn publishTerminalEvent(self: *Self, writer: anytype, event: PendingEvent) !void {
    var accepted = false;
    errdefer if (!accepted) eventFree(self.alloc, event);
    while (true) {
        self.space.reset();
        const notify = try self.appendTerminalEvent(event) orelse {
            self.backpressure_waiting.set(self.io);
            self.space.wait(self.io) catch |err| {
                self.backpressure_waiting.reset();
                return err;
            };
            self.backpressure_waiting.reset();
            continue;
        };
        accepted = true;
        if (notify) writer.write("!") catch return error.NativeEventWakeFailed;
        return;
    }
}

fn validateTerminalId(id: u64) !void {
    _ = std.math.cast(i64, id) orelse return error.InvalidTerminalId;
}

fn validateOptionalTerminalId(id: ?u64) !void {
    if (id) |value| try validateTerminalId(value);
}

pub fn publishTerminalOpen(self: *Self, writer: anytype) !void {
    try self.publishTerminalEvent(writer, .terminal_open);
}

pub fn publishTerminalEffect(self: *Self, writer: anytype, form: []const u8) !void {
    try self.publishTerminalEvent(writer, .{ .terminal_effect = try Effect.decode(self.alloc, form) });
}

pub fn publishTerminalReply(self: *Self, writer: anytype, id: ?u64, bytes: []const u8) !void {
    try validateOptionalTerminalId(id);
    const copy = try self.alloc.dupe(u8, bytes);
    try self.publishTerminalEvent(writer, .{
        .terminal_reply = .{ .id = id, .bytes = copy },
    });
}

pub fn publishTerminalControl(self: *Self, writer: anytype, id: u64, bytes: []const u8) !void {
    try validateTerminalId(id);
    const copy = try self.alloc.dupe(u8, bytes);
    try self.publishTerminalEvent(writer, .{
        .terminal_control = .{ .id = id, .bytes = copy },
    });
}

pub fn publishTerminalResize(
    self: *Self,
    writer: anytype,
    id: u64,
    cols: u16,
    rows: u16,
    x: u32,
    y: u32,
) !void {
    try validateTerminalId(id);
    try self.publishTerminalEvent(writer, .{
        .terminal_resize = .{ .id = id, .cols = cols, .rows = rows, .x = x, .y = y },
    });
}

pub fn publishTerminalSnapshot(self: *Self, writer: anytype, id: u64) !void {
    try validateTerminalId(id);
    try self.publishTerminalEvent(writer, .{ .terminal_snapshot = id });
}

pub fn publishTerminalFence(self: *Self, writer: anytype, id: u64) !void {
    try validateTerminalId(id);
    try self.publishTerminalEvent(writer, .{ .terminal_fence = id });
}

pub fn publishTerminalClose(self: *Self, writer: anytype, id: ?u64, reason: []const u8) !void {
    try validateOptionalTerminalId(id);
    const copy = try self.alloc.dupe(u8, reason);
    try self.publishTerminalEvent(writer, .{
        .terminal_close = .{ .id = id, .reason = copy },
    });
}

pub fn publishTerminalRedraw(self: *Self, writer: anytype) !void {
    try self.publishTerminalEvent(writer, .terminal_redraw);
}

pub fn publishTerminalWire(self: *Self, writer: anytype, bytes: []const u8) !void {
    const copy = try self.alloc.dupe(u8, bytes);
    try self.publishTerminalEvent(writer, .{ .terminal_wire = copy });
}

pub fn finishPty(self: *Self, writer: anytype, pid: i64, status: u32) void {
    self.finish(writer, .{ .pty = .{ .pid = pid, .status = status } });
}

pub fn finishStream(self: *Self, writer: anytype, offset: u64, reason: []const u8) void {
    var done: Completion = .{ .stream = .{
        .offset = offset,
        .reason = undefined,
        .len = @min(reason.len, max_reason),
    } };
    @memcpy(done.stream.reason[0..done.stream.len], reason[0..done.stream.len]);
    self.finish(writer, done);
}

fn finish(self: *Self, writer: anytype, completion: Completion) void {
    self.mutex.lockUncancelable(self.io);
    if (self.closed) {
        self.mutex.unlock(self.io);
        return;
    }
    self.closed = true;
    self.completion = completion;
    const wake = !self.notified;
    self.notified = true;
    self.mutex.unlock(self.io);
    if (wake) writer.write("!") catch |err|
        log.debug("native event pipe closed before completion wake: {s}", .{@errorName(err)});
}

pub fn take(self: *Self) Delivery {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.last_taken) |event| eventFree(self.alloc, event);
    self.last_taken = null;
    if (self.pending.items.len != 0) {
        const event = self.pending.orderedRemove(0);
        const event_bytes = pendingEventBytes(event);
        if (event_bytes != 0) self.pending_bytes -= event_bytes;
        self.space.set(self.io);
        if (self.pending.items.len == 0) self.notified = false;
        switch (event) {
            .batch => |bytes| {
                self.last_taken = .{ .batch = bytes };
                return .{ .batch = bytes };
            },
            .terminal_open => {
                return .terminal_open;
            },
            .terminal_effect => |effect| {
                self.last_taken = event;
                return .{ .terminal_effect = effect };
            },
            .terminal_reply => |reply| {
                self.last_taken = .{ .terminal_reply = reply };
                return .{ .terminal_reply = .{
                    .id = reply.id,
                    .bytes = reply.bytes,
                } };
            },
            .terminal_control => |control| {
                self.last_taken = .{ .terminal_control = control };
                return .{ .terminal_control = .{
                    .id = control.id,
                    .bytes = control.bytes,
                } };
            },
            .terminal_resize => |resize| return .{ .terminal_resize = .{
                .id = resize.id,
                .cols = resize.cols,
                .rows = resize.rows,
                .x = resize.x,
                .y = resize.y,
            } },
            .terminal_snapshot => |id| return .{ .terminal_snapshot = id },
            .terminal_fence => |id| return .{ .terminal_fence = id },
            .terminal_close => |close| {
                self.last_taken = .{ .terminal_close = close };
                return .{ .terminal_close = .{
                    .id = close.id,
                    .reason = close.reason,
                } };
            },
            .terminal_redraw => return .terminal_redraw,
            .terminal_wire => |wire| {
                self.last_taken = .{ .terminal_wire = wire };
                return .{ .terminal_wire = wire };
            },
        }
    }
    self.notified = false;
    if (self.completion) |completion| {
        self.completion = null;
        return .{ .completed = completion };
    }
    if (self.pipe_ended and !self.closed) {
        self.closed = true;
        self.space.set(self.io);
        return .ended;
    }
    return .idle;
}

/// Main thread only. A callback can close its terminal or run a nested process filter.
pub fn drain(self: *Self, env: emacs.Env, callback: emacs.Value, pipe_ended: bool) !void {
    self.pipe_ended = self.pipe_ended or pipe_ended;
    if (self.draining) return;
    self.refcount.retain();
    defer self.refcount.release();
    self.draining = true;
    defer self.draining = false;

    while (true) {
        switch (self.take()) {
            .batch => |bytes| {
                _ = env.funcall(callback, &env.makeValues(.{ emacs.sym.@":batch", bytes }));
                try env.checkNonLocalExit();
            },
            .terminal_open => {
                _ = env.funcall(callback, &env.makeValues(.{emacs.sym.@":terminal-open"}));
                try env.checkNonLocalExit();
            },
            .terminal_effect => |effect| try effect.dispatch(env, callback),
            .terminal_reply => |reply| {
                const bytes = env.makeUnibyteString(reply.bytes);
                _ = env.funcall(callback, &env.makeValues(.{
                    emacs.sym.@":terminal-reply",
                    reply.id,
                    bytes,
                }));
                try env.checkNonLocalExit();
            },
            .terminal_control => |control| {
                const bytes = env.makeUnibyteString(control.bytes);
                _ = env.funcall(callback, &env.makeValues(.{
                    emacs.sym.@":terminal-control",
                    control.id,
                    bytes,
                }));
                try env.checkNonLocalExit();
            },
            .terminal_resize => |resize| {
                _ = env.funcall(callback, &env.makeValues(.{
                    emacs.sym.@":terminal-resize",
                    resize.id,
                    resize.cols,
                    resize.rows,
                    resize.x,
                    resize.y,
                }));
                try env.checkNonLocalExit();
            },
            .terminal_snapshot => |id| {
                _ = env.funcall(callback, &env.makeValues(.{
                    emacs.sym.@":terminal-snapshot",
                    id,
                }));
                try env.checkNonLocalExit();
            },
            .terminal_fence => |id| {
                _ = env.funcall(callback, &env.makeValues(.{
                    emacs.sym.@":terminal-fence",
                    id,
                }));
                try env.checkNonLocalExit();
            },
            .terminal_close => |close| {
                const reason = env.makeUnibyteString(close.reason);
                _ = env.funcall(callback, &env.makeValues(.{
                    emacs.sym.@":terminal-close",
                    close.id,
                    reason,
                }));
                try env.checkNonLocalExit();
            },
            .terminal_redraw => {
                _ = env.funcall(callback, &env.makeValues(.{emacs.sym.@":terminal-redraw"}));
                try env.checkNonLocalExit();
            },
            .terminal_wire => |wire| {
                const bytes = env.makeUnibyteString(wire);
                _ = env.funcall(callback, &env.makeValues(.{
                    emacs.sym.@":terminal-wire",
                    bytes,
                }));
                try env.checkNonLocalExit();
            },
            .completed => |completion| {
                const args = switch (completion) {
                    .pty => |exit| env.makeValues(.{ emacs.sym.@":pty-exit", exit.pid, exit.status }),
                    .stream => |done| env.makeValues(.{
                        emacs.sym.@":stream-done",
                        done.offset,
                        if (done.len == 0) env.nil() else env.makeString(done.reason[0..done.len]),
                    }),
                };
                _ = env.funcall(callback, &args);
                return env.checkNonLocalExit();
            },
            .ended => {
                _ = env.funcall(callback, &.{emacs.sym.@":ended"});
                return env.checkNonLocalExit();
            },
            .idle => return,
        }
    }
}

test "native wakeups coalesce and completion follows all batches" {
    const Writer = struct {
        wakes: usize = 0,
        fn write(self: *@This(), bytes: []const u8) !void {
            try std.testing.expectEqualStrings("!", bytes);
            self.wakes += 1;
        }
    };
    const events = try create(std.testing.allocator, std.testing.io);
    defer events.refcount.release();
    var writer: Writer = .{};

    try events.publish(&writer, "first");
    try events.publish(&writer, "second");
    try std.testing.expectEqual(@as(usize, 1), writer.wakes);
    try std.testing.expectEqualStrings("firstsecond", events.take().batch);
    try events.publish(&writer, "last");
    events.finishStream(&writer, 73, "");
    events.pipe_ended = true;
    try std.testing.expectEqual(@as(usize, 2), writer.wakes);
    try std.testing.expectEqualStrings("last", events.take().batch);
    try std.testing.expectEqual(@as(u64, 73), events.take().completed.stream.offset);
    try std.testing.expectEqual(Delivery.idle, events.take());
}

test "native wake rearms after the consumer catches up" {
    const Writer = struct {
        wakes: usize = 0,
        fn write(self: *@This(), _: []const u8) !void {
            self.wakes += 1;
        }
    };
    const events = try create(std.testing.allocator, std.testing.io);
    defer events.refcount.release();
    var writer: Writer = .{};
    try events.publish(&writer, "first");
    try std.testing.expectEqualStrings("first", events.take().batch);
    try std.testing.expectEqual(Delivery.idle, events.take());
    events.cancelPublish();
    try std.testing.expectError(error.NativeEventQueueClosed, events.publish(&writer, "unaccepted"));
    events.finishPty(&writer, 91, 23);
    try std.testing.expectEqual(@as(usize, 2), writer.wakes);
    try std.testing.expectEqual(@as(u32, 23), events.take().completed.pty.status);
}

test "failed native wake does not discard an accepted batch" {
    const Writer = struct {
        fn write(_: *@This(), _: []const u8) !void {
            return error.BrokenPipe;
        }
    };
    const events = try create(std.testing.allocator, std.testing.io);
    defer events.refcount.release();
    var writer: Writer = .{};
    try std.testing.expectError(error.NativeEventWakeFailed, events.publish(&writer, "last"));
    events.finishPty(&writer, 91, 23);
    events.pipe_ended = true;
    try std.testing.expectEqualStrings("last", events.take().batch);
    try std.testing.expectEqual(@as(u32, 23), events.take().completed.pty.status);
}

test "typed terminal events preserve mixed legacy and typed ordering" {
    const Writer = struct {
        wakes: usize = 0,
        fn write(self: *@This(), bytes: []const u8) !void {
            try std.testing.expectEqualStrings("!", bytes);
            self.wakes += 1;
        }
    };
    const events = try create(std.testing.allocator, std.testing.io);
    defer events.refcount.release();
    var writer: Writer = .{};

    try events.publish(&writer, "legacy-before");
    try events.publishTerminalOpen(&writer);
    try events.publishTerminalReply(&writer, 42, "reply");
    try events.publishTerminalControl(&writer, 43, "control");
    try events.publishTerminalResize(&writer, 44, 120, 40, 1920, 640);
    try events.publishTerminalSnapshot(&writer, 45);
    try events.publishTerminalFence(&writer, 46);
    try events.publishTerminalClose(&writer, 47, "closed");
    try events.publishTerminalRedraw(&writer);
    try events.publishTerminalWire(&writer, "\x00\xffwire");
    try events.publish(&writer, "legacy-after");
    try std.testing.expectEqual(@as(usize, 1), writer.wakes);

    switch (events.take()) {
        .batch => |bytes| try std.testing.expectEqualStrings("legacy-before", bytes),
        else => return error.ExpectedLegacyBatch,
    }
    try std.testing.expectEqual(Delivery.terminal_open, events.take());
    switch (events.take()) {
        .terminal_reply => |reply| {
            try std.testing.expectEqual(@as(?u64, 42), reply.id);
            try std.testing.expectEqualStrings("reply", reply.bytes);
        },
        else => return error.ExpectedTerminalReply,
    }
    switch (events.take()) {
        .terminal_control => |control| {
            try std.testing.expectEqual(@as(u64, 43), control.id);
            try std.testing.expectEqualStrings("control", control.bytes);
        },
        else => return error.ExpectedTerminalControl,
    }
    switch (events.take()) {
        .terminal_resize => |resize| {
            try std.testing.expectEqual(@as(u64, 44), resize.id);
            try std.testing.expectEqual(@as(u16, 120), resize.cols);
            try std.testing.expectEqual(@as(u16, 40), resize.rows);
            try std.testing.expectEqual(@as(u32, 1920), resize.x);
            try std.testing.expectEqual(@as(u32, 640), resize.y);
        },
        else => return error.ExpectedTerminalResize,
    }
    switch (events.take()) {
        .terminal_snapshot => |id| try std.testing.expectEqual(@as(u64, 45), id),
        else => return error.ExpectedTerminalSnapshot,
    }
    switch (events.take()) {
        .terminal_fence => |id| try std.testing.expectEqual(@as(u64, 46), id),
        else => return error.ExpectedTerminalFence,
    }
    switch (events.take()) {
        .terminal_close => |close| {
            try std.testing.expectEqual(@as(?u64, 47), close.id);
            try std.testing.expectEqualStrings("closed", close.reason);
        },
        else => return error.ExpectedTerminalClose,
    }
    try std.testing.expectEqual(Delivery.terminal_redraw, events.take());
    switch (events.take()) {
        .terminal_wire => |wire| try std.testing.expectEqualStrings("\x00\xffwire", wire),
        else => return error.ExpectedTerminalWire,
    }
    switch (events.take()) {
        .batch => |bytes| try std.testing.expectEqualStrings("legacy-after", bytes),
        else => return error.ExpectedTrailingLegacyBatch,
    }
    try std.testing.expectEqual(Delivery.idle, events.take());

    try events.publish(&writer, "after-catchup");
    try std.testing.expectEqual(@as(usize, 2), writer.wakes);
    try std.testing.expectEqualStrings("after-catchup", events.take().batch);
}

test "typed terminal backpressure rearms after take" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const events = try create(std.testing.allocator, threaded.io());
    defer events.refcount.release();
    events.pending_limit = 4;

    const Writer = struct {
        wakes: std.atomic.Value(usize) = .init(0),
        fn write(self: *@This(), bytes: []const u8) !void {
            try std.testing.expectEqualStrings("!", bytes);
            _ = self.wakes.fetchAdd(1, .monotonic);
        }
    };
    var writer: Writer = .{};
    try events.publishTerminalWire(&writer, "1234");
    try std.testing.expectEqual(@as(usize, 1), writer.wakes.load(.monotonic));

    var started: std.Io.Event = .unset;
    var published: std.Io.Event = .unset;
    var succeeded: std.atomic.Value(bool) = .init(false);
    const Publisher = struct {
        fn run(
            queue: *Self,
            io: std.Io,
            event_writer: *Writer,
            started_event: *std.Io.Event,
            done: *std.Io.Event,
            succeeded_result: *std.atomic.Value(bool),
        ) void {
            started_event.set(io);
            queue.publishTerminalReply(event_writer, 7, "x") catch |err| {
                std.log.debug("test terminal event publish failed: {s}", .{@errorName(err)});
                done.set(io);
                return;
            };
            succeeded_result.store(true, .release);
            done.set(io);
        }
    };
    const thread = try std.Thread.spawn(.{}, Publisher.run, .{
        events,
        threaded.io(),
        &writer,
        &started,
        &published,
        &succeeded,
    });

    try started.wait(threaded.io());
    try events.backpressure_waiting.waitTimeout(
        threaded.io(),
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromMilliseconds(1000),
        } },
    );
    switch (events.take()) {
        .terminal_wire => |wire| try std.testing.expectEqualStrings("1234", wire),
        else => return error.ExpectedTerminalWire,
    }
    try published.waitTimeout(
        threaded.io(),
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromMilliseconds(1000),
        } },
    );
    thread.join();
    try std.testing.expect(succeeded.load(.acquire));
    switch (events.take()) {
        .terminal_reply => |reply| {
            try std.testing.expectEqual(@as(?u64, 7), reply.id);
            try std.testing.expectEqualStrings("x", reply.bytes);
        },
        else => return error.ExpectedBackpressureTerminalReply,
    }
    try std.testing.expectEqual(@as(usize, 2), writer.wakes.load(.monotonic));
    events.stop();
}

test "failed typed wake does not discard the terminal wire" {
    const Writer = struct {
        fn write(_: *@This(), _: []const u8) !void {
            return error.BrokenPipe;
        }
    };
    const events = try create(std.testing.allocator, std.testing.io);
    defer events.refcount.release();
    var writer: Writer = .{};

    try std.testing.expectError(
        error.NativeEventWakeFailed,
        events.publishTerminalWire(&writer, "\x01\x02"),
    );
    switch (events.take()) {
        .terminal_wire => |wire| try std.testing.expectEqualStrings("\x01\x02", wire),
        else => return error.ExpectedTerminalWire,
    }
}
