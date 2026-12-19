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
const max_feed_reason = 512;
const keepalive_silence_ns: i96 = 30 * std.time.ns_per_s;
const keepalive_ack_ns: i96 = 10 * std.time.ns_per_s;
const handshake_timeout_ns: i96 = 5 * std.time.ns_per_s;

const StreamMode = enum {
    direct,
    fed,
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
port: u16,
host: []u8,
tcp_host: []u8,
pipe_name: []u8,
path: []u8,
protocol: []u8,
hello: []u8,
mode: StreamMode,
feed_queue: FeedQueue = undefined,
feed_event: std.Io.Event = .unset,
feed_ready: std.atomic.Value(bool) = .init(false),
tail: std.ArrayList(u8) = .empty,
refcount: RefCount(Self) = .init(2),
stopped: std.atomic.Value(bool) = .init(false),
refresh_pending: std.atomic.Value(bool) = .init(false),
awaiting_ack: std.atomic.Value(bool) = .init(false),
awaiting_kind: u8 = 0,
ack: std.Io.Event = .unset,
eof_reason_mutex: std.Io.Mutex = .init,
eof_reason: [max_feed_reason]u8 = undefined,
eof_reason_len: usize = 0,
eof_reason_published: bool = false,
marker: [max_marker]u8 = undefined,
marker_len: usize = 0,
effects: std.ArrayList(u8) = .empty,
effect_error: ?anyerror = null,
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
    self.* = .{
        .owner = owner,
        .alloc = alloc,
        .io = owner.io,
        .writer = writer,
        .events = events,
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
    };
    self.feed_queue = .init(alloc);
    owner.refcount.retain();
    errdefer owner.refcount.release();
    const thread = try std.Thread.spawn(.{}, run, .{self});
    thread.detach();
    return self;
}

pub fn destroy(self: *Self) void {
    const alloc = self.alloc;
    if (self.parser_target) |target| target.release(target.context);
    self.parser_target = null;
    if (self.host.len != 0) alloc.free(self.host);
    if (self.tcp_host.len != 0) alloc.free(self.tcp_host);
    if (self.pipe_name.len != 0) alloc.free(self.pipe_name);
    alloc.free(self.path);
    alloc.free(self.protocol);
    alloc.free(self.hello);
    self.tail.deinit(alloc);
    self.effects.deinit(alloc);
    self.encoded.deinit(alloc);
    self.feed_queue.deinit();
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
    self.awaiting_ack.store(false, .release);
    self.handoff_phase.store(.discarded, .release);
    self.handoff_gate.release(self.io);
    self.ack.set(self.io);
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

pub fn feedReady(self: *Self) void {
    if (self.mode != .fed) return;
    if (self.stopped.load(.acquire) or self.feed_queue.isEOF()) return;
    self.feed_ready.store(true, .release);
    self.feed_event.set(self.io);
}

pub fn feedEOF(self: *Self, reason: []const u8) void {
    if (self.stopped.load(.acquire)) return;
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
    if (!self.welcome_ready.load(.acquire) or self.marker_len == 0) {
        return error.HandoffUnavailable;
    }
    if (self.awaiting_ack.load(.acquire)) return error.HandoffUnavailable;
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
    if (self.awaiting_ack.load(.acquire) or self.handoff_inflight.load(.acquire)) {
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
    if ((self.mode == .fed and self.feed_queue.isEOF()) or self.eof_reason_published) {
        if (self.eofReason()) |eof_reason| reason = eof_reason;
    }
    self.events.finishStream(&self.writer, self.applied, reason);
}

fn receive(self: *Self) !void {
    try self.checkRunning();
    if (self.mode == .direct) {
        if (self.tcp_host.len != 0) {
            try self.receiveGeneric(.{ .tcp = .{
                .host = self.tcp_host,
                .port = self.port,
            } });
        } else if (self.pipe_name.len != 0) {
            try self.receiveGeneric(.{ .named_pipe = self.pipe_name });
        } else {
            return error.InvalidTransportEndpoint;
        }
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
        null,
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

fn welcome(self: *Self, input: *DelimitedInput, bytes: []const u8) !void {
    try self.barrier('M', bytes, null);
    input.marker = self.marker[0..self.marker_len];
    self.welcome_ready.store(true, .release);
    if (self.tail.items.len != 0) {
        defer self.tail.clearRetainingCapacity();
        try input.feed(self.tail.items, self);
        try self.flushEffects();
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
        try self.checkRunning();
        if (self.feed_queue.isEOF()) return error.UnexpectedStreamEOF;
        const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        if (now >= handshake_deadline_ns) return error.HandshakeTimeout;

        self.feed_event.reset();
        if (self.feed_ready.load(.acquire)) break;
        self.feed_event.waitTimeout(
            self.io,
            .{ .duration = .{
                .clock = .awake,
                .raw = std.Io.Duration.fromMilliseconds(250),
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
        try self.checkRunning();
        const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        if (!opened and now >= handshake_deadline_ns) return error.HandshakeTimeout;

        self.feed_event.reset();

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

        self.feed_event.waitTimeout(
            self.io,
            .{ .duration = .{
                .clock = .awake,
                .raw = std.Io.Duration.fromMilliseconds(250),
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
                        .reply_context = null,
                        .reply = null,
                    };
                    const payload = NativeHandoff.RawPayload{
                        .data = @ptrCast(chunk.ptr),
                        .len = chunk.len,
                        .callbacks = &sink,
                    };
                    if (!NativeHandoff.invoke(&target, &payload))
                        return error.NativeParserInvokeFailed;
                    self.applied += chunk.len;
                    if (self.effect_error) |err| return err;
                },
                .dormant => {
                    defer self.owner.unlock();
                    self.owner.stream_effects = self;
                    defer self.owner.stream_effects = null;
                    self.owner.stream.nextSlice(chunk);
                    self.owner.stream.handler.flushControlMode();
                    self.applied += chunk.len;
                    if (self.effect_error) |err| return err;
                },
            }
            break;
        }
        pending = pending[chunk.len..];
    }
}

fn control(self: *Self, payload: []const u8, wire_len: usize) !void {
    try self.flushEffects();
    try self.barrier('C', payload, wire_len);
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
    if (!self.appendNativeEffect(bytes[1 .. len - 1])) return false;
    return true;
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

/// Keep only a partial marker/control record between reads. These bytes are
/// deliberately uncommitted: reconnect replays them from the last offset.
const DelimitedInput = struct {
    alloc: Allocator,
    marker: []const u8 = "",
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
            const end = std.mem.indexOfPos(u8, data, body, terminator) orelse {
                const partial = data[body..];
                const st_prefix: usize = @intFromBool(std.mem.endsWith(u8, partial, terminator[0..1]));
                if (partial.len - st_prefix > max_control) return error.StreamControlTooLarge;
                try self.keep(data[marker_start..], buffered_len != 0);
                return;
            };
            if (end - body > max_control) return error.StreamControlTooLarge;
            offset = end + terminator.len;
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
