//! Ordered input for a bridged terminal. The receiver can be replaced without
//! teaching the terminal parser about sockets or giving it a child process.
const std = @import("std");
const GhostelTerm = @import("GhostelTerm.zig");
const loader = @import("dyn_loader_abi");
const NativeHandoff = @import("NativeHandoff.zig");
const EventWriter = @import("NativeProcess.zig").EventWriter;
const GenericTransport = @import("GenericTransport.zig");
const NativeEvents = @import("NativeEvents.zig");
const RingQueue = @import("RingQueue.zig").RingQueue;
const WebSocket = @import("WebSocket.zig");
const RefCount = @import("RefCount.zig").RefCount;
const GenericFraming = @import("GenericFraming.zig");

const Self = @This();
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.TerminalStream);
const max_marker = 128;
const max_control = 64 * 1024;
const max_effects = 2 * 1024 * 1024;
const parse_chunk_size = 64 * 1024;
const terminator = "\x1b\\";
const max_tail = 16 * 1024 * 1024;
const max_native_message = 16 * 1024 * 1024;
const feed_queue_slots = 64;
const feed_queue_ring_capacity = feed_queue_slots + 1;
const feed_queue_bytes = 16 * 1024 * 1024;
const terminal_command_queue_slots = 64;
const terminal_command_queue_ring_capacity = terminal_command_queue_slots + 1;
const max_feed_reason = 512;
const keepalive_silence_ns: i96 = 30 * std.time.ns_per_s;
const keepalive_ack_ns: i96 = 10 * std.time.ns_per_s;
const handshake_timeout_ns: i96 = 5 * std.time.ns_per_s;

const StreamMode = enum {
    direct,
    fed,
};

const ProtocolMode = enum {
    rex,
    generic,
};

pub const DelimitedControl = struct {
    start: []const u8,
    terminator: []const u8,
    max_length: usize,
};

pub const ControlConfig = union(enum) {
    none,
    delimited: DelimitedControl,
};

pub const GenericConfig = struct {
    framing: GenericFraming.Config = .raw,
    control: ControlConfig = .none,
};

const TerminalBarrierEvent = union(enum) {
    control: []const u8,
    resize: struct {
        cols: u16,
        rows: u16,
        xpixel: u16,
        ypixel: u16,
    },
    snapshot,
    fence,
    close: []const u8,
};

const GenericEffect = union(enum) {
    effect: []u8,
    reply: struct {
        reply_id: u64,
        bytes: []u8,
    },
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

pub const Endpoint = @import("MessageConnection.zig").Endpoint;

owner: *GhostelTerm,
alloc: Allocator,
io: std.Io,
writer: EventWriter,
events: *NativeEvents,
direct_wake: ?GenericTransport.Wake = null,
port: u16,
host: []u8,
tcp_host: []u8,
pipe_name: []u8,
path: []u8,
protocol: []u8,
hello: []u8,
mode: StreamMode,
protocol_mode: ProtocolMode,
framing: GenericFraming.Kind,
line_separator: []u8,
line_max_length: usize,
control_start: []u8,
control_terminator: []u8,
control_max_length: usize,
feed_queue: FeedQueue = undefined,
command_queue: TerminalCommandQueue = undefined,
feed_event: std.Io.Event = .unset,
feed_ready: std.atomic.Value(bool) = .init(false),
command_wake: std.atomic.Value(bool) = .init(false),
tail: std.ArrayList(u8) = .empty,
refcount: RefCount(Self) = .init(2),
stopped: std.atomic.Value(bool) = .init(false),
refresh_pending: std.atomic.Value(bool) = .init(false),
active_no_reply: bool = false,
active_reply_id: u64 = 0,
reply_enabled: bool = true,
next_reply_id: std.atomic.Value(u64) = .init(1),
awaiting_ack: std.atomic.Value(bool) = .init(false),
awaiting_kind: u8 = 0,
ack: std.Io.Event = .unset,
awaiting_barrier: std.atomic.Value(bool) = .init(false),
awaiting_barrier_id: u64 = 0,
awaiting_barrier_kind: u8 = 0,
barrier_ack: std.Io.Event = .unset,
eof_reason_mutex: std.Io.Mutex = .init,
eof_reason: [max_feed_reason]u8 = undefined,
eof_reason_len: usize = 0,
eof_reason_published: bool = false,
marker: [max_marker]u8 = undefined,
marker_len: usize = 0,
effects: std.ArrayList(u8) = .empty,
effect_error: ?anyerror = null,
generic_effects: std.ArrayList(GenericEffect) = .empty,
generic_effect_bytes: usize = 0,
encoded: std.ArrayList(u8) = .empty,
applied: u64 = 0,
welcome_ready: std.atomic.Value(bool) = .init(false),
handoff_phase: std.atomic.Value(HandoffPhase) = .init(.dormant),
handoff_restore_phase: std.atomic.Value(HandoffRestorePhase) = .init(.dormant),
handoff_inflight: std.atomic.Value(bool) = .init(false),
handoff_gate: NativeHandoff.Gate = .{},
parser_target: ?loader.NativeTarget = null,

pub fn start(
    owner: *GhostelTerm,
    writer: EventWriter,
    endpoint: Endpoint,
    host_header: []const u8,
    path: []const u8,
    protocol: []const u8,
    hello: []const u8,
) !*Self {
    return startWithConfig(
        owner,
        writer,
        endpoint,
        host_header,
        path,
        protocol,
        hello,
        .rex,
        .{ .framing = .websocket, .control = .none },
    );
}

/// Start a caller-fed terminal without a Rex HELLO/WELCOME handshake.
pub fn startFed(owner: *GhostelTerm, writer: EventWriter) !*Self {
    return startFedWithConfig(owner, writer, .{});
}

pub fn startFedWithConfig(
    owner: *GhostelTerm,
    writer: EventWriter,
    config: GenericConfig,
) !*Self {
    return startWithConfig(
        owner,
        writer,
        .fed,
        "rex",
        "/",
        "",
        "",
        .generic,
        config,
    );
}

/// Start a generic native or caller-fed terminal. Generic starts do not send
/// a Rex HELLO and do not wait for a Rex WELCOME/marker before parsing bytes.
pub fn startGeneric(
    owner: *GhostelTerm,
    writer: EventWriter,
    endpoint: Endpoint,
    config: GenericConfig,
) !*Self {
    return startGenericProfile(
        owner,
        writer,
        endpoint,
        "rex",
        "/",
        "",
        config,
    );
}

pub fn startGenericProfile(
    owner: *GhostelTerm,
    writer: EventWriter,
    endpoint: Endpoint,
    host_header: []const u8,
    path: []const u8,
    protocol: []const u8,
    config: GenericConfig,
) !*Self {
    return startWithConfig(
        owner,
        writer,
        endpoint,
        host_header,
        path,
        protocol,
        "",
        .generic,
        config,
    );
}

fn startWithConfig(
    owner: *GhostelTerm,
    writer: EventWriter,
    endpoint: Endpoint,
    host_header: []const u8,
    path: []const u8,
    protocol: []const u8,
    hello: []const u8,
    protocol_mode: ProtocolMode,
    config: GenericConfig,
) !*Self {
    const alloc = owner.alloc;
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    const events = try NativeEvents.create(alloc, owner.io);
    errdefer events.refcount.release();
    const owned_host = try alloc.dupe(u8, host_header);
    errdefer alloc.free(owned_host);
    const owned_tcp_host: []u8 = switch (endpoint) {
        .tcp => |tcp| try alloc.dupe(u8, tcp.host),
        else => &.{},
    };
    errdefer if (owned_tcp_host.len != 0) alloc.free(owned_tcp_host);
    const owned_pipe_name: []u8 = switch (endpoint) {
        .named_pipe => |name| try alloc.dupe(u8, name),
        else => &.{},
    };
    errdefer if (owned_pipe_name.len != 0) alloc.free(owned_pipe_name);
    const owned_path = try alloc.dupe(u8, path);
    errdefer alloc.free(owned_path);
    const owned_protocol = try alloc.dupe(u8, protocol);
    errdefer alloc.free(owned_protocol);
    const owned_hello = try alloc.dupe(u8, hello);
    errdefer alloc.free(owned_hello);
    var direct_wake: ?GenericTransport.Wake = null;
    switch (endpoint) {
        .tcp, .named_pipe => direct_wake = try GenericTransport.Wake.init(),
        .fed => {},
    }
    errdefer if (direct_wake) |*wake| wake.deinit();

    const framing_kind: GenericFraming.Kind = switch (config.framing) {
        .raw => .raw,
        .lines => .lines,
        .websocket => .websocket,
    };
    var line_separator: []u8 = &.{};
    var line_max_length: usize = GenericFraming.default_line_max_length;
    switch (config.framing) {
        .lines => |lines| {
            if (lines.separator.len == 0) return error.EmptyLineSeparator;
            if (lines.max_length == 0) return error.InvalidLineLengthLimit;
            line_separator = try alloc.dupe(u8, lines.separator);
            line_max_length = lines.max_length;
        },
        .raw, .websocket => {},
    }
    errdefer if (line_separator.len != 0) alloc.free(line_separator);

    var control_start: []u8 = &.{};
    var control_terminator: []u8 = &.{};
    var control_max_length: usize = max_control;
    switch (config.control) {
        .none => {},
        .delimited => |delimited| {
            if (delimited.start.len == 0) return error.EmptyControlDelimiter;
            if (delimited.terminator.len == 0) return error.EmptyControlTerminator;
            if (delimited.max_length == 0) return error.InvalidControlLengthLimit;
            control_start = try alloc.dupe(u8, delimited.start);
            errdefer alloc.free(control_start);
            control_terminator = try alloc.dupe(u8, delimited.terminator);
            control_max_length = delimited.max_length;
        },
    }
    errdefer if (control_start.len != 0) alloc.free(control_start);
    errdefer if (control_terminator.len != 0) alloc.free(control_terminator);

    self.* = .{
        .owner = owner,
        .alloc = alloc,
        .io = owner.io,
        .writer = writer,
        .events = events,
        .direct_wake = direct_wake,
        .port = switch (endpoint) {
            .tcp => |tcp| tcp.port,
            else => 0,
        },
        .host = owned_host,
        .tcp_host = owned_tcp_host,
        .pipe_name = owned_pipe_name,
        .path = owned_path,
        .protocol = owned_protocol,
        .hello = owned_hello,
        .mode = switch (endpoint) {
            .tcp, .named_pipe => .direct,
            .fed => .fed,
        },
        .protocol_mode = protocol_mode,
        .framing = framing_kind,
        .line_separator = line_separator,
        .line_max_length = line_max_length,
        .control_start = control_start,
        .control_terminator = control_terminator,
        .control_max_length = control_max_length,
    };
    self.feed_queue = .init(alloc);
    self.command_queue = .init(alloc);
    owner.refcount.retain();
    errdefer owner.refcount.release();
    const thread = try std.Thread.spawn(.{}, run, .{self});
    thread.detach();
    return self;
}

pub fn destroy(self: *Self) void {
    const alloc = self.alloc;
    if (self.direct_wake) |*wake| wake.deinit();
    if (self.parser_target) |target| target.release(target.context);
    self.parser_target = null;
    if (self.host.len != 0) alloc.free(self.host);
    if (self.tcp_host.len != 0) alloc.free(self.tcp_host);
    if (self.pipe_name.len != 0) alloc.free(self.pipe_name);
    alloc.free(self.path);
    alloc.free(self.protocol);
    alloc.free(self.hello);
    if (self.line_separator.len != 0) alloc.free(self.line_separator);
    if (self.control_start.len != 0) alloc.free(self.control_start);
    if (self.control_terminator.len != 0) alloc.free(self.control_terminator);
    self.tail.deinit(alloc);
    self.effects.deinit(alloc);
    self.generic_effect_bytes = 0;
    while (self.generic_effects.pop()) |generic_effect| {
        switch (generic_effect) {
            .effect => |bytes| alloc.free(bytes),
            .reply => |reply| alloc.free(reply.bytes),
        }
    }
    self.generic_effects.deinit(alloc);
    self.encoded.deinit(alloc);
    self.feed_queue.deinit();
    self.command_queue.deinit();
    self.events.refcount.release();
    alloc.destroy(self);
}

pub fn finalize(raw: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(raw orelse return));
    self.stop();
    self.refcount.release();
}

pub fn stop(self: *Self) void {
    if (self.stopped.swap(true, .acq_rel)) return;
    self.events.stop();
    self.command_queue.signalEOF();
    self.command_wake.store(true, .release);
    if (self.direct_wake) |*wake| wake.set();
    self.awaiting_ack.store(false, .release);
    self.awaiting_barrier.store(false, .release);
    self.handoff_phase.store(.discarded, .release);
    self.handoff_gate.release(self.io);
    self.ack.set(self.io);
    self.barrier_ack.set(self.io);
    self.feed_event.set(self.io);
    self.refcount.release();
}

pub fn acknowledge(self: *Self, marker: []const u8) !void {
    try self.acknowledgeTail(marker, "");
}

pub fn acknowledgeTail(self: *Self, marker: []const u8, tail: []const u8) !void {
    if (marker.len > max_marker) return error.StreamMarkerTooLong;
    if (tail.len > max_tail) return error.StreamTailTooLarge;
    if (!self.awaiting_ack.load(.acquire)) return error.NoStreamMessagePending;
    if (marker.len != 0 and self.marker_len == 0) {
        @memcpy(self.marker[0..marker.len], marker);
        self.marker_len = marker.len;
    }
    if (self.awaiting_kind != 'M' or tail.len == 0) {
        self.tail.clearRetainingCapacity();
    } else {
        self.tail.resize(self.alloc, tail.len) catch |err| {
            self.ack.set(self.io);
            return err;
        };
        @memcpy(self.tail.items[0..tail.len], tail);
    }
    self.awaiting_kind = 0;
    self.ack.set(self.io);
}

pub fn feed(self: *Self, bytes: []const u8) bool {
    if (self.mode != .fed) return false;
    if (self.protocol_mode == .generic) {
        return self.feedWithPolicy(bytes, false);
    }
    if (self.stopped.load(.acquire) or self.feed_queue.isEOF()) return false;
    const accepted = self.feed_queue.push(bytes) catch |err| {
        log.warn("terminal stream feed rejected: {s}", .{@errorName(err)});
        self.freezeEOFReason(@errorName(err));
        self.feed_queue.signalEOF();
        self.feed_event.set(self.io);
        return false;
    };
    if (!accepted) {
        self.freezeEOFReason("FeedQueueFull");
        self.feed_queue.signalEOF();
        self.feed_event.set(self.io);
        return false;
    }
    self.feed_event.set(self.io);
    return true;
}

/// Feed generic terminal bytes with an explicit reply policy.
pub fn feedWithPolicy(self: *Self, bytes: []const u8, no_reply: bool) bool {
    return self.feedWithReply(bytes, no_reply, 0);
}

pub fn feedWithReply(
    self: *Self,
    bytes: []const u8,
    no_reply: bool,
    reply_id: u64,
) bool {
    if (self.mode != .fed) return false;
    if (self.protocol_mode != .generic) return false;
    if (self.stopped.load(.acquire) or self.command_queue.isEOF()) return false;
    if (!self.command_queue.pushFeed(bytes, no_reply, reply_id, false)) {
        log.warn("terminal stream feed rejected: FeedQueueFull", .{});
        self.freezeEOFReason("FeedQueueFull");
        self.command_queue.signalEOF();
        self.signalCommandWake();
        return false;
    }
    self.signalCommandWake();
    return true;
}

fn signalCommandWake(self: *Self) void {
    self.command_wake.store(true, .release);
    self.feed_event.set(self.io);
    if (self.direct_wake) |*wake| wake.set();
}

/// Alias used by native integrations that distinguish ordinary feeds from replies.
pub fn enqueueFeed(
    self: *Self,
    bytes: []const u8,
    no_reply: bool,
    reply_id: u64,
) bool {
    return self.feedWithReply(bytes, no_reply, reply_id);
}

pub fn enqueueOutput(self: *Self, bytes: []const u8, no_reply: bool) bool {
    if (self.protocol_mode != .generic or self.stopped.load(.acquire)) return false;
    if (!self.command_queue.pushFeed(bytes, no_reply, 0, true)) return false;
    self.signalCommandWake();
    return true;
}

pub fn enqueueSend(self: *Self, bytes: []const u8, reply_id: u64) bool {
    if (self.protocol_mode != .generic) return false;
    if (self.framing == .websocket and !self.welcome_ready.load(.acquire)) return false;
    if (self.stopped.load(.acquire) or self.command_queue.isEOF()) return false;
    if (!self.command_queue.pushSend(bytes, reply_id)) return false;
    self.signalCommandWake();
    return true;
}

pub fn queueSend(self: *Self, bytes: []const u8) u64 {
    const id = self.allocateCommandId();
    return if (self.enqueueSend(bytes, id)) id else 0;
}

fn allocateCommandId(self: *Self) u64 {
    var id = self.next_reply_id.load(.monotonic);
    while (true) {
        if (id == 0) id = 1;
        if (self.next_reply_id.cmpxchgWeak(id, id +% 1, .acq_rel, .monotonic)) |actual| {
            id = actual;
            continue;
        }
        break;
    }
    return id;
}

pub fn enqueueResize(
    self: *Self,
    cols: u16,
    rows: u16,
    xpixel: u16,
    ypixel: u16,
    reply_id: u64,
) bool {
    if (self.protocol_mode != .generic) return false;
    if (cols == 0 or rows == 0) return false;
    if (self.stopped.load(.acquire) or self.command_queue.isEOF()) return false;
    if (!self.command_queue.pushResize(cols, rows, xpixel, ypixel, reply_id)) return false;
    self.signalCommandWake();
    return true;
}

pub fn queueResize(
    self: *Self,
    cols: u16,
    rows: u16,
    xpixel: u16,
    ypixel: u16,
) u64 {
    const id = self.allocateCommandId();
    return if (self.enqueueResize(cols, rows, xpixel, ypixel, id)) id else 0;
}

pub fn enqueueSnapshot(self: *Self, reply_id: u64) bool {
    if (self.protocol_mode != .generic) return false;
    if (self.stopped.load(.acquire) or self.command_queue.isEOF()) return false;
    if (!self.command_queue.pushSnapshot(reply_id)) return false;
    self.signalCommandWake();
    return true;
}

pub fn queueSnapshot(self: *Self) u64 {
    const id = self.allocateCommandId();
    return if (self.enqueueSnapshot(id)) id else 0;
}

pub fn enqueueFence(self: *Self, reply_id: u64) bool {
    if (self.protocol_mode != .generic) return false;
    if (self.stopped.load(.acquire) or self.command_queue.isEOF()) return false;
    if (!self.command_queue.pushFence(reply_id)) return false;
    self.signalCommandWake();
    return true;
}

pub fn queueFence(self: *Self) u64 {
    const id = self.allocateCommandId();
    return if (self.enqueueFence(id)) id else 0;
}

pub fn enqueueClose(self: *Self, reason: []const u8, reply_id: u64) bool {
    if (self.protocol_mode != .generic) return false;
    if (self.stopped.load(.acquire) or self.command_queue.isEOF()) return false;
    if (!self.command_queue.pushClose(reason, reply_id)) {
        self.command_queue.signalEOF();
        self.signalCommandWake();
        return false;
    }
    self.command_queue.signalEOF();
    self.signalCommandWake();
    return true;
}

pub fn queueClose(self: *Self, reason: []const u8) u64 {
    const id = self.allocateCommandId();
    return if (self.enqueueClose(reason, id)) id else 0;
}

pub fn feedReady(self: *Self) void {
    if (self.mode != .fed) return;
    if (self.protocol_mode == .generic) {
        if (self.stopped.load(.acquire) or self.command_queue.isEOF()) return;
        self.feed_ready.store(true, .release);
        self.signalCommandWake();
        return;
    }
    if (self.stopped.load(.acquire) or self.feed_queue.isEOF()) return;
    self.feed_ready.store(true, .release);
    self.feed_event.set(self.io);
}

pub fn feedEOF(self: *Self, reason: []const u8) void {
    if (self.stopped.load(.acquire)) return;
    if (self.protocol_mode == .generic) {
        self.freezeEOFReason(reason);
        if (!self.enqueueClose(reason, self.allocateCommandId())) {
            self.command_queue.signalEOF();
            self.signalCommandWake();
        }
        return;
    }
    self.freezeEOFReason(reason);
    self.feed_queue.signalEOF();
    self.feed_event.set(self.io);
}

pub fn isFed(self: *const Self) bool {
    return self.mode == .fed;
}

pub fn handoffPrepared(self: *const Self) bool {
    return self.handoff_phase.load(.acquire) == .prepared;
}

pub fn beginHandoff(self: *Self) !void {
    if (!self.owner.mutex.tryLock()) return error.TerminalBusy;
    defer self.owner.unlock();

    if (self.stopped.load(.acquire)) return error.StreamStopped;
    if (self.protocol_mode == .rex) {
        if (!self.welcome_ready.load(.acquire) or self.marker_len == 0) {
            return error.HandoffUnavailable;
        }
    } else if (!self.welcome_ready.load(.acquire)) {
        return error.HandoffUnavailable;
    }
    if (self.awaiting_ack.load(.acquire)) return error.HandoffUnavailable;
    if (self.awaiting_barrier.load(.acquire)) return error.HandoffUnavailable;
    if (self.handoff_inflight.load(.acquire)) return error.HandoffInFlight;

    switch (self.handoff_phase.load(.acquire)) {
        .dormant => self.handoff_restore_phase.store(.dormant, .release),
        .committed => {
            if (self.parser_target == null) return error.NativeHandoffTargetUnavailable;
            self.handoff_restore_phase.store(.committed, .release);
        },
        .prepared, .discarded => return error.HandoffUnavailable,
    }

    self.handoff_phase.store(.prepared, .release);
    self.handoff_gate.pause(self.io);
}

pub fn commitHandoff(self: *Self, target: *const loader.NativeTarget) HandoffCommitResult {
    if (!self.owner.mutex.tryLock()) return .retry;

    if (self.stopped.load(.acquire)) {
        self.owner.unlock();
        return .unavailable;
    }
    if (self.handoff_phase.load(.acquire) != .prepared) {
        self.owner.unlock();
        return .unavailable;
    }
    if (self.awaiting_ack.load(.acquire) or
        self.awaiting_barrier.load(.acquire) or
        self.handoff_inflight.load(.acquire))
    {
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
    return .committed;
}

pub fn cancelHandoff(self: *Self) bool {
    const restore: HandoffPhase = switch (self.handoff_restore_phase.load(.acquire)) {
        .dormant => .dormant,
        .committed => .committed,
    };
    if (self.handoff_phase.cmpxchgStrong(.prepared, restore, .acq_rel, .acquire) != null) return false;
    self.handoff_gate.release(self.io);
    return true;
}

fn releaseHandoffTargetOnExit(self: *Self) void {
    self.owner.mutex.lockUncancelable(self.io);
    const previous = self.parser_target;
    self.parser_target = null;
    self.handoff_phase.store(.discarded, .release);
    self.owner.unlock();
    self.handoff_gate.release(self.io);
    if (previous) |target| target.release(target.context);
}

pub fn acknowledgeRefresh(self: *Self) void {
    self.refresh_pending.store(false, .release);
}

/// Acknowledge a generic typed command barrier. Resize, snapshot, fence,
/// control and close barriers use this path; it never calls the renderer.
pub fn acknowledgeBarrier(self: *Self, reply_id: u64) bool {
    if (!self.awaiting_barrier.load(.acquire)) return false;
    if (reply_id == 0 or reply_id != self.awaiting_barrier_id) return false;
    self.awaiting_barrier.store(false, .release);
    self.barrier_ack.set(self.io);
    return true;
}

pub fn acknowledgeBarrierId(self: *Self, reply_id: u64) bool {
    return self.acknowledgeBarrier(reply_id);
}

fn checkRunning(self: *const Self) !void {
    if (self.stopped.load(.acquire)) return error.StreamStopped;
}

fn freezeEOFReason(self: *Self, reason: []const u8) void {
    if (reason.len == 0) return;
    self.eof_reason_mutex.lockUncancelable(self.io);
    defer self.eof_reason_mutex.unlock(self.io);
    if (self.eof_reason_published) return;
    self.eof_reason_len = @min(reason.len, self.eof_reason.len);
    @memcpy(self.eof_reason[0..self.eof_reason_len], reason[0..self.eof_reason_len]);
    self.eof_reason_published = true;
}

fn eofReason(self: *Self) ?[]const u8 {
    self.eof_reason_mutex.lockUncancelable(self.io);
    defer self.eof_reason_mutex.unlock(self.io);
    if (!self.eof_reason_published) return null;
    return self.eof_reason[0..self.eof_reason_len];
}

fn run(self: *Self) void {
    defer self.refcount.release();
    defer self.owner.refcount.release();
    defer self.releaseHandoffTargetOnExit();
    self.writer.onThreadEnter();
    defer EventWriter.onThreadExit();
    defer self.writer.close();

    var reason: []const u8 = "";
    self.receive() catch |err| {
        reason = @errorName(err);
    };
    if (self.stopped.load(.acquire)) return;
    if (self.eofReason()) |eof_reason| reason = eof_reason;
    self.events.finishStream(&self.writer, self.applied, reason);
}

fn receive(self: *Self) !void {
    try self.checkRunning();
    if (self.mode == .direct) {
        if (self.tcp_host.len != 0) {
            const endpoint = GenericTransport.Endpoint{ .tcp = .{
                .host = self.tcp_host,
                .port = self.port,
            } };
            if (self.protocol_mode == .generic) {
                try self.receiveGenericTerminal(endpoint);
            } else {
                try self.receiveGeneric(endpoint);
            }
        } else if (self.pipe_name.len != 0) {
            const endpoint = GenericTransport.Endpoint{ .named_pipe = self.pipe_name };
            if (self.protocol_mode == .generic) {
                try self.receiveGenericTerminal(endpoint);
            } else {
                try self.receiveGeneric(endpoint);
            }
        } else {
            return error.InvalidTransportEndpoint;
        }
    } else if (self.protocol_mode == .generic) {
        try self.receiveGenericFedTerminal();
    } else {
        try self.receiveFed();
    }
}

fn receiveGeneric(self: *Self, endpoint: GenericTransport.Endpoint) !void {
    switch (try WebSocket.Connection.open(
        self.alloc,
        self.io,
        endpoint,
        self.host,
        self.path,
        self.protocol,
        max_native_message,
        &self.stopped,
        null,
        null,
        if (self.direct_wake) |*wake| wake else null,
    )) {
        .rejected => return error.HandshakeRejected,
        .opened => |socket| {
            defer socket.deinit();
            try socket.sendFrame(0x2, self.hello);

            var input: DelimitedInput = .{ .alloc = self.alloc };
            defer input.pending.deinit(self.alloc);
            while (try socket.next()) |event| {
                try self.checkRunning();
                switch (event) {
                    .text => return error.TextMessageUnsupported,
                    .binary => |bytes| {
                        if (input.marker.len == 0) {
                            try self.welcome(&input, bytes);
                        } else {
                            try input.feed(bytes, self);
                            try self.flushEffects();
                            if (self.effect_error) |err| return err;
                            if (!self.refresh_pending.swap(true, .acq_rel))
                                try self.events.publish(&self.writer, "(:redraw)\n");
                        }
                    },
                    .yield => continue,
                    .ping, .pong => {},
                    .close => |payload| {
                        if (payload.len == 0) {
                            return;
                        }
                        if (payload.len >= 2) {
                            var reason: [64]u8 = undefined;
                            const status = std.mem.readInt(u16, payload[0..2], .big);
                            const text = if (payload.len > 2)
                                payload[2..]
                            else
                                std.fmt.bufPrint(&reason, "WebSocket close {d}", .{status}) catch "WebSocket close";
                            if (text.len != 0) self.freezeEOFReason(text);
                        }
                        return;
                    },
                }
            }
        },
    }
}

fn genericDelimitedInput(self: *Self) DelimitedInput {
    if (self.control_start.len == 0) return .{ .alloc = self.alloc };
    return .{
        .alloc = self.alloc,
        .marker = self.control_start,
        .terminator = self.control_terminator,
        .max_control = self.control_max_length,
    };
}

fn processGenericPayload(
    self: *Self,
    input: *DelimitedInput,
    bytes: []const u8,
    no_reply: bool,
    reply_id: u64,
) !void {
    if (bytes.len == 0) return;
    self.active_no_reply = no_reply;
    self.active_reply_id = reply_id;
    self.reply_enabled = !no_reply;
    if (self.control_start.len != 0) {
        try input.feed(bytes, self);
    } else {
        try self.vtWithPolicy(bytes, no_reply);
    }
    try self.flushEffects();
    if (self.effect_error) |err| return err;
    if (!self.refresh_pending.swap(true, .acq_rel))
        try self.events.publishTerminalRedraw(&self.writer);
}

fn processGenericChunk(
    self: *Self,
    line_framer: ?*GenericFraming.LineFramer,
    input: *DelimitedInput,
    bytes: []const u8,
    no_reply: bool,
    reply_id: u64,
) !void {
    if (line_framer) |framer| {
        self.active_no_reply = no_reply;
        self.active_reply_id = reply_id;
        try framer.feed(bytes);
        while (try framer.takeLine()) |line| {
            defer self.alloc.free(line);
            try self.processGenericPayload(input, line, no_reply, reply_id);
        }
    } else {
        try self.processGenericPayload(input, bytes, no_reply, reply_id);
    }
}

fn finishGenericLineFramer(
    self: *Self,
    line_framer: ?*GenericFraming.LineFramer,
    input: *DelimitedInput,
) !void {
    if (line_framer) |framer| {
        if (try framer.finish()) |line| {
            defer self.alloc.free(line);
            try self.processGenericPayload(
                input,
                line,
                self.active_no_reply,
                self.active_reply_id,
            );
        }
    }
}

fn waitTerminalBarrier(
    self: *Self,
    kind: u8,
    reply_id: u64,
    barrier_event: TerminalBarrierEvent,
) !void {
    if (reply_id == 0) return error.InvalidTerminalReplyId;
    try self.checkRunning();

    while (true) {
        try self.owner.lock();
        if (self.stopped.load(.acquire)) {
            self.owner.unlock();
            return error.StreamStopped;
        }
        switch (self.handoff_phase.load(.acquire)) {
            .prepared => {
                self.owner.unlock();
                self.handoff_gate.waitUncancelable(self.io);
                continue;
            },
            .discarded => {
                self.owner.unlock();
                return error.StreamStopped;
            },
            .dormant, .committed => {},
        }

        self.barrier_ack.reset();
        self.awaiting_barrier_id = reply_id;
        self.awaiting_barrier_kind = kind;
        self.awaiting_barrier.store(true, .release);
        self.owner.unlock();

        switch (barrier_event) {
            .control => |bytes| {
                self.events.publishTerminalControl(&self.writer, reply_id, bytes) catch |err| {
                    try self.owner.lock();
                    self.awaiting_barrier.store(false, .release);
                    self.awaiting_barrier_id = 0;
                    self.awaiting_barrier_kind = 0;
                    self.owner.unlock();
                    return err;
                };
            },
            .resize => |size| {
                self.events.publishTerminalResize(
                    &self.writer,
                    reply_id,
                    size.cols,
                    size.rows,
                    size.xpixel,
                    size.ypixel,
                ) catch |err| {
                    try self.owner.lock();
                    self.awaiting_barrier.store(false, .release);
                    self.awaiting_barrier_id = 0;
                    self.awaiting_barrier_kind = 0;
                    self.owner.unlock();
                    return err;
                };
            },
            .snapshot => {
                self.events.publishTerminalSnapshot(&self.writer, reply_id) catch |err| {
                    try self.owner.lock();
                    self.awaiting_barrier.store(false, .release);
                    self.awaiting_barrier_id = 0;
                    self.awaiting_barrier_kind = 0;
                    self.owner.unlock();
                    return err;
                };
            },
            .fence => {
                self.events.publishTerminalFence(&self.writer, reply_id) catch |err| {
                    try self.owner.lock();
                    self.awaiting_barrier.store(false, .release);
                    self.awaiting_barrier_id = 0;
                    self.awaiting_barrier_kind = 0;
                    self.owner.unlock();
                    return err;
                };
            },
            .close => |reason| {
                self.events.publishTerminalClose(
                    &self.writer,
                    reply_id,
                    reason,
                ) catch |err| {
                    try self.owner.lock();
                    self.awaiting_barrier.store(false, .release);
                    self.awaiting_barrier_id = 0;
                    self.awaiting_barrier_kind = 0;
                    self.owner.unlock();
                    return err;
                };
            },
        }

        const wait_result = self.barrier_ack.wait(self.io);

        try self.owner.lock();
        self.awaiting_barrier.store(false, .release);
        self.awaiting_barrier_id = 0;
        self.awaiting_barrier_kind = 0;
        self.owner.unlock();

        try wait_result;
        try self.checkRunning();
        return;
    }
}

fn emitTerminalOpen(self: *Self) !void {
    try self.events.publishTerminalOpen(&self.writer);
}

fn emitTerminalControl(self: *Self, reply_id: u64, bytes: []const u8) !void {
    try self.waitTerminalBarrier('G', reply_id, .{ .control = bytes });
}

fn emitTerminalResize(
    self: *Self,
    reply_id: u64,
    cols: u16,
    rows: u16,
    xpixel: u16,
    ypixel: u16,
) !void {
    try self.waitTerminalBarrier('R', reply_id, .{ .resize = .{
        .cols = cols,
        .rows = rows,
        .xpixel = xpixel,
        .ypixel = ypixel,
    } });
}

fn emitTerminalSnapshot(self: *Self, reply_id: u64) !void {
    try self.waitTerminalBarrier('S', reply_id, .snapshot);
}

fn emitTerminalFence(self: *Self, reply_id: u64) !void {
    try self.waitTerminalBarrier('F', reply_id, .fence);
}

fn emitTerminalClose(self: *Self, reply_id: u64, reason: []const u8) !void {
    try self.waitTerminalBarrier('X', reply_id, .{ .close = reason });
}

fn processTerminalCommand(
    self: *Self,
    command: TerminalCommand,
    input: *DelimitedInput,
    line_framer: ?*GenericFraming.LineFramer,
) !bool {
    switch (command) {
        .feed => |item| {
            defer self.alloc.free(item.bytes);
            try self.processGenericChunk(
                if (item.local) null else line_framer,
                input,
                item.bytes,
                item.no_reply,
                item.reply_id,
            );
        },
        .send => |item| {
            defer self.alloc.free(item.bytes);
        },
        .resize => |resize| {
            var id = resize.reply_id;
            if (id == 0) id = self.allocateCommandId();
            try self.emitTerminalResize(
                id,
                resize.cols,
                resize.rows,
                resize.xpixel,
                resize.ypixel,
            );
        },
        .snapshot => |snapshot| {
            var id = snapshot.reply_id;
            if (id == 0) id = self.allocateCommandId();
            try self.emitTerminalSnapshot(id);
        },
        .fence => |fence| {
            var id = fence.reply_id;
            if (id == 0) id = self.allocateCommandId();
            try self.emitTerminalFence(id);
        },
        .close => |item| {
            defer if (item.reason.len != 0) self.alloc.free(item.reason);
            if (item.reason.len != 0) self.freezeEOFReason(item.reason);
            var id = item.reply_id;
            if (id == 0) id = self.allocateCommandId();
            try self.emitTerminalClose(id, item.reason);
            return true;
        },
    }
    return false;
}

fn receiveGenericTerminal(self: *Self, endpoint: GenericTransport.Endpoint) !void {
    if (self.framing == .websocket) {
        return self.receiveGenericTerminalWebSocket(endpoint);
    }

    var transport = try GenericTransport.open(
        self.io,
        endpoint,
        &self.stopped,
        if (self.direct_wake) |*wake| wake else null,
    );
    defer transport.deinit(self.io);
    if (self.stopped.load(.acquire)) return error.StreamStopped;

    self.welcome_ready.store(true, .release);
    try self.emitTerminalOpen();

    var input = self.genericDelimitedInput();
    defer input.pending.deinit(self.alloc);
    var line_framer: ?GenericFraming.LineFramer = null;
    if (self.framing == .lines) {
        line_framer = try GenericFraming.LineFramer.init(
            self.alloc,
            self.line_separator,
            self.line_max_length,
        );
    }
    defer if (line_framer) |*framer| framer.deinit();

    var receive_buffer: [64 * 1024]u8 = undefined;
    while (!self.stopped.load(.acquire)) {
        if (self.direct_wake) |*wake| wake.reset();
        while (self.command_queue.pop()) |command| {
            const line_ptr = if (line_framer) |*framer| framer else null;
            switch (command) {
                .send => |item| {
                    defer self.alloc.free(item.bytes);
                    const deadline = std.Io.Timestamp.now(self.io, .awake).nanoseconds +
                        std.time.ns_per_s;
                    try transport.sendAllDeadline(
                        self.io,
                        &self.stopped,
                        item.bytes,
                        deadline,
                        if (self.direct_wake) |*wake| wake else null,
                    );
                },
                else => {
                    if (try self.processTerminalCommand(command, &input, line_ptr)) return;
                },
            }
        }
        if (self.stopped.load(.acquire)) return error.StreamStopped;
        if (!self.command_queue.isEmpty()) continue;
        if (self.command_wake.swap(false, .acq_rel)) continue;
        const read_result = try transport.readOnceDeadline(
            self.io,
            &self.stopped,
            &receive_buffer,
            null,
            if (self.direct_wake) |*wake| wake else null,
        );
        switch (read_result) {
            .data => |count| {
                const line_ptr = if (line_framer) |*framer| framer else null;
                try self.processGenericChunk(
                    line_ptr,
                    &input,
                    receive_buffer[0..count],
                    false,
                    0,
                );
            },
            .would_block => continue,
            .eof => {
                const line_ptr = if (line_framer) |*framer| framer else null;
                try self.finishGenericLineFramer(line_ptr, &input);
                return;
            },
        }
    }
    return error.StreamStopped;
}

fn receiveGenericTerminalWebSocket(self: *Self, endpoint: GenericTransport.Endpoint) !void {
    switch (try WebSocket.Connection.open(
        self.alloc,
        self.io,
        endpoint,
        self.host,
        self.path,
        self.protocol,
        max_native_message,
        &self.stopped,
        null,
        &self.command_wake,
        if (self.direct_wake) |*wake| wake else null,
    )) {
        .rejected => return error.HandshakeRejected,
        .opened => |socket| {
            defer socket.deinit();
            self.welcome_ready.store(true, .release);
            try self.emitTerminalOpen();

            var input = self.genericDelimitedInput();
            defer input.pending.deinit(self.alloc);
            var line_framer: ?GenericFraming.LineFramer = null;
            if (self.framing == .lines) {
                line_framer = try GenericFraming.LineFramer.init(
                    self.alloc,
                    self.line_separator,
                    self.line_max_length,
                );
            }
            defer if (line_framer) |*framer| framer.deinit();

            while (!self.stopped.load(.acquire)) {
                try self.checkRunning();
                if (self.direct_wake) |*wake| wake.reset();
                while (self.command_queue.pop()) |command| {
                    const line_ptr = if (line_framer) |*framer| framer else null;
                    switch (command) {
                        .send => |item| {
                            defer self.alloc.free(item.bytes);
                            try socket.sendFrame(2, item.bytes);
                        },
                        else => {
                            if (try self.processTerminalCommand(command, &input, line_ptr)) return;
                        },
                    }
                }
                if (self.stopped.load(.acquire)) return error.StreamStopped;
                if (!self.command_queue.isEmpty()) continue;
                if (self.command_wake.swap(false, .acq_rel)) continue;

                const event = try socket.next() orelse return;
                switch (event) {
                    .text => |bytes| {
                        const line_ptr = if (line_framer) |*framer| framer else null;
                        try self.processGenericChunk(line_ptr, &input, bytes, false, 0);
                    },
                    .binary => |bytes| {
                        const line_ptr = if (line_framer) |*framer| framer else null;
                        try self.processGenericChunk(line_ptr, &input, bytes, false, 0);
                    },
                    .yield => continue,
                    .ping, .pong => {},
                    .close => |payload| {
                        if (payload.len >= 2) {
                            const status = std.mem.readInt(u16, payload[0..2], .big);
                            var reason: [64]u8 = undefined;
                            const text = if (payload.len > 2)
                                payload[2..]
                            else
                                std.fmt.bufPrint(&reason, "WebSocket close {d}", .{status}) catch "WebSocket close";
                            if (text.len != 0) self.freezeEOFReason(text);
                        }
                        const line_ptr = if (line_framer) |*framer| framer else null;
                        try self.finishGenericLineFramer(line_ptr, &input);
                        return;
                    },
                }
            }
        },
    }
}

fn receiveGenericFedTerminal(self: *Self) !void {
    if (self.framing == .websocket) {
        return self.receiveGenericFedTerminalWebSocket();
    }

    var input = self.genericDelimitedInput();
    defer input.pending.deinit(self.alloc);
    var line_framer: ?GenericFraming.LineFramer = null;
    if (self.framing == .lines) {
        line_framer = try GenericFraming.LineFramer.init(
            self.alloc,
            self.line_separator,
            self.line_max_length,
        );
    }
    defer if (line_framer) |*framer| framer.deinit();

    self.welcome_ready.store(true, .release);
    try self.emitTerminalOpen();

    while (!self.stopped.load(.acquire)) {
        self.feed_event.reset();
        while (self.command_queue.pop()) |command| {
            const line_ptr = if (line_framer) |*framer| framer else null;
            switch (command) {
                .send => |item| {
                    defer self.alloc.free(item.bytes);
                    try self.events.publishTerminalWire(&self.writer, item.bytes);
                },
                .close => {
                    try self.finishGenericLineFramer(line_ptr, &input);
                    if (try self.processTerminalCommand(command, &input, line_ptr)) return;
                },
                else => {
                    if (try self.processTerminalCommand(command, &input, line_ptr)) return;
                },
            }
        }
        if (self.stopped.load(.acquire)) return error.StreamStopped;
        if (!self.command_queue.isEmpty()) continue;
        if (self.command_wake.swap(false, .acq_rel)) continue;
        if (self.command_queue.isEOF()) return;
        self.feed_event.wait(self.io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => |wait_err| return wait_err,
        };
    }
    return error.StreamStopped;
}

fn receiveGenericFedTerminalWebSocket(self: *Self) !void {
    var client = try WebSocket.Client.init(
        self.alloc,
        self.io,
        self.host,
        self.path,
        self.protocol,
        max_native_message,
    );
    defer client.deinit();

    var input = self.genericDelimitedInput();
    defer input.pending.deinit(self.alloc);
    var line_framer: ?GenericFraming.LineFramer = null;
    if (self.framing == .lines) {
        line_framer = try GenericFraming.LineFramer.init(
            self.alloc,
            self.line_separator,
            self.line_max_length,
        );
    }
    defer if (line_framer) |*framer| framer.deinit();

    const handshake_deadline = std.Io.Timestamp.now(self.io, .awake).nanoseconds +
        handshake_timeout_ns;
    while (!self.feed_ready.load(.acquire)) {
        self.feed_event.reset();
        if (self.stopped.load(.acquire)) return error.StreamStopped;
        while (self.command_queue.peek()) |command| {
            switch (command) {
                .feed => |item| {
                    if (!item.local) break;
                    const queued = self.command_queue.pop() orelse break;
                    if (try self.processTerminalCommand(queued, &input, null)) return;
                },
                .send => unreachable,
                .close => {
                    const line_ptr = if (line_framer) |*framer| framer else null;
                    try self.finishGenericLineFramer(line_ptr, &input);
                    const queued = self.command_queue.pop() orelse break;
                    if (try self.processTerminalCommand(queued, &input, line_ptr)) return;
                },
                else => {
                    const line_ptr = if (line_framer) |*framer| framer else null;
                    const queued = self.command_queue.pop() orelse break;
                    if (try self.processTerminalCommand(queued, &input, line_ptr)) return;
                },
            }
        }
        if (self.stopped.load(.acquire)) return error.StreamStopped;
        if (self.command_queue.isEOF() and self.command_queue.isEmpty()) return;
        if (self.feed_ready.load(.acquire)) break;
        try self.feed_event.waitTimeout(self.io, .{ .deadline = .{
            .clock = .awake,
            .raw = std.Io.Timestamp.fromNanoseconds(handshake_deadline),
        } });
    }
    if (self.stopped.load(.acquire)) return error.StreamStopped;
    try self.events.publishTerminalWire(&self.writer, client.request);

    var last_activity = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
    var ping_sent: ?i96 = null;
    while (!self.stopped.load(.acquire)) {
        self.feed_event.reset();
        while (self.command_queue.pop()) |command| {
            switch (command) {
                .feed => |item| {
                    if (item.local) {
                        if (try self.processTerminalCommand(command, &input, null)) return;
                        continue;
                    }
                    defer self.alloc.free(item.bytes);
                    last_activity = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    self.active_no_reply = item.no_reply;
                    self.active_reply_id = item.reply_id;
                    self.reply_enabled = !item.no_reply;
                    var remaining = item.bytes;
                    while (try client.next(&remaining)) |event| {
                        switch (event) {
                            .opened => {
                                self.welcome_ready.store(true, .release);
                                try self.emitTerminalOpen();
                            },
                            .rejected => return error.HandshakeRejected,
                            .text => |bytes| {
                                const line_ptr = if (line_framer) |*framer| framer else null;
                                try self.processGenericChunk(
                                    line_ptr,
                                    &input,
                                    bytes,
                                    item.no_reply,
                                    item.reply_id,
                                );
                            },
                            .binary => |bytes| {
                                const line_ptr = if (line_framer) |*framer| framer else null;
                                try self.processGenericChunk(
                                    line_ptr,
                                    &input,
                                    bytes,
                                    item.no_reply,
                                    item.reply_id,
                                );
                            },
                            .ping => |payload| {
                                if (payload.len > 125) return error.ProtocolError;
                                var pong_payload: [125]u8 = undefined;
                                @memcpy(pong_payload[0..payload.len], payload);
                                try self.publishTerminalWireFrame(10, pong_payload[0..payload.len]);
                            },
                            .pong => ping_sent = null,
                            .close => |payload| {
                                if (payload.len > 2) {
                                    const reason = payload[2..];
                                    if (reason.len != 0) self.freezeEOFReason(reason);
                                }
                                if (payload.len > 125) return error.ProtocolError;
                                var close_payload: [125]u8 = undefined;
                                @memcpy(close_payload[0..payload.len], payload);
                                try self.publishTerminalWireFrame(8, close_payload[0..payload.len]);
                                const line_ptr = if (line_framer) |*framer| framer else null;
                                try self.finishGenericLineFramer(line_ptr, &input);
                                return;
                            },
                        }
                    }
                },
                .send => |item| {
                    defer self.alloc.free(item.bytes);
                    try self.publishTerminalWireFrame(2, item.bytes);
                },
                .close => {
                    const line_ptr = if (line_framer) |*framer| framer else null;
                    try self.finishGenericLineFramer(line_ptr, &input);
                    if (try self.processTerminalCommand(command, &input, line_ptr)) return;
                },
                else => {
                    const line_ptr = if (line_framer) |*framer| framer else null;
                    if (try self.processTerminalCommand(command, &input, line_ptr)) return;
                },
            }
        }
        if (self.stopped.load(.acquire)) return error.StreamStopped;
        if (self.command_queue.isEOF() and self.command_queue.isEmpty()) return;
        if (!self.command_queue.isEmpty()) continue;
        if (self.command_wake.swap(false, .acq_rel)) continue;
        const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        const deadline = if (!self.welcome_ready.load(.acquire)) blk: {
            if (now >= handshake_deadline) return error.HandshakeTimeout;
            break :blk handshake_deadline;
        } else if (ping_sent) |sent| blk: {
            if (now >= sent + keepalive_ack_ns) return error.KeepaliveTimeout;
            break :blk sent + keepalive_ack_ns;
        } else if (now >= last_activity + keepalive_silence_ns) blk: {
            try self.publishTerminalWireFrame(9, &.{});
            ping_sent = now;
            break :blk now + keepalive_ack_ns;
        } else last_activity + keepalive_silence_ns;
        self.feed_event.waitTimeout(self.io, .{ .deadline = .{
            .clock = .awake,
            .raw = std.Io.Timestamp.fromNanoseconds(deadline),
        } }) catch |err| switch (err) {
            error.Timeout => continue,
            else => return err,
        };
    }
    return error.StreamStopped;
}

fn welcome(self: *Self, input: *DelimitedInput, bytes: []const u8) !void {
    try self.barrier('M', bytes, null);
    input.marker = self.marker[0..self.marker_len];
    self.welcome_ready.store(true, .release);
    if (self.tail.items.len != 0) {
        defer self.tail.clearRetainingCapacity();
        try input.feed(self.tail.items, self);
        try self.flushEffects();
        if (self.effect_error) |err| return err;
        if (!self.refresh_pending.swap(true, .acq_rel))
            try self.events.publish(&self.writer, "(:redraw)\n");
    }
}

fn receiveFed(self: *Self) !void {
    var client = try WebSocket.Client.init(
        self.alloc,
        self.io,
        self.host,
        self.path,
        self.protocol,
        max_native_message,
    );
    defer client.deinit();

    var input: DelimitedInput = .{ .alloc = self.alloc };
    defer input.pending.deinit(self.alloc);

    const started_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
    const handshake_deadline_ns = started_ns + handshake_timeout_ns;
    var opened = false;
    var last_activity_ns = started_ns;
    var ping_pending = false;
    var ping_sent_ns: i96 = 0;

    while (!self.feed_ready.load(.acquire)) {
        self.feed_event.reset();
        if (self.stopped.load(.acquire)) return error.StreamStopped;
        try self.checkRunning();
        if (self.feed_queue.isEOF()) return error.UnexpectedStreamEOF;
        const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        if (now >= handshake_deadline_ns) return error.HandshakeTimeout;

        if (self.feed_ready.load(.acquire)) break;
        self.feed_event.waitTimeout(
            self.io,
            .{ .deadline = .{
                .clock = .awake,
                .raw = std.Io.Timestamp.fromNanoseconds(handshake_deadline_ns),
            } },
        ) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
            else => |e| return e,
        };
    }
    if (self.feed_queue.isEOF()) return error.UnexpectedStreamEOF;
    try self.checkRunning();
    try self.emitBytes(":wire", client.request);

    while (true) {
        self.feed_event.reset();
        if (self.stopped.load(.acquire)) return error.StreamStopped;
        try self.checkRunning();
        const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        if (!opened and now >= handshake_deadline_ns) return error.HandshakeTimeout;

        while (self.feed_queue.pop()) |chunk| {
            defer self.alloc.free(chunk);
            var remaining = chunk;
            while (try client.next(&remaining)) |event| {
                switch (event) {
                    .opened => {
                        opened = true;
                        last_activity_ns = now;
                        try self.emitFrame(2, self.hello);
                    },
                    .rejected => return error.HandshakeRejected,
                    .text => return error.TextMessageUnsupported,
                    .binary => |bytes| {
                        if (input.marker.len == 0) {
                            try self.welcome(&input, bytes);
                        } else {
                            try input.feed(bytes, self);
                            try self.flushEffects();
                            if (self.effect_error) |err| return err;
                            if (!self.refresh_pending.swap(true, .acq_rel))
                                try self.events.publish(&self.writer, "(:redraw)\n");
                        }
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    },
                    .ping => |payload| {
                        if (payload.len > 125) return error.ProtocolError;
                        var pong_payload: [125]u8 = undefined;
                        @memcpy(pong_payload[0..payload.len], payload);
                        try self.emitFrame(10, pong_payload[0..payload.len]);
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    },
                    .pong => {
                        ping_pending = false;
                        ping_sent_ns = 0;
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    },
                    .close => |payload| {
                        if (payload.len > 2) {
                            const close_reason = payload[2..];
                            if (close_reason.len != 0) self.freezeEOFReason(close_reason);
                        }
                        if (payload.len > 125) return error.ProtocolError;
                        var close_payload: [125]u8 = undefined;
                        @memcpy(close_payload[0..payload.len], payload);
                        try self.emitFrame(8, close_payload[0..payload.len]);
                        return;
                    },
                }
            }
        }

        if (self.feed_queue.isEOF() and self.feed_queue.isEmpty()) {
            if (!opened) return error.UnexpectedStreamEOF;
            return;
        }

        if (opened) {
            const live_now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (ping_pending) {
                if (live_now - ping_sent_ns >= keepalive_ack_ns) {
                    try self.emitFrame(8, &.{});
                    return error.KeepaliveTimeout;
                }
            } else if (live_now - last_activity_ns >= keepalive_silence_ns) {
                var ping_payload = "rexel".*;
                try self.emitFrame(9, &ping_payload);
                ping_pending = true;
                ping_sent_ns = live_now;
            }
        }

        if (self.stopped.load(.acquire)) return error.StreamStopped;
        if (self.feed_queue.isEOF() and self.feed_queue.isEmpty()) {
            if (!opened) return error.UnexpectedStreamEOF;
            return;
        }
        const next_deadline_ns = if (!opened)
            handshake_deadline_ns
        else if (ping_pending)
            ping_sent_ns + keepalive_ack_ns
        else
            last_activity_ns + keepalive_silence_ns;
        self.feed_event.waitTimeout(
            self.io,
            .{ .deadline = .{
                .clock = .awake,
                .raw = std.Io.Timestamp.fromNanoseconds(next_deadline_ns),
            } },
        ) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
            else => |e| return e,
        };
    }
}

fn emitBytes(self: *Self, comptime tag: []const u8, bytes: []const u8) !void {
    const prefix = "(" ++ tag ++ " \"";
    const suffix = "\")\n";
    const encoder = std.base64.standard.Encoder;
    const len = encoder.calcSize(bytes.len);
    try self.encoded.resize(self.alloc, prefix.len + len + suffix.len);
    @memcpy(self.encoded.items[0..prefix.len], prefix);
    _ = encoder.encode(self.encoded.items[prefix.len..][0..len], bytes);
    @memcpy(self.encoded.items[prefix.len + len ..], suffix);
    try self.events.publish(&self.writer, self.encoded.items);
}

fn emitFrame(self: *Self, opcode: u8, payload: []u8) !void {
    var frame: std.Io.Writer.Allocating = .init(self.alloc);
    defer frame.deinit();
    try WebSocket.encode(self.io, &frame.writer, opcode, payload);
    try self.emitBytes(":wire", frame.written());
}

fn publishTerminalWireFrame(self: *Self, opcode: u8, payload: []u8) !void {
    var frame: std.Io.Writer.Allocating = .init(self.alloc);
    defer frame.deinit();
    try WebSocket.encode(self.io, &frame.writer, opcode, payload);
    try self.events.publishTerminalWire(&self.writer, frame.written());
}

fn barrier(
    self: *Self,
    comptime kind: u8,
    bytes: []const u8,
    wire_len: ?usize,
) !void {
    while (true) {
        try self.checkRunning();

        try self.owner.lock();
        if (self.stopped.load(.acquire)) {
            self.owner.unlock();
            return error.StreamStopped;
        }
        switch (self.handoff_phase.load(.acquire)) {
            .prepared => {
                self.owner.unlock();
                self.handoff_gate.waitUncancelable(self.io);
                continue;
            },
            .discarded => {
                self.owner.unlock();
                return error.StreamStopped;
            },
            .dormant, .committed => {},
        }

        self.ack.reset();
        self.awaiting_kind = kind;
        self.awaiting_ack.store(true, .release);
        self.owner.unlock();

        try self.emitBytes(if (kind == 'M') ":message" else ":control", bytes);
        try self.ack.wait(self.io);
        try self.checkRunning();

        try self.owner.lock();
        self.awaiting_ack.store(false, .release);
        if (wire_len) |len| self.applied += len;
        self.owner.unlock();
        return;
    }
}

fn vt(self: *Self, bytes: []const u8) !void {
    try self.vtWithPolicy(bytes, self.active_no_reply);
}

fn vtWithPolicy(self: *Self, bytes: []const u8, no_reply: bool) !void {
    self.active_no_reply = no_reply;
    self.reply_enabled = !no_reply;
    var pending = bytes;
    while (pending.len != 0) {
        const chunk = pending[0..@min(pending.len, parse_chunk_size)];

        while (true) {
            try self.checkRunning();
            try self.owner.lock();
            if (self.stopped.load(.acquire)) {
                self.owner.unlock();
                return error.StreamStopped;
            }

            switch (self.handoff_phase.load(.acquire)) {
                .prepared => {
                    self.owner.unlock();
                    self.handoff_gate.waitUncancelable(self.io);
                    continue;
                },
                .discarded => {
                    self.owner.unlock();
                    return error.StreamStopped;
                },
                .committed => {
                    const target = self.parser_target orelse {
                        self.owner.unlock();
                        return error.NativeHandoffTargetUnavailable;
                    };
                    self.handoff_inflight.store(true, .release);
                    self.owner.unlock();
                    defer self.handoff_inflight.store(false, .release);

                    var sink = NativeHandoff.CallbackSink{
                        .effect_context = @ptrCast(self),
                        .effect = &nativeEffectCallback,
                        .reply_context = if (self.protocol_mode == .generic)
                            @ptrCast(self)
                        else
                            null,
                        .reply = if (self.protocol_mode == .generic)
                            &nativeReplyCallback
                        else
                            null,
                    };
                    const payload = NativeHandoff.RawPayload{
                        .data = @ptrCast(chunk.ptr),
                        .len = chunk.len,
                        .callbacks = &sink,
                    };
                    if (!NativeHandoff.invoke(&target, &payload))
                        return error.NativeParserInvokeFailed;
                    self.applied += chunk.len;
                },
                .dormant => {
                    defer self.owner.unlock();
                    if (self.protocol_mode == .generic) {
                        var sink = NativeHandoff.CallbackSink{
                            .effect_context = @ptrCast(self),
                            .effect = &nativeEffectCallback,
                            .reply_context = @ptrCast(self),
                            .reply = &nativeReplyCallback,
                        };
                        self.owner.native_parser_sink = &sink;
                        defer self.owner.native_parser_sink = null;
                        self.owner.stream.nextSlice(chunk);
                        self.owner.stream.handler.flushControlMode();
                    } else {
                        self.owner.stream_effects = self;
                        defer self.owner.stream_effects = null;
                        self.owner.stream.nextSlice(chunk);
                        self.owner.stream.handler.flushControlMode();
                    }
                    self.applied += chunk.len;
                },
            }
            break;
        }
        pending = pending[chunk.len..];
    }
}

fn control(self: *Self, payload: []const u8, wire_len: usize) !void {
    try self.flushEffects();
    if (self.effect_error) |err| return err;
    if (self.protocol_mode == .rex) {
        try self.barrier('C', payload, wire_len);
    } else {
        const reply_id = self.allocateCommandId();
        try self.emitTerminalControl(reply_id, payload);
        self.applied += wire_len;
    }
}

fn nativeEffectCallback(
    context: *anyopaque,
    data: *const u8,
    len: usize,
) callconv(.c) bool {
    if (@intFromPtr(context) == 0 or @intFromPtr(data) == 0) return false;
    if (len < 2) return false;
    const self: *Self = @ptrCast(@alignCast(context));
    const bytes = @as([*]const u8, @ptrCast(data))[0..len];
    if (bytes[0] != '(' or bytes[len - 1] != ')') return false;
    if (self.protocol_mode == .generic)
        return self.appendGenericEffect(bytes);
    if (!self.appendNativeEffect(bytes[1 .. len - 1])) return false;
    return true;
}

fn appendGenericEffect(self: *Self, bytes: []const u8) bool {
    if (self.effect_error != null) return false;
    if (bytes.len > max_effects -| self.generic_effect_bytes) {
        self.effect_error = error.StreamEffectsTooLarge;
        return false;
    }
    const copy = self.alloc.dupe(u8, bytes) catch |err| {
        self.effect_error = err;
        return false;
    };
    self.generic_effects.append(self.alloc, .{ .effect = copy }) catch |err| {
        self.alloc.free(copy);
        self.effect_error = err;
        return false;
    };
    self.generic_effect_bytes += bytes.len;
    return true;
}

fn appendGenericReply(self: *Self, reply_id: u64, bytes: []const u8) bool {
    if (self.effect_error != null) return false;
    if (bytes.len > max_effects -| self.generic_effect_bytes) {
        self.effect_error = error.StreamEffectsTooLarge;
        return false;
    }
    const copy = self.alloc.dupe(u8, bytes) catch |err| {
        self.effect_error = err;
        return false;
    };
    self.generic_effects.append(self.alloc, .{ .reply = .{
        .reply_id = reply_id,
        .bytes = copy,
    } }) catch |err| {
        self.alloc.free(copy);
        self.effect_error = err;
        return false;
    };
    self.generic_effect_bytes += bytes.len;
    return true;
}

fn nativeReplyCallback(
    context: *anyopaque,
    data: *const u8,
    len: usize,
) callconv(.c) bool {
    if (@intFromPtr(context) == 0 or @intFromPtr(data) == 0) return false;
    const self: *Self = @ptrCast(@alignCast(context));
    if (self.stopped.load(.acquire) or !self.reply_enabled) return true;
    const bytes = @as([*]const u8, @ptrCast(data))[0..len];
    return self.appendGenericReply(self.active_reply_id, bytes);
}

fn appendNativeEffect(self: *Self, inner: []const u8) bool {
    if (self.effect_error != null) return false;
    const prefix = "(:effect ";
    const suffix = ")\n";
    if (prefix.len + inner.len + suffix.len >
        max_effects - @min(self.effects.items.len, max_effects))
    {
        self.effect_error = error.StreamEffectsTooLarge;
        return false;
    }

    const previous = self.effects.items.len;
    self.addEffectBytes(prefix) catch |err| {
        self.effects.shrinkRetainingCapacity(previous);
        self.effect_error = err;
        return false;
    };
    self.addEffectBytes(inner) catch |err| {
        self.effects.shrinkRetainingCapacity(previous);
        self.effect_error = err;
        return false;
    };
    self.addEffectBytes(suffix) catch |err| {
        self.effects.shrinkRetainingCapacity(previous);
        self.effect_error = err;
        return false;
    };
    return true;
}

fn flushEffects(self: *Self) !void {
    if (self.protocol_mode == .generic) {
        if (self.effects.items.len != 0) {
            try self.events.publish(&self.writer, self.effects.items);
            self.effects.clearRetainingCapacity();
        }
        while (self.generic_effects.items.len != 0) {
            const event = self.generic_effects.orderedRemove(0);
            switch (event) {
                .effect => |bytes| {
                    self.events.publishTerminalEffect(&self.writer, bytes) catch |err| {
                        self.alloc.free(bytes);
                        self.effect_error = err;
                        return err;
                    };
                    if (bytes.len <= self.generic_effect_bytes)
                        self.generic_effect_bytes -= bytes.len;
                    self.alloc.free(bytes);
                },
                .reply => |reply| {
                    const optional_id: ?u64 = if (reply.reply_id == 0)
                        null
                    else
                        reply.reply_id;
                    self.events.publishTerminalReply(
                        &self.writer,
                        optional_id,
                        reply.bytes,
                    ) catch |err| {
                        self.alloc.free(reply.bytes);
                        self.effect_error = err;
                        return err;
                    };
                    if (reply.bytes.len <= self.generic_effect_bytes)
                        self.generic_effect_bytes -= reply.bytes.len;
                    self.alloc.free(reply.bytes);
                },
            }
        }
        return;
    }

    if (self.effects.items.len == 0) return;
    try self.events.publish(&self.writer, self.effects.items);
    self.effects.clearRetainingCapacity();
}

pub fn effect(self: *Self, comptime func: []const u8, args: anytype) void {
    if (self.effect_error != null) return;
    const previous = self.effects.items.len;
    self.appendEffect(func, args) catch |err| {
        self.effects.shrinkRetainingCapacity(previous);
        self.effect_error = err;
    };
}

fn appendEffect(self: *Self, comptime func: []const u8, args: anytype) !void {
    try self.addEffectBytes("(:effect " ++ func);
    inline for (@typeInfo(@TypeOf(args)).@"struct".field_names) |name| {
        try self.addEffectBytes(" ");
        try self.appendEffectValue(@field(args, name));
    }
    try self.addEffectBytes(")\n");
}

fn appendEffectValue(self: *Self, value: anytype) !void {
    switch (@typeInfo(@TypeOf(value))) {
        .pointer => {
            try self.addEffectBytes("\"");
            for (@as([]const u8, value)) |byte| {
                switch (byte) {
                    '"' => try self.addEffectBytes("\\\""),
                    '\\' => try self.addEffectBytes("\\\\"),
                    '\n' => try self.addEffectBytes("\\012"),
                    '\r' => try self.addEffectBytes("\\015"),
                    else => try self.addEffectBytes(&.{byte}),
                }
            }
            try self.addEffectBytes("\"");
        },
        .optional => if (value) |v| try self.appendEffectValue(v) else try self.addEffectBytes("nil"),
        .int => {
            var buf: [48]u8 = undefined;
            try self.addEffectBytes(try std.fmt.bufPrint(&buf, "{}", .{value}));
        },
        else => @compileError("Unsupported terminal effect value"),
    }
}

fn addEffectBytes(self: *Self, bytes: []const u8) !void {
    if (bytes.len > max_effects - self.effects.items.len) return error.StreamEffectsTooLarge;
    try self.effects.appendSlice(self.alloc, bytes);
}

const FeedChunk = struct {
    bytes: []u8,
};

/// Bounded byte-and-slot FIFO for raw wire input fed by Emacs.
const FeedQueue = struct {
    alloc: Allocator,
    ring: RingQueue(FeedChunk, feed_queue_ring_capacity) = .{},
    bytes_used: std.atomic.Value(usize) = .init(0),
    eof: std.atomic.Value(bool) = .init(false),

    fn init(alloc: Allocator) FeedQueue {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *FeedQueue) void {
        while (self.pop()) |bytes| self.alloc.free(bytes);
    }

    fn isEOF(self: *FeedQueue) bool {
        return self.eof.load(.acquire);
    }

    fn signalEOF(self: *FeedQueue) void {
        self.eof.store(true, .release);
    }

    fn isEmpty(self: *FeedQueue) bool {
        return self.ring.isEmpty();
    }

    fn push(self: *FeedQueue, bytes: []const u8) !bool {
        if (bytes.len == 0) return true;
        if (self.eof.load(.acquire)) return false;
        if (bytes.len > feed_queue_bytes) return false;

        var used = self.bytes_used.load(.monotonic);
        while (true) {
            if (self.eof.load(.acquire)) return false;
            if (bytes.len > feed_queue_bytes - used) return false;
            if (self.bytes_used.cmpxchgWeak(used, used + bytes.len, .acq_rel, .monotonic)) |actual| {
                used = actual;
                continue;
            }
            break;
        }

        const chunk = self.alloc.dupe(u8, bytes) catch |err| {
            _ = self.bytes_used.fetchSub(bytes.len, .acq_rel);
            return err;
        };
        if (!self.ring.push(.{ .bytes = chunk })) {
            self.alloc.free(chunk);
            _ = self.bytes_used.fetchSub(bytes.len, .acq_rel);
            return false;
        }
        return true;
    }

    fn pop(self: *FeedQueue) ?[]u8 {
        const chunk = self.ring.pop() orelse return null;
        _ = self.bytes_used.fetchSub(chunk.bytes.len, .acq_rel);
        return chunk.bytes;
    }
};

const TerminalCommand = union(enum) {
    feed: struct {
        bytes: []u8,
        no_reply: bool,
        reply_id: u64,
        local: bool,
    },
    send: struct {
        bytes: []u8,
        reply_id: u64,
    },
    resize: struct {
        cols: u16,
        rows: u16,
        xpixel: u16,
        ypixel: u16,
        reply_id: u64,
    },
    snapshot: struct {
        reply_id: u64,
    },
    fence: struct {
        reply_id: u64,
    },
    close: struct {
        reason: []u8,
        reply_id: u64,
    },
};

const TerminalCommandQueue = struct {
    alloc: Allocator,
    ring: RingQueue(TerminalCommand, terminal_command_queue_ring_capacity) = .{},
    bytes_used: std.atomic.Value(usize) = .init(0),
    eof: std.atomic.Value(bool) = .init(false),

    fn init(alloc: Allocator) TerminalCommandQueue {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *TerminalCommandQueue) void {
        while (self.pop()) |command| {
            switch (command) {
                .feed => |item| self.alloc.free(item.bytes),
                .send => |item| self.alloc.free(item.bytes),
                .close => |close| if (close.reason.len != 0) self.alloc.free(close.reason),
                else => {},
            }
        }
    }

    fn isEOF(self: *TerminalCommandQueue) bool {
        return self.eof.load(.acquire);
    }

    fn signalEOF(self: *TerminalCommandQueue) void {
        self.eof.store(true, .release);
    }

    fn isEmpty(self: *TerminalCommandQueue) bool {
        return self.ring.isEmpty();
    }

    fn peek(self: *TerminalCommandQueue) ?TerminalCommand {
        const head = self.ring.head.load(.monotonic);
        if (!self.ring.slots[head].ready.load(.acquire)) return null;
        return self.ring.slots[head].item;
    }

    fn pushFeed(
        self: *TerminalCommandQueue,
        bytes: []const u8,
        no_reply: bool,
        reply_id: u64,
        local: bool,
    ) bool {
        if (bytes.len == 0) return true;
        if (bytes.len > feed_queue_bytes) return false;
        if (self.eof.load(.acquire)) return false;

        var used = self.bytes_used.load(.monotonic);
        while (true) {
            if (self.eof.load(.acquire)) return false;
            if (bytes.len > feed_queue_bytes -| used) return false;
            if (self.bytes_used.cmpxchgWeak(
                used,
                used + bytes.len,
                .acq_rel,
                .monotonic,
            )) |actual| {
                used = actual;
                continue;
            }
            break;
        }

        const copy = self.alloc.dupe(u8, bytes) catch |err| {
            std.log.warn("terminal command feed allocation failed: {s}", .{@errorName(err)});
            _ = self.bytes_used.fetchSub(bytes.len, .acq_rel);
            return false;
        };
        if (!self.ring.pushReserved(.{ .feed = .{
            .bytes = copy,
            .no_reply = no_reply,
            .reply_id = reply_id,
            .local = local,
        } }, 1)) {
            self.alloc.free(copy);
            _ = self.bytes_used.fetchSub(bytes.len, .acq_rel);
            return false;
        }
        return true;
    }

    fn pushSend(
        self: *TerminalCommandQueue,
        bytes: []const u8,
        reply_id: u64,
    ) bool {
        if (bytes.len == 0) return true;
        if (bytes.len > feed_queue_bytes) return false;
        if (self.eof.load(.acquire)) return false;

        var used = self.bytes_used.load(.monotonic);
        while (true) {
            if (self.eof.load(.acquire)) return false;
            if (bytes.len > feed_queue_bytes -| used) return false;
            if (self.bytes_used.cmpxchgWeak(
                used,
                used + bytes.len,
                .acq_rel,
                .monotonic,
            )) |actual| {
                used = actual;
                continue;
            }
            break;
        }

        const copy = self.alloc.dupe(u8, bytes) catch |err| {
            std.log.warn("terminal command send allocation failed: {s}", .{@errorName(err)});
            _ = self.bytes_used.fetchSub(bytes.len, .acq_rel);
            return false;
        };
        if (!self.ring.pushReserved(.{ .send = .{
            .bytes = copy,
            .reply_id = reply_id,
        } }, 1)) {
            self.alloc.free(copy);
            _ = self.bytes_used.fetchSub(bytes.len, .acq_rel);
            return false;
        }
        return true;
    }

    fn pushResize(
        self: *TerminalCommandQueue,
        cols: u16,
        rows: u16,
        xpixel: u16,
        ypixel: u16,
        reply_id: u64,
    ) bool {
        if (self.eof.load(.acquire)) return false;
        return self.ring.pushReserved(.{ .resize = .{
            .cols = cols,
            .rows = rows,
            .xpixel = xpixel,
            .ypixel = ypixel,
            .reply_id = reply_id,
        } }, 1);
    }

    fn pushSnapshot(self: *TerminalCommandQueue, reply_id: u64) bool {
        if (self.eof.load(.acquire)) return false;
        return self.ring.pushReserved(.{ .snapshot = .{ .reply_id = reply_id } }, 1);
    }

    fn pushFence(self: *TerminalCommandQueue, reply_id: u64) bool {
        if (self.eof.load(.acquire)) return false;
        return self.ring.pushReserved(.{ .fence = .{ .reply_id = reply_id } }, 1);
    }

    fn pushClose(
        self: *TerminalCommandQueue,
        reason: []const u8,
        reply_id: u64,
    ) bool {
        if (self.eof.load(.acquire)) return false;
        const copy: []u8 = if (reason.len == 0)
            &.{}
        else
            self.alloc.dupe(u8, reason) catch |err| {
                std.log.warn("terminal command close allocation failed: {s}", .{@errorName(err)});
                return false;
            };
        if (!self.ring.push(.{ .close = .{
            .reason = copy,
            .reply_id = reply_id,
        } })) {
            if (copy.len != 0) self.alloc.free(copy);
            return false;
        }
        return true;
    }

    fn pop(self: *TerminalCommandQueue) ?TerminalCommand {
        const command = self.ring.pop() orelse return null;
        switch (command) {
            .feed => |item| _ = self.bytes_used.fetchSub(item.bytes.len, .acq_rel),
            .send => |item| _ = self.bytes_used.fetchSub(item.bytes.len, .acq_rel),
            else => {},
        }
        return command;
    }
};

/// Keep only a partial marker/control record between reads. These bytes are
/// deliberately uncommitted: reconnect replays them from the last offset.
const DelimitedInput = struct {
    alloc: Allocator,
    marker: []const u8 = "",
    terminator: []const u8 = terminator,
    max_control: usize = max_control,
    pending: std.ArrayList(u8) = .empty,

    fn feed(self: *DelimitedInput, chunk: []const u8, sink: anytype) !void {
        const buffered_len = self.pending.items.len;
        var data = chunk;
        if (buffered_len != 0) {
            try self.pending.appendSlice(self.alloc, chunk);
            data = self.pending.items;
        }
        var offset: usize = 0;
        while (std.mem.indexOfPos(u8, data, offset, self.marker)) |marker_start| {
            try sink.vt(data[offset..marker_start]);
            const body = marker_start + self.marker.len;
            const end = std.mem.indexOfPos(u8, data, body, self.terminator) orelse {
                const partial = data[body..];
                var term_prefix: usize = 0;
                if (self.terminator.len != 0) {
                    var candidate: usize = @min(partial.len, self.terminator.len);
                    while (candidate != 0) : (candidate -= 1) {
                        if (std.mem.endsWith(u8, partial, self.terminator[0..candidate])) {
                            term_prefix = candidate;
                            break;
                        }
                    }
                }
                if (partial.len - term_prefix > self.max_control) return error.StreamControlTooLarge;
                try self.keep(data[marker_start..], buffered_len != 0);
                return;
            };
            if (end - body > self.max_control) return error.StreamControlTooLarge;
            offset = end + self.terminator.len;
            try sink.control(data[body..end], offset - marker_start);
        }
        const tail = data[offset..];
        var keep_len = @min(tail.len, self.marker.len - 1);
        while (keep_len > 0 and !std.mem.endsWith(u8, tail, self.marker[0..keep_len])) {
            keep_len -= 1;
        }
        try sink.vt(tail[0 .. tail.len - keep_len]);
        try self.keep(tail[tail.len - keep_len ..], buffered_len != 0);
    }

    fn keep(self: *DelimitedInput, tail: []const u8, aliases_pending: bool) !void {
        if (aliases_pending) {
            std.mem.copyForwards(u8, self.pending.items[0..tail.len], tail);
            self.pending.shrinkRetainingCapacity(tail.len);
        } else {
            self.pending.clearRetainingCapacity();
            try self.pending.appendSlice(self.alloc, tail);
        }
    }
};

test "split terminal controls across reads without committing partial bytes" {
    const Sink = struct {
        output: std.Io.Writer.Allocating,
        applied: usize = 0,
        fn vt(self: *@This(), bytes: []const u8) !void {
            self.applied += bytes.len;
            try self.output.writer.writeAll(bytes);
        }
        fn control(self: *@This(), bytes: []const u8, wire_len: usize) !void {
            self.applied += wire_len;
            try self.output.writer.print("[{s}]", .{bytes});
        }
    };
    const alloc = std.testing.allocator;
    const marker = "\x1b_rex1;42;";
    const wire = "before" ++ marker ++ "resize" ++ terminator ++ "after";
    for (0..wire.len + 1) |split| {
        var input: DelimitedInput = .{ .alloc = alloc, .marker = marker };
        defer input.pending.deinit(alloc);
        var sink: Sink = .{ .output = .init(alloc) };
        defer sink.output.deinit();
        try input.feed(wire[0..split], &sink);
        try std.testing.expectEqual(split, sink.applied + input.pending.items.len);
        try input.feed(wire[split..], &sink);
        try std.testing.expectEqual(wire.len, sink.applied);
        try std.testing.expectEqualStrings("before[resize]after", sink.output.written());
    }
}

test "generic delimited controls use custom markers across split reads" {
    const Sink = struct {
        output: std.Io.Writer.Allocating,
        applied: usize = 0,
        fn vt(self: *@This(), bytes: []const u8) !void {
            self.applied += bytes.len;
            try self.output.writer.writeAll(bytes);
        }
        fn control(self: *@This(), bytes: []const u8, wire_len: usize) !void {
            self.applied += wire_len;
            try self.output.writer.print("<{s}>", .{bytes});
        }
    };
    const alloc = std.testing.allocator;
    const marker = "<ctrl>";
    const end = "</ctrl>";
    const wire = "raw" ++ marker ++ "resize" ++ end ++ "tail";
    for (0..wire.len + 1) |split| {
        var input: DelimitedInput = .{
            .alloc = alloc,
            .marker = marker,
            .terminator = end,
            .max_control = 128,
        };
        defer input.pending.deinit(alloc);
        var sink: Sink = .{ .output = .init(alloc) };
        defer sink.output.deinit();
        try input.feed(wire[0..split], &sink);
        try std.testing.expectEqual(split, sink.applied + input.pending.items.len);
        try input.feed(wire[split..], &sink);
        try std.testing.expectEqual(wire.len, sink.applied);
        try std.testing.expectEqualStrings("raw<resize>tail", sink.output.written());
    }
}

test "split multibyte terminator respects custom control limit" {
    const Sink = struct {
        output: std.Io.Writer.Allocating,
        applied: usize = 0,
        fn vt(self: *@This(), bytes: []const u8) !void {
            self.applied += bytes.len;
            try self.output.writer.writeAll(bytes);
        }
        fn control(self: *@This(), bytes: []const u8, wire_len: usize) !void {
            self.applied += wire_len;
            try std.testing.expectEqual(@as(usize, max_control), bytes.len);
            try self.output.writer.writeAll("[control]");
        }
    };
    const alloc = std.testing.allocator;
    const marker = "<ctl>";
    const end = "</ctl>";
    const wire_len = marker.len + max_control + end.len + "tail".len;
    const wire = try alloc.alloc(u8, wire_len);
    defer alloc.free(wire);
    @memcpy(wire[0..marker.len], marker);
    @memset(wire[marker.len .. marker.len + max_control], 'x');
    @memcpy(wire[marker.len + max_control ..][0..end.len], end);
    @memcpy(wire[wire_len - "tail".len ..], "tail");

    for (0..wire.len + 1) |split| {
        var input: DelimitedInput = .{
            .alloc = alloc,
            .marker = marker,
            .terminator = end,
            .max_control = max_control,
        };
        defer input.pending.deinit(alloc);
        var sink: Sink = .{ .output = .init(alloc) };
        defer sink.output.deinit();
        try input.feed(wire[0..split], &sink);
        try input.feed(wire[split..], &sink);
        try std.testing.expectEqual(wire.len, sink.applied);
        try std.testing.expectEqualStrings("[control]tail", sink.output.written());
    }
}

test "ordered generic fed commands preserve feed policy and barriers" {
    const alloc = std.testing.allocator;
    var queue = TerminalCommandQueue.init(alloc);
    defer queue.deinit();

    try std.testing.expect(queue.pushFeed("raw-output", true, 41, false));
    try std.testing.expect(queue.pushResize(100, 30, 800, 480, 42));
    try std.testing.expect(queue.pushSnapshot(43));
    try std.testing.expect(queue.pushFence(44));
    try std.testing.expect(queue.pushSend("outbound", 45));
    try std.testing.expect(queue.pushClose("worker closed", 46));

    const feed_command = queue.pop() orelse return error.ExpectedFeedCommand;
    switch (feed_command) {
        .feed => |item| {
            defer alloc.free(item.bytes);
            try std.testing.expectEqualStrings("raw-output", item.bytes);
            try std.testing.expect(item.no_reply);
            try std.testing.expectEqual(@as(u64, 41), item.reply_id);
        },
        else => return error.ExpectedFeedCommand,
    }

    const resize = queue.pop() orelse return error.ExpectedResizeCommand;
    switch (resize) {
        .resize => |item| {
            try std.testing.expectEqual(@as(u16, 100), item.cols);
            try std.testing.expectEqual(@as(u16, 30), item.rows);
            try std.testing.expectEqual(@as(u16, 800), item.xpixel);
            try std.testing.expectEqual(@as(u16, 480), item.ypixel);
            try std.testing.expectEqual(@as(u64, 42), item.reply_id);
        },
        else => return error.ExpectedResizeCommand,
    }

    const snapshot = queue.pop() orelse return error.ExpectedSnapshotCommand;
    switch (snapshot) {
        .snapshot => |item| try std.testing.expectEqual(@as(u64, 43), item.reply_id),
        else => return error.ExpectedSnapshotCommand,
    }

    const fence = queue.pop() orelse return error.ExpectedFenceCommand;
    switch (fence) {
        .fence => |item| try std.testing.expectEqual(@as(u64, 44), item.reply_id),
        else => return error.ExpectedFenceCommand,
    }

    const send = queue.pop() orelse return error.ExpectedSendCommand;
    switch (send) {
        .send => |item| {
            defer alloc.free(item.bytes);
            try std.testing.expectEqualStrings("outbound", item.bytes);
            try std.testing.expectEqual(@as(u64, 45), item.reply_id);
        },
        else => return error.ExpectedSendCommand,
    }

    const close = queue.pop() orelse return error.ExpectedCloseCommand;
    switch (close) {
        .close => |item| {
            defer if (item.reason.len != 0) alloc.free(item.reason);
            try std.testing.expectEqualStrings("worker closed", item.reason);
            try std.testing.expectEqual(@as(u64, 46), item.reply_id);
        },
        else => return error.ExpectedCloseCommand,
    }

    try std.testing.expect(queue.isEmpty());
}

test "generic command queue reserves close slot under feed pressure" {
    const alloc = std.testing.allocator;
    var queue = TerminalCommandQueue.init(alloc);
    defer queue.deinit();

    var byte: [1]u8 = .{'x'};
    var accepted: usize = 0;
    while (accepted < terminal_command_queue_slots) {
        if (!queue.pushFeed(&byte, false, @intCast(accepted + 1), false)) break;
        accepted += 1;
    }
    try std.testing.expectEqual(@as(usize, terminal_command_queue_slots - 1), accepted);

    try std.testing.expect(queue.pushClose("eof", 900));
    queue.signalEOF();
    try std.testing.expect(!(queue.pushFeed(&byte, false, 901, false)));

    var drained: usize = 0;
    while (queue.pop()) |command| {
        switch (command) {
            .feed => |item| {
                defer alloc.free(item.bytes);
                drained += 1;
            },
            .close => |item| {
                defer if (item.reason.len != 0) alloc.free(item.reason);
                try std.testing.expectEqualStrings("eof", item.reason);
                try std.testing.expectEqual(@as(u64, 900), item.reply_id);
            },
            else => return error.UnexpectedReservedCommand,
        }
    }
    try std.testing.expectEqual(@as(usize, terminal_command_queue_slots - 1), drained);
}

test "fed queue drains accepted chunks after EOF" {
    const alloc = std.testing.allocator;
    var queue = FeedQueue.init(alloc);
    defer queue.deinit();

    try std.testing.expect(try queue.push("hello"));
    try std.testing.expect(try queue.push("world"));
    queue.signalEOF();
    try std.testing.expect(!(try queue.push("late")));

    const first = queue.pop() orelse unreachable;
    defer alloc.free(first);
    try std.testing.expectEqualStrings("hello", first);
    const second = queue.pop() orelse unreachable;
    defer alloc.free(second);
    try std.testing.expectEqualStrings("world", second);
    try std.testing.expect(queue.isEOF());
    try std.testing.expect(queue.isEmpty());
    try std.testing.expect(queue.pop() == null);
}

test "snapshot tail is parsed through the same DelimitedInput" {
    const Sink = struct {
        output: std.Io.Writer.Allocating,
        applied: usize = 0,
        fn vt(self: *@This(), bytes: []const u8) !void {
            self.applied += bytes.len;
            try self.output.writer.writeAll(bytes);
        }
        fn control(self: *@This(), bytes: []const u8, wire_len: usize) !void {
            self.applied += wire_len;
            try self.output.writer.print("[{s}]", .{bytes});
        }
    };
    const alloc = std.testing.allocator;
    const marker = "\x1b_rex1;42;";
    const tail = "native" ++ marker ++ "tail-resize" ++ terminator ++ "suffix";
    var input: DelimitedInput = .{ .alloc = alloc, .marker = marker };
    defer input.pending.deinit(alloc);
    var sink: Sink = .{ .output = .init(alloc) };
    defer sink.output.deinit();

    try input.feed(tail, &sink);
    try std.testing.expectEqual(tail.len, sink.applied);
    try std.testing.expectEqualStrings("native[tail-resize]suffix", sink.output.written());
}

test "overlong controls are rejected without VT credit in same or split messages" {
    const Sink = struct {
        output: std.Io.Writer.Allocating,
        applied: usize = 0,
        fn vt(self: *@This(), bytes: []const u8) !void {
            self.applied += bytes.len;
            try self.output.writer.writeAll(bytes);
        }
        fn control(self: *@This(), bytes: []const u8, wire_len: usize) !void {
            self.applied += wire_len;
            try self.output.writer.print("[{s}]", .{bytes});
        }
    };
    const alloc = std.testing.allocator;
    const marker = "\x1b_rex1;42;";
    for (0..2) |variant| {
        const terminated = variant != 0;
        const record_len = "before".len + marker.len + max_control + 1 +
            (if (terminated) terminator.len else 0);
        const record = try alloc.alloc(u8, record_len);
        defer alloc.free(record);
        @memcpy(record[0.."before".len], "before");
        @memcpy(record["before".len..][0..marker.len], marker);
        @memset(record["before".len + marker.len ..][0 .. max_control + 1], 'x');
        if (terminated) {
            @memcpy(record[record_len - terminator.len ..], terminator);
        }

        for ([_]usize{
            0,
            "before".len,
            "before".len + marker.len,
            "before".len + marker.len + max_control,
            record.len - 1,
            record.len,
        }) |split| {
            var input: DelimitedInput = .{ .alloc = alloc, .marker = marker };
            defer input.pending.deinit(alloc);
            var sink: Sink = .{ .output = .init(alloc) };
            defer sink.output.deinit();

            var first_error: ?anyerror = null;
            input.feed(record[0..split], &sink) catch |err| {
                first_error = err;
            };
            if (first_error) |err| {
                try std.testing.expect(err == error.StreamControlTooLarge);
                try std.testing.expectEqual(@as(usize, "before".len), sink.applied);
                continue;
            }

            try std.testing.expectError(
                error.StreamControlTooLarge,
                input.feed(record[split..], &sink),
            );
            try std.testing.expectEqual(@as(usize, "before".len), sink.applied);
        }
    }
}

test "maximum length terminal control accepts a split terminator" {
    const Sink = struct {
        applied: usize = 0,
        fn vt(_: *@This(), bytes: []const u8) !void {
            try std.testing.expectEqual(@as(usize, 0), bytes.len);
        }
        fn control(self: *@This(), body: []const u8, wire_len: usize) !void {
            try std.testing.expectEqual(@as(usize, max_control), body.len);
            self.applied += wire_len;
        }
    };
    const alloc = std.testing.allocator;
    const marker = "\x1b_rex1;42;";
    const record = try alloc.alloc(u8, marker.len + max_control + terminator.len);
    defer alloc.free(record);
    @memcpy(record[0..marker.len], marker);
    @memset(record[marker.len .. record.len - terminator.len], 'x');
    @memcpy(record[record.len - terminator.len ..], terminator);

    for ([_]usize{ record.len - 2, record.len - 1, record.len }) |split| {
        var input: DelimitedInput = .{ .alloc = alloc, .marker = marker };
        defer input.pending.deinit(alloc);
        var sink: Sink = .{};
        try input.feed(record[0..split], &sink);
        try input.feed(record[split..], &sink);
        try std.testing.expectEqual(record.len, sink.applied);
    }
}

test "fed queue enforces slot and byte bounds" {
    const alloc = std.testing.allocator;
    var queue = FeedQueue.init(alloc);
    defer queue.deinit();

    var slot: [1]u8 = .{'x'};
    for (0..feed_queue_slots) |_| {
        try std.testing.expect(try queue.push(&slot));
    }
    try std.testing.expect(!(try queue.push(&slot)));
    while (queue.pop()) |chunk| alloc.free(chunk);

    const giant = try alloc.alloc(u8, feed_queue_bytes + 1);
    defer alloc.free(giant);
    try std.testing.expect(!(try queue.push(giant)));
}
