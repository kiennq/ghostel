//! Native terminal producers publish complete event batches. The pipe only wakes Emacs.
const std = @import("std");
const emacs = @import("emacs");
const RefCount = @import("RefCount.zig").RefCount;

const Self = @This();
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.NativeEvents);
const max_pending = 32 * 1024 * 1024;
const max_reason = 512;

const Completion = union(enum) {
    pty: struct { pid: i64, status: u32 },
    stream: struct { offset: u64, reason: [max_reason]u8, len: usize },
};

const Delivery = union(enum) {
    batch: []const u8,
    completed: Completion,
    ended,
    idle,
};

alloc: Allocator,
io: std.Io,
refcount: RefCount(Self) = .init(1),
mutex: std.Io.Mutex = .init,
space: std.Io.Event = .unset,
pending: std.ArrayList(u8) = .empty,
completion: ?Completion = null,
notified: bool = false,
closed: bool = false,
producer_cancelled: bool = false,
batch: std.ArrayList(u8) = .empty,
draining: bool = false,
pipe_ended: bool = false,

pub fn create(alloc: Allocator, io: std.Io) !*Self {
    const self = try alloc.create(Self);
    self.* = .{ .alloc = alloc, .io = io };
    return self;
}

pub fn destroy(self: *Self) void {
    self.pending.deinit(self.alloc);
    self.batch.deinit(self.alloc);
    self.alloc.destroy(self);
}

pub fn stop(self: *Self) void {
    self.mutex.lockUncancelable(self.io);
    self.closed = true;
    self.pending.clearRetainingCapacity();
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
            try self.space.wait(self.io);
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
    if (self.pending.items.len != 0 and bytes.len > max_pending -| self.pending.items.len)
        return null;
    try self.pending.appendSlice(self.alloc, bytes);
    const wake = !self.notified;
    self.notified = true;
    return wake;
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
    if (self.pending.items.len != 0) {
        self.batch.clearRetainingCapacity();
        std.mem.swap(std.ArrayList(u8), &self.batch, &self.pending);
        self.space.set(self.io);
        return .{ .batch = self.batch.items };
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
    try std.testing.expectEqual(@as(usize, 1), writer.wakes);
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
