const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const gt = @import("ghostty-vt");

const backend_types = @import("backend_types.zig");
const emacs = @import("emacs");
const loader = @import("dyn_loader_abi");
const GhostelHandler = @import("handler.zig").GhostelHandler;
const GhostelTerm = @import("GhostelTerm.zig");
const NativeEvents = @import("NativeEvents.zig");
const NativeHandoff = @import("NativeHandoff.zig");
const RingQueue = @import("RingQueue.zig").RingQueue;

const Backend = switch (builtin.os.tag) {
    .windows => @import("ConPtyProcess.zig"),
    else => @import("PosixPtyProcess.zig"),
};
pub const EventWriter = Backend.EventWriter;
pub const ChildProcess = Backend.ChildProcess;

const Self = @This();

const log = std.log.scoped(.NativeProcessHandler);

pub const ChannelFd = EventWriter.Fd;
pub const ProcessParams = backend_types.ProcessParams;

const CommandQueueUsableCapacity = 16 * 1024;
const CommandQueueReservedStopSlots = 1;
const CommandQueueCapacity = CommandQueueUsableCapacity + CommandQueueReservedStopSlots + 1;

const EventMutex = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *@This()) void {
        while (self.locked.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn tryLock(self: *@This()) bool {
        return !self.locked.swap(true, .acquire);
    }

    fn unlock(self: *@This()) void {
        self.locked.store(false, .release);
    }
};

const HandoffPhase = enum(u8) {
    dormant,
    prepared,
    committed,
    discarded,
};

const HandoffRestorePhase = enum(u8) {
    dormant,
    committed,
};

pub const HandoffCommitResult = enum {
    committed,
    retry,
    unavailable,
};

const WritePolicy = enum {
    wait,
    drop_if_blocked,

    fn cancellation(self: WritePolicy, context: *const anyopaque) ?backend_types.CancellationToken {
        return switch (self) {
            .wait => null,
            .drop_if_blocked => .{
                .context = context,
                .check_fn = rejectTerminalReplyWait,
                .poll_interval = .fromMilliseconds(0),
            },
        };
    }
};

const QueuedWrite = struct {
    data: []u8,
    policy: WritePolicy,
};

const Command = union(enum) {
    write: QueuedWrite,
    resize: backend_types.WinSize,
    stop,

    fn deinit(self: Command, alloc: Allocator) void {
        switch (self) {
            .write => |write| alloc.free(write.data),
            .resize, .stop => {},
        }
    }

    fn isStop(self: Command) bool {
        return switch (self) {
            .write, .resize => false,
            .stop => true,
        };
    }
};

alloc: Allocator,
io: std.Io,
backend: Backend,
/// Independent master descriptor for foreground queries; the backend remains reader-owned.
foreground_handle: ?Backend.ForegroundHandle = null,
/// Foreground queries try-lock so retirement never makes Emacs wait.
foreground_mutex: std.Io.Mutex = .init,
commands: RingQueue(Command, CommandQueueCapacity) = .{},
event_writer: EventWriter,
replica_name: [:0]u8,
child_pid: i64,
// Buffer event notifications so large terminal updates can be reported with
// few writes to Emacs.
event_buf: std.ArrayList(u8) = .empty,
event_mutex: EventMutex = .{},
events: *NativeEvents = undefined,

owner: *GhostelTerm,
stream: gt.Stream(GhostelHandler(*Self)),
attached: std.atomic.Value(bool) = .init(false),
handoff_phase: std.atomic.Value(HandoffPhase) = .init(.dormant),
handoff_inflight: std.atomic.Value(bool) = .init(false),
handoff_restore_phase: std.atomic.Value(HandoffRestorePhase) = .init(.dormant),
handoff_gate: NativeHandoff.Gate = .{},
parser_target: ?loader.NativeTarget = null,

quit: std.atomic.Value(bool) = .init(false),
detached: std.atomic.Value(bool) = .init(false),
refresh_enabled: std.atomic.Value(bool) = .init(true),
finish_drain_on_exit: bool = true,
thread: std.Thread,

const LockedStream = struct {
    process: *Self,
    drained: bool = false,

    pub fn nextSlice(self: *LockedStream, data: []const u8) !void {
        if (!self.process.attached.load(.acquire)) return;

        while (true) {
            try self.process.owner.lock();
            if (!self.process.attached.load(.acquire)) {
                self.process.owner.unlock();
                return;
            }

            const phase = self.process.handoff_phase.load(.acquire);
            switch (phase) {
                .committed => {
                    const target = self.process.parser_target orelse {
                        self.process.owner.unlock();
                        return error.NativeHandoffTargetUnavailable;
                    };

                    self.process.handoff_inflight.store(true, .release);
                    self.process.owner.unlock();
                    defer self.process.handoff_inflight.store(false, .release);

                    var sink = NativeHandoff.CallbackSink{
                        .effect_context = @ptrCast(self.process),
                        .effect = &nativeEffectCallback,
                        .reply_context = @ptrCast(self.process),
                        .reply = &nativeReplyCallback,
                    };
                    const payload = NativeHandoff.RawPayload{
                        .data = @ptrCast(data.ptr),
                        .len = data.len,
                        .callbacks = &sink,
                    };
                    if (data.len > 0 and !NativeHandoff.invoke(&target, &payload))
                        return error.NativeParserInvokeFailed;
                    self.drained = true;
                    return;
                },
                .dormant => {
                    self.process.parseDirectLocked(data, &self.drained);
                    self.process.owner.unlock();
                    return;
                },
                .prepared => {
                    self.process.owner.unlock();
                    self.process.handoff_gate.waitUncancelable(self.process.io);
                    continue;
                },
                .discarded => {
                    self.process.owner.unlock();
                    return;
                },
            }
        }
    }
};

fn nativeEffectCallback(
    context: *anyopaque,
    data: *const u8,
    len: usize,
) callconv(.c) bool {
    const process: *Self = @ptrCast(@alignCast(context));
    if (len == 0) return true;

    process.event_mutex.lock();
    defer process.event_mutex.unlock();

    const bytes = @as([*]const u8, @ptrCast(data))[0..len];
    const start = process.event_buf.items.len;
    process.event_buf.appendSlice(process.alloc, bytes) catch |err| {
        process.event_buf.shrinkRetainingCapacity(start);
        log.err("ghostel: failed to queue native terminal effect: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

fn nativeReplyCallback(
    context: *anyopaque,
    data: *const u8,
    len: usize,
) callconv(.c) bool {
    const process: *Self = @ptrCast(@alignCast(context));
    if (len == 0) return true;

    const owned = process.alloc.dupe(
        u8,
        @as([*]const u8, @ptrCast(data))[0..len],
    ) catch |err| {
        log.err("ghostel: failed to allocate native terminal reply: {s}", .{@errorName(err)});
        return false;
    };
    process.enqueue(.{ .write = .{ .data = owned, .policy = .drop_if_blocked } }) catch |err| {
        process.alloc.free(owned);
        if (err != error.ProcessExited) {
            log.err("ghostel: failed to queue native terminal reply: {s}", .{@errorName(err)});
        }
        return false;
    };
    return true;
}

/// Return the child with a reference owned by the caller.
pub fn init(
    self: *Self,
    alloc: Allocator,
    io: std.Io,
    size: backend_types.WinSize,
    params: ProcessParams,
    owner: *GhostelTerm,
    event_fd: ChannelFd,
) !*ChildProcess {
    var event_writer = try EventWriter.init(event_fd);
    errdefer event_writer.close();

    const events = try NativeEvents.create(alloc, io);
    errdefer events.refcount.release();

    var backend = try Backend.init(alloc, io, size, params);
    const child = backend.childHandle();
    errdefer {
        // Failed setup must not leave an unreachable child running.
        child.terminate() catch |err| log.err("Failed to terminate uninitialized native child: {any}", .{err});
        _ = backend.deinitAndWait();
    }
    child.refcount.retain();
    errdefer child.refcount.release();

    const foreground_handle = backend.duplicateForegroundHandle();
    errdefer Backend.closeForegroundHandle(foreground_handle);

    var stream: @TypeOf(self.stream) = .init(.{ .allocator = alloc, .handler = .init(alloc, owner, self) });
    errdefer stream.deinit();

    const replica_name = try alloc.dupeSentinel(u8, backend.replicaName(), 0);
    errdefer alloc.free(replica_name);
    const child_pid = child.pidValue();

    self.* = .{
        .alloc = alloc,
        .io = io,
        .backend = backend,
        .foreground_handle = foreground_handle,
        .event_writer = event_writer,
        .events = events,
        .replica_name = replica_name,
        .child_pid = child_pid,
        .owner = owner,
        .stream = stream,
        .attached = .init(true),
        .refresh_enabled = .init(owner.refresh_enabled),
        .thread = undefined,
    };
    owner.refcount.retain();
    errdefer owner.refcount.release();
    if (builtin.mode == .debug) emacs.nativeReaderStarted();
    errdefer if (builtin.mode == .debug) emacs.nativeReaderStopped();
    self.thread = try std.Thread.spawn(.{}, Self.run, .{self});
    return child;
}

pub fn ptyWrite(self: *Self, _: emacs.Env, data: []const u8) !void {
    if (data.len == 0) return;

    const owned = try self.alloc.dupe(u8, data);
    errdefer self.alloc.free(owned);
    self.enqueue(.{ .write = .{ .data = owned, .policy = .wait } }) catch |err| switch (err) {
        error.ProcessExited => {
            self.alloc.free(owned);
            return;
        },
        else => return err,
    };
}

pub fn ptyWriteFromTerminal(self: *Self, data: []const u8) void {
    if (data.len == 0) return;

    const owned = self.alloc.dupe(u8, data) catch |err| {
        log.err("ghostel: Failed to allocate terminal reply: {any}", .{err});
        return;
    };
    self.enqueue(.{ .write = .{ .data = owned, .policy = .drop_if_blocked } }) catch |err| {
        self.alloc.free(owned);
        if (err != error.ProcessExited) {
            log.err("ghostel: Failed to queue terminal reply: {any}", .{err});
        }
    };
}

fn rejectTerminalReplyWait(_: *const anyopaque) !void {
    return error.TerminalReplyWouldBlock;
}

pub fn resizePty(self: *Self, size: backend_types.WinSize) !void {
    self.enqueue(.{ .resize = size }) catch |err| switch (err) {
        error.ProcessExited => return,
        else => return err,
    };
}

fn enqueue(self: *Self, command: Command) !void {
    switch (command) {
        .stop => {
            if (self.quit.load(.acquire)) return error.ProcessExited;
            if (!self.commands.push(command)) return error.CommandQueueFull;
            self.backend.requestStop(self.thread);
        },
        else => {
            if (self.detached.load(.acquire) or self.quit.load(.acquire)) {
                return error.ProcessExited;
            }
            if (!self.commands.pushReserved(command, CommandQueueReservedStopSlots)) {
                return error.CommandQueueFull;
            }
            self.backend.wakeCommands();
        },
    }
}

pub fn foregroundPgid(self: *Self) !?i32 {
    if (!self.foreground_mutex.tryLock()) return null;
    defer self.foreground_mutex.unlock(self.io);

    if (self.quit.load(.acquire) or self.detached.load(.acquire)) return null;
    return Backend.foregroundPgidForHandle(self.foreground_handle);
}

pub fn handoffPrepared(self: *Self) bool {
    return self.handoff_phase.load(.acquire) == .prepared;
}

pub fn beginHandoff(self: *Self) !void {
    if (!self.owner.mutex.tryLock()) return error.TerminalBusy;

    if (!self.attached.load(.acquire) or !self.isRunning()) {
        self.owner.unlock();
        return error.ProcessExited;
    }
    switch (self.handoff_phase.load(.acquire)) {
        .dormant => self.handoff_restore_phase.store(.dormant, .release),
        .committed => {
            if (self.parser_target == null) {
                self.owner.unlock();
                return error.NativeHandoffTargetUnavailable;
            }
            self.handoff_restore_phase.store(.committed, .release);
        },
        else => {
            self.owner.unlock();
            return error.HandoffUnavailable;
        },
    }
    if (self.handoff_inflight.load(.acquire)) {
        self.owner.unlock();
        return error.HandoffInFlight;
    }

    self.handoff_phase.store(.prepared, .release);
    self.handoff_gate.pause(self.io);
    self.owner.unlock();
    self.backend.wakeCommands();
}

pub fn commitHandoff(self: *Self, target: *const loader.NativeTarget) HandoffCommitResult {
    if (!self.owner.mutex.tryLock()) return .retry;

    if (!self.attached.load(.acquire) or !self.isRunning()) {
        self.owner.unlock();
        return .unavailable;
    }
    if (self.handoff_phase.load(.acquire) != .prepared) {
        self.owner.unlock();
        return .unavailable;
    }
    if (self.handoff_inflight.load(.acquire)) {
        self.owner.unlock();
        return .retry;
    }

    target.retain(target.context);
    const previous = self.parser_target;
    self.parser_target = target.*;
    self.handoff_phase.store(.committed, .release);
    self.handoff_restore_phase.store(.committed, .release);
    self.owner.unlock();
    self.handoff_gate.release(self.io);
    if (previous) |old| old.release(old.context);
    self.backend.wakeCommands();
    return .committed;
}

pub fn cancelHandoff(self: *Self) bool {
    const phase = self.handoff_phase.load(.acquire);
    if (phase == .prepared) {
        const restore = self.handoff_restore_phase.load(.acquire);
        _ = self.handoff_phase.cmpxchgStrong(
            phase,
            switch (restore) {
                .dormant => .dormant,
                .committed => .committed,
            },
            .acq_rel,
            .acquire,
        );
    }

    self.handoff_gate.release(self.io);
    self.backend.wakeCommands();
    return true;
}

fn parseDirectLocked(self: *Self, data: []const u8, drained: *bool) void {
    self.stream.nextSlice(data);
    self.stream.handler.flushControlMode();
    drained.* = true;
}

fn prepareHandoffForFinalDrain(self: *Self) bool {
    self.owner.mutex.lockUncancelable(self.io);
    switch (self.handoff_phase.load(.acquire)) {
        .prepared => self.handoff_phase.store(
            switch (self.handoff_restore_phase.load(.acquire)) {
                .dormant => .dormant,
                .committed => .committed,
            },
            .release,
        ),
        else => {},
    }
    self.handoff_gate.release(self.io);
    const has_pending_events = self.hasPendingEvents();
    self.owner.unlock();
    return has_pending_events;
}

// Buffer semantic callbacks until the PTY drain completes. If allocation
// fails, `effect` rolls back only the incomplete callback.
pub fn effect(self: *Self, comptime func: []const u8, args: anytype) void {
    self.event_mutex.lock();
    defer self.event_mutex.unlock();

    const event_len = self.event_buf.items.len;
    self.effectFallibleLocked(func, args) catch |err| {
        self.event_buf.shrinkRetainingCapacity(event_len);
        log.err("ghostel: Failed to write to event pipe: {s}", .{@errorName(err)});
    };
}

pub fn replicaName(self: *Self) [*:0]const u8 {
    return self.replica_name.ptr;
}

fn effectFallibleLocked(self: *Self, comptime func: []const u8, args: anytype) !void {
    try self.writeEventLocked("(");
    try self.writeEventLocked(func);
    inline for (@typeInfo(@TypeOf(args)).@"struct".field_names) |field_name| {
        try self.writeEventLocked(" ");
        try self.writeEventLispValueLocked(@field(args, field_name));
    }
    try self.writeEventLocked(")");
}

fn writeEventLispValueLocked(self: *Self, val: anytype) !void {
    const T = @TypeOf(val);
    const ty = @typeInfo(T);
    switch (ty) {
        .pointer => try self.writeEventLispStringLocked(val),
        .optional => if (val) |v| try self.writeEventLispValueLocked(v) else try self.writeEventLocked("nil"),
        .int => try self.writeEventLispNumberLocked(val),
        else => @compileError(std.fmt.comptimePrint("Non-supported type: {}", .{T})),
    }
}

fn writeEventLispNumberLocked(self: *Self, val: anytype) !void {
    var buf: [1024]u8 = undefined;
    const str = try std.mem.printSentinel(&buf, "{}", .{val}, 0);
    try self.writeEventLocked(str);
}

fn writeEventLispStringLocked(self: *Self, str: []const u8) !void {
    try self.writeEventLocked("\"");
    for (str) |ch| {
        switch (ch) {
            '\\' => try self.writeEventLocked("\\\\"),
            '\n' => try self.writeEventLocked("\\n"),
            '"' => try self.writeEventLocked("\\\""),
            else => try self.writeEventLocked(&[_]u8{ch}),
        }
    }
    try self.writeEventLocked("\"");
}

fn run(self: *Self) void {
    self.event_writer.onThreadEnter();
    defer EventWriter.onThreadExit();

    self.loop() catch |err| {
        log.warn("ghostel: error in read loop: {any}", .{err});
    };
    self.quit.store(true, .release);
    self.discardCommands();
    // Drop the duplicate before the reaper closes its master; otherwise it
    // would suppress the PTY hangup that can let the child exit.
    self.retireForegroundHandle();

    if (self.finish_drain_on_exit) {
        const handoff_drained = if (self.attached.load(.acquire))
            self.prepareHandoffForFinalDrain()
        else
            false;
        var final_stream = LockedStream{ .process = self };
        self.backend.finishDrain(&final_stream) catch |err| {
            log.warn("ghostel: error finishing read loop: {any}", .{err});
        };
        if (self.attached.load(.acquire) and
            (final_stream.drained or handoff_drained or self.hasPendingEvents()))
        {
            self.notifyVtUpdate() catch |err| {
                log.warn("ghostel: error notifying final terminal update: {any}", .{err});
            };
        }
    }

    // The parser stream is reader-owned. Destroy it only after the final
    // callback, then release the terminal before child reaping can block.
    self.owner.mutex.lockUncancelable(self.io);
    const old_target = self.parser_target;
    self.parser_target = null;
    self.handoff_phase.store(.discarded, .release);
    self.handoff_gate.release(self.io);
    self.stream.deinit();
    self.owner.unlock();
    if (old_target) |target| target.release(target.context);
    self.owner.refcount.release();
    if (builtin.mode == .debug) emacs.nativeReaderStopped();

    const backend = self.backend.takeForReaper();
    self.events.refcount.retain();

    // Let detached cleanup join the reader without waiting for child exit;
    // the detached reaper owns the child wait and native completion status.
    const reaper_thread = std.Thread.spawn(
        .{ .stack_size = 1024 * 1024 },
        reapChild,
        .{ backend, self.event_writer, self.events },
    ) catch |err| {
        log.err(
            "ghostel: failed to spawn reaper thread; reaping inline: {any}",
            .{err},
        );
        reapChild(backend, self.event_writer, self.events);
        return;
    };
    reaper_thread.detach();
}

fn loop(self: *Self) !void {
    while (try self.loopOnce()) {}
}

fn loopOnce(self: *Self) !bool {
    if (self.quit.load(.acquire)) {
        self.discardCommands();
        return false;
    }
    if (!try self.processCommands(&self.backend)) return false;
    if (self.quit.load(.acquire)) {
        self.discardCommands();
        return false;
    }

    var stream = LockedStream{ .process = self };
    const result = try self.backend.drain(&stream);
    if (stream.drained or self.hasPendingEvents()) try self.notifyVtUpdate();

    return switch (result) {
        .output, .command => true,
        .finished => blk: {
            self.quit.store(true, .release);
            self.discardCommands();
            break :blk false;
        },
        .stopped => blk: {
            self.finish_drain_on_exit = false;
            self.quit.store(true, .release);
            self.discardCommands();
            break :blk false;
        },
    };
}

fn processCommands(self: *Self, backend: *Backend) !bool {
    while (self.commands.pop()) |command| {
        switch (command) {
            .write => |write| {
                defer self.alloc.free(write.data);

                var offset: usize = 0;
                while (offset < write.data.len) {
                    const write_result = backend.write(
                        write.data[offset..],
                        write.policy.cancellation(self),
                    ) catch |err| {
                        if (err == error.TerminalReplyWouldBlock) break;
                        if (err == error.ProcessExited) {
                            self.quit.store(true, .release);
                            self.discardCommands();
                            return false;
                        }
                        log.warn("ghostel: dropping queued native input after write failed: {any}", .{err});
                        break;
                    };
                    switch (write_result) {
                        .written => |n| offset += n,
                        .interrupted => {
                            if (!self.processPendingStop()) return false;
                        },
                    }
                }
            },
            .resize => |size| {
                backend.resize(size) catch |err| {
                    log.warn("ghostel: dropping queued resize after resize failed: {any}", .{err});
                };
            },
            .stop => {
                self.finish_drain_on_exit = false;
                self.quit.store(true, .release);
                self.discardCommands();
                return false;
            },
        }
    }

    return true;
}

fn processPendingStop(self: *Self) bool {
    while (self.commands.pop()) |command| {
        if (command.isStop()) {
            self.finish_drain_on_exit = false;
            self.quit.store(true, .release);
            self.discardCommands();
            return false;
        }
        command.deinit(self.alloc);
    }
    return true;
}

fn discardCommands(self: *Self) void {
    while (self.commands.pop()) |command| command.deinit(self.alloc);
}

fn notifyVtUpdate(self: *Self) !void {
    try self.notifyVtUpdateWithWriter(&self.event_writer);
}

fn notifyVtUpdateWithWriter(self: *Self, writer: anytype) !void {
    self.event_mutex.lock();
    if (self.event_buf.items.len == 0) {
        if (!self.refresh_enabled.load(.acquire)) {
            self.event_mutex.unlock();
            return;
        }
        self.event_buf.appendSlice(self.alloc, "()") catch |err| {
            self.event_mutex.unlock();
            return err;
        };
    }
    self.event_mutex.unlock();
    try self.flushEventsWithWriter(writer);
}

fn writeEvent(self: *Self, data: []const u8) !void {
    self.event_mutex.lock();
    defer self.event_mutex.unlock();
    try self.writeEventLocked(data);
}

fn writeEventLocked(self: *Self, data: []const u8) !void {
    try self.event_buf.appendSlice(self.alloc, data);
}

fn flushEventsWithWriter(self: *Self, writer: anytype) !void {
    self.event_mutex.lock();
    const len = self.event_buf.items.len;
    if (len == 0) {
        self.event_mutex.unlock();
        return;
    }
    const batch = self.event_buf.items;
    self.event_mutex.unlock();

    const write_result = self.events.publish(writer, batch);

    self.event_mutex.lock();
    defer self.event_mutex.unlock();
    // A failed wake does not undo a batch already queued natively.
    if (if (write_result) |_| true else |err| err == error.NativeEventWakeFailed) {
        if (self.event_buf.items.len < len) {
            return error.EventBufferChanged;
        }

        const remaining = self.event_buf.items.len - len;
        std.mem.copyForwards(
            u8,
            self.event_buf.items[0..remaining],
            self.event_buf.items[len..],
        );
        self.event_buf.shrinkRetainingCapacity(remaining);
    }
    return write_result;
}

fn hasPendingEvents(self: *Self) bool {
    self.event_mutex.lock();
    defer self.event_mutex.unlock();
    return self.event_buf.items.len > 0;
}

fn reapChild(
    backend: Backend.Reaper,
    event_writer: EventWriter,
    events: *NativeEvents,
) void {
    var be = backend;
    const pid = be.pid;
    const status = be.deinitAndWait();

    var writer = event_writer;
    writer.onThreadEnter();
    defer EventWriter.onThreadExit();
    events.finishPty(&writer, pid, status);
    writer.close();
    events.refcount.release();
}

pub fn deinit(self: *Self) void {
    if (self.detached.swap(true, .acq_rel)) return;

    self.events.cancelPublish();
    self.detachOutput();
    self.enqueue(.stop) catch |err| switch (err) {
        error.ProcessExited => {},
        else => log.warn("ghostel: failed to queue native stop command: {any}", .{err}),
    };

    const cleanup_thread = std.Thread.spawn(
        .{ .stack_size = 1024 * 1024 },
        cleanupDetached,
        .{self},
    ) catch |err| {
        // The reader still retires this descriptor before backend reaping.
        log.err("ghostel: failed to spawn native cleanup thread: {any}", .{err});
        return;
    };
    cleanup_thread.detach();
}

fn retireForegroundHandle(self: *Self) void {
    self.foreground_mutex.lockUncancelable(self.io);
    defer self.foreground_mutex.unlock(self.io);

    Backend.closeForegroundHandle(self.foreground_handle);
    self.foreground_handle = null;
}

pub fn isRunning(self: *Self) bool {
    return !self.quit.load(.acquire) and !self.detached.load(.acquire);
}

pub fn setRefreshEnabled(self: *Self, enabled: bool) void {
    self.refresh_enabled.store(enabled, .release);
}

fn detachOutput(self: *Self) void {
    self.attached.store(false, .release);
    self.handoff_phase.store(.discarded, .release);
    self.handoff_gate.release(self.io);
}

fn cleanupDetached(self: *Self) void {
    // Retire before join so a copied PTY descriptor cannot suppress hangup.
    self.retireForegroundHandle();
    self.thread.join();
    self.events.refcount.release();
    self.backend.closeWakeEndpoints();
    self.discardCommands();
    self.event_buf.deinit(self.alloc);
    self.alloc.free(self.replica_name);
    self.alloc.destroy(self);
}

const RecordingEventWriter = struct {
    alloc: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn write(self: *@This(), data: []const u8) !void {
        try self.bytes.appendSlice(self.alloc, data);
    }

    fn deinit(self: *@This()) void {
        self.bytes.deinit(self.alloc);
    }
};

fn makeTestProcess(io: std.Io) !Self {
    const events = try NativeEvents.create(std.testing.allocator, io);
    return .{
        .alloc = std.testing.allocator,
        .io = io,
        .backend = undefined,
        .event_writer = .{ .fd = -1 },
        .events = events,
        .replica_name = undefined,
        .child_pid = 4242,
        .owner = undefined,
        .stream = undefined,
        .thread = undefined,
    };
}

test "event serialization does not write while buffering" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var process: Self = undefined;
    process.alloc = std.testing.allocator;
    process.io = threaded.io();
    process.event_buf = .empty;
    process.event_mutex = .{};
    defer process.event_buf.deinit(process.alloc);
    process.event_writer = .{ .fd = -1 };

    const payload = try std.testing.allocator.alloc(u8, 20 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');

    try process.writeEvent(payload);
    try std.testing.expectEqualSlices(u8, payload, process.event_buf.items);
}

test "paused empty VT update does not write a refresh" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var process = try makeTestProcess(threaded.io());
    defer process.event_buf.deinit(process.alloc);
    defer process.events.refcount.release();
    process.setRefreshEnabled(false);

    var writer = RecordingEventWriter{ .alloc = std.testing.allocator };
    defer writer.deinit();

    try process.notifyVtUpdateWithWriter(&writer);
    try std.testing.expectEqualSlices(u8, "", writer.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), process.event_buf.items.len);
    switch (process.events.take()) {
        .idle => {},
        else => return error.ExpectedIdleNativeEventQueue,
    }
}

test "semantic callbacks flush while refresh notifications are paused" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var process = try makeTestProcess(threaded.io());
    defer process.event_buf.deinit(process.alloc);
    defer process.events.refcount.release();
    process.setRefreshEnabled(false);

    var writer = RecordingEventWriter{ .alloc = std.testing.allocator };
    defer writer.deinit();

    process.effect("ghostel--bell", .{});
    try process.notifyVtUpdateWithWriter(&writer);

    try std.testing.expectEqualSlices(u8, "!", writer.bytes.items);
    try std.testing.expectEqual(@as(usize, 0), process.event_buf.items.len);
    switch (process.events.take()) {
        .batch => |batch| try std.testing.expectEqualStrings("(ghostel--bell)", batch),
        else => return error.ExpectedNativeEventBatch,
    }
}

test "refresh notifications are active by default and resume when enabled" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var process = try makeTestProcess(threaded.io());
    defer process.event_buf.deinit(process.alloc);
    defer process.events.refcount.release();

    var writer = RecordingEventWriter{ .alloc = std.testing.allocator };
    defer writer.deinit();

    try process.notifyVtUpdateWithWriter(&writer);
    try std.testing.expectEqualSlices(u8, "!", writer.bytes.items);
    switch (process.events.take()) {
        .batch => |batch| try std.testing.expectEqualStrings("()", batch),
        else => return error.ExpectedNativeEventBatch,
    }

    process.setRefreshEnabled(false);
    try process.notifyVtUpdateWithWriter(&writer);
    try std.testing.expectEqualSlices(u8, "!", writer.bytes.items);
    switch (process.events.take()) {
        .idle => {},
        else => return error.ExpectedIdleNativeEventQueue,
    }

    process.setRefreshEnabled(true);
    try process.notifyVtUpdateWithWriter(&writer);
    try std.testing.expectEqualSlices(u8, "!!", writer.bytes.items);
    switch (process.events.take()) {
        .batch => |batch| try std.testing.expectEqualStrings("()", batch),
        else => return error.ExpectedNativeEventBatch,
    }
}

test "detached output does not touch owner" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var process: Self = undefined;
    process.io = threaded.io();
    process.owner = @ptrFromInt(0x1000);
    process.attached = .init(false);

    var stream = LockedStream{ .process = &process };
    try stream.nextSlice("detached");
}

test "terminal replies reject PTY capacity waits" {
    const context: u8 = 0;
    const cancellation = WritePolicy.drop_if_blocked.cancellation(&context).?;

    try std.testing.expectEqual(@as(i64, 0), cancellation.poll_interval.toMilliseconds());
    try std.testing.expectError(error.TerminalReplyWouldBlock, cancellation.check());
}

test "native effect callback queues one complete Lisp form" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var process = try makeTestProcess(threaded.io());
    defer process.event_buf.deinit(process.alloc);
    defer process.events.refcount.release();

    const form = "(ghostel--bell)";
    try std.testing.expect(nativeEffectCallback(
        @ptrCast(&process),
        &form[0],
        form.len,
    ));
    try std.testing.expectEqualSlices(u8, form, process.event_buf.items);
}
