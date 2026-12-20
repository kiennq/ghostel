const std = @import("std");

const Allocator = std.mem.Allocator;
const emacs = @import("emacs");
const GenericFraming = @import("GenericFraming.zig");
const GenericTransport = @import("GenericTransport.zig");
const NativeProcess = @import("NativeProcess.zig");
const RefCount = @import("RefCount.zig").RefCount;
const RingQueue = @import("RingQueue.zig").RingQueue;
const WebSocket = @import("WebSocket.zig");

pub const max_message = 64 * 1024 * 1024;
const max_pending = max_message;
const send_queue_slots = 64;
const send_queue_ring_capacity = send_queue_slots + 1;
const send_queue_bytes = max_message;
const feed_queue_slots = 64;
const feed_queue_ring_capacity = feed_queue_slots + 1;
const max_reason = 512;

const Self = @This();

pub const Endpoint = union(enum) {
    tcp: struct {
        host: []const u8,
        port: u16,
    },
    named_pipe: []const u8,
    fed,
};

const Event = union(enum) {
    open,
    message: struct {
        opcode: u8,
        payload: []u8,
    },
    control: []u8,
    close: struct {
        status: ?u16,
        reason: []u8,
    },
    wire: []u8,
};

const Delivery = union(enum) {
    open,
    message: struct {
        opcode: u8,
        payload: []u8,
    },
    control: []u8,
    close: struct {
        status: ?u16,
        reason: []u8,
    },
    wire: []u8,
    ended,
    idle,
};

const EventQueue = struct {
    alloc: Allocator,
    io: std.Io,
    writer: ?NativeProcess.EventWriter,
    mutex: std.Io.Mutex = .init,
    space: std.Io.Event = .unset,
    backpressure_waiting: std.Io.Event = .unset,
    pending: std.ArrayList(Event) = .empty,
    pending_bytes: usize = 0,
    pending_limit: usize = max_pending,
    notified: bool = false,
    closed: bool = false,
    finished: bool = false,
    draining: bool = false,
    ended_taken: bool = false,

    fn init(alloc: Allocator, io: std.Io, writer: ?NativeProcess.EventWriter) EventQueue {
        return .{
            .alloc = alloc,
            .io = io,
            .writer = writer,
        };
    }

    fn deinit(self: *EventQueue) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.pending.items) |event| eventFree(self.alloc, event);
        self.pending.deinit(self.alloc);
    }

    fn stop(self: *EventQueue) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        for (self.pending.items) |event| eventFree(self.alloc, event);
        self.pending.clearRetainingCapacity();
        self.pending_bytes = 0;
        self.mutex.unlock(self.io);
        self.space.set(self.io);
    }

    fn finish(self: *EventQueue) void {
        self.mutex.lockUncancelable(self.io);
        if (self.finished) {
            self.mutex.unlock(self.io);
            return;
        }
        self.finished = true;
        self.closed = true;
        const wake = !self.notified;
        self.notified = true;
        self.mutex.unlock(self.io);
        self.space.set(self.io);
        if (wake) {
            if (self.writer) |*writer| {
                writer.write("!") catch |err| {
                    std.log.debug("raw connection event pipe wake failed: {s}", .{@errorName(err)});
                };
            }
        }
    }

    fn publishOpen(self: *EventQueue) !void {
        try self.publish(.open);
    }

    fn publishMessage(self: *EventQueue, opcode: u8, payload: []const u8) !void {
        if (payload.len > max_message) return error.MessageTooLarge;
        const copy = try self.alloc.dupe(u8, payload);
        errdefer self.alloc.free(copy);
        try self.publish(.{
            .message = .{
                .opcode = opcode,
                .payload = copy,
            },
        });
    }

    fn publishControl(self: *EventQueue, payload: []const u8) !void {
        if (payload.len > max_message) return error.MessageTooLarge;
        const copy = try self.alloc.dupe(u8, payload);
        errdefer self.alloc.free(copy);
        try self.publish(.{ .control = copy });
    }

    fn publishClose(self: *EventQueue, status: ?u16, reason: []const u8) !void {
        const copy = if (reason.len == 0)
            try self.alloc.dupe(u8, "")
        else
            try self.alloc.dupe(u8, reason);
        errdefer self.alloc.free(copy);
        try self.publish(.{
            .close = .{
                .status = status,
                .reason = copy,
            },
        });
    }

    fn publishWire(self: *EventQueue, frame: []const u8) !void {
        if (frame.len > max_message) return error.MessageTooLarge;
        const copy = try self.alloc.dupe(u8, frame);
        errdefer self.alloc.free(copy);
        try self.publish(.{ .wire = copy });
    }

    fn publish(self: *EventQueue, event: Event) !void {
        const bytes = eventBytes(event);
        if (bytes > self.pending_limit) return error.RawEventTooLarge;

        while (true) {
            self.space.reset();
            self.mutex.lockUncancelable(self.io);
            if (self.closed) {
                self.mutex.unlock(self.io);
                return error.RawEventQueueClosed;
            }
            if (bytes > self.pending_limit -| self.pending_bytes) {
                self.mutex.unlock(self.io);
                self.backpressure_waiting.set(self.io);
                self.space.wait(self.io) catch |err| {
                    self.backpressure_waiting.reset();
                    return err;
                };
                self.backpressure_waiting.reset();
                continue;
            }
            try self.pending.append(self.alloc, event);
            self.pending_bytes += bytes;
            const wake = !self.notified;
            self.notified = true;
            self.mutex.unlock(self.io);
            if (wake) {
                if (self.writer) |*writer| {
                    writer.write("!") catch |err| {
                        std.log.debug("raw connection event pipe wake failed: {s}", .{@errorName(err)});
                    };
                }
            }
            return;
        }
    }

    fn take(self: *EventQueue) Delivery {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending.items.len != 0) {
            const event = self.pending.orderedRemove(0);
            self.pending_bytes -= eventBytes(event);
            self.space.set(self.io);
            if (self.pending.items.len == 0) self.notified = false;
            return switch (event) {
                .open => .open,
                .message => |message| .{
                    .message = .{
                        .opcode = message.opcode,
                        .payload = message.payload,
                    },
                },
                .control => |payload| .{ .control = payload },
                .close => |close| .{
                    .close = .{
                        .status = close.status,
                        .reason = close.reason,
                    },
                },
                .wire => |wire| .{ .wire = wire },
            };
        }
        self.notified = false;
        if (self.closed and !self.ended_taken) {
            self.ended_taken = true;
            return .ended;
        }
        return .idle;
    }

    fn drain(self: *EventQueue, env: emacs.Env, callback: emacs.Value, pipe_ended: bool) !void {
        if (self.draining) return;
        self.draining = true;
        defer self.draining = false;

        while (true) {
            switch (self.take()) {
                .open => {
                    _ = env.funcall(callback, &env.makeValues(.{emacs.sym.@":open"}));
                    try env.checkNonLocalExit();
                },
                .message => |message| {
                    const payload = env.makeUnibyteString(message.payload);
                    _ = env.funcall(callback, &env.makeValues(.{
                        emacs.sym.@":message",
                        message.opcode,
                        payload,
                    }));
                    self.alloc.free(message.payload);
                    try env.checkNonLocalExit();
                },
                .control => |payload| {
                    const bytes = env.makeUnibyteString(payload);
                    _ = env.funcall(callback, &env.makeValues(.{
                        emacs.sym.@":control",
                        bytes,
                    }));
                    self.alloc.free(payload);
                    try env.checkNonLocalExit();
                },
                .close => |close| {
                    const reason = if (close.reason.len == 0)
                        env.nil()
                    else
                        env.makeString(close.reason);
                    _ = env.funcall(callback, &env.makeValues(.{
                        emacs.sym.@":close",
                        close.status,
                        reason,
                    }));
                    self.alloc.free(close.reason);
                    try env.checkNonLocalExit();
                },
                .wire => |wire| {
                    const payload = env.makeUnibyteString(wire);
                    _ = env.funcall(callback, &env.makeValues(.{
                        emacs.sym.@":wire",
                        payload,
                    }));
                    self.alloc.free(wire);
                    try env.checkNonLocalExit();
                },
                .ended => {
                    _ = env.funcall(callback, &env.makeValues(.{emacs.sym.@":ended"}));
                    return env.checkNonLocalExit();
                },
                .idle => {
                    if (pipe_ended) {
                        _ = env.funcall(callback, &env.makeValues(.{emacs.sym.@":ended"}));
                        return env.checkNonLocalExit();
                    }
                    return;
                },
            }
        }
    }
};

const FeedChunk = struct {
    bytes: []u8,
};

const FeedQueue = struct {
    alloc: Allocator,
    ring: RingQueue(FeedChunk, feed_queue_ring_capacity) = .{},
    bytes_used: std.atomic.Value(usize) = .init(0),
    eof: std.atomic.Value(bool) = .init(false),

    fn init(alloc: Allocator) FeedQueue {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *FeedQueue) void {
        while (self.pop()) |chunk| self.alloc.free(chunk);
    }

    fn push(self: *FeedQueue, bytes: []const u8) bool {
        if (bytes.len == 0) return true;
        if (bytes.len > max_message) return false;
        if (self.eof.load(.acquire)) return false;
        var used = self.bytes_used.load(.monotonic);
        while (true) {
            if (self.eof.load(.acquire)) return false;
            if (bytes.len > max_message -| used) return false;
            if (self.bytes_used.cmpxchgWeak(used, used + bytes.len, .acq_rel, .monotonic)) |actual| {
                used = actual;
                continue;
            }
            break;
        }
        const copy = self.alloc.dupe(u8, bytes) catch |err| {
            _ = self.bytes_used.fetchSub(bytes.len, .acq_rel);
            std.log.debug("raw connection feed allocation failed: {s}", .{@errorName(err)});
            return false;
        };
        if (!self.ring.push(.{ .bytes = copy })) {
            self.alloc.free(copy);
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

    fn isEOF(self: *FeedQueue) bool {
        return self.eof.load(.acquire);
    }

    fn signalEOF(self: *FeedQueue) void {
        self.eof.store(true, .release);
    }

    fn isEmpty(self: *FeedQueue) bool {
        return self.ring.isEmpty();
    }
};

const SendChunk = struct {
    frame: []u8,
};

const SendQueue = struct {
    alloc: Allocator,
    ring: RingQueue(SendChunk, send_queue_ring_capacity) = .{},
    bytes_used: std.atomic.Value(usize) = .init(0),

    fn init(alloc: Allocator) SendQueue {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *SendQueue) void {
        while (self.pop()) |frame| self.alloc.free(frame);
    }

    fn push(self: *SendQueue, frame: []const u8) bool {
        if (frame.len > send_queue_bytes) return false;
        var used = self.bytes_used.load(.monotonic);
        while (true) {
            if (frame.len > send_queue_bytes -| used) return false;
            if (self.bytes_used.cmpxchgWeak(used, used + frame.len, .acq_rel, .monotonic)) |actual| {
                used = actual;
                continue;
            }
            break;
        }
        const copy = self.alloc.dupe(u8, frame) catch |err| {
            _ = self.bytes_used.fetchSub(frame.len, .acq_rel);
            std.log.debug("raw connection send queue allocation failed: {s}", .{@errorName(err)});
            return false;
        };
        if (!self.ring.push(.{ .frame = copy })) {
            self.alloc.free(copy);
            _ = self.bytes_used.fetchSub(frame.len, .acq_rel);
            return false;
        }
        return true;
    }

    fn pop(self: *SendQueue) ?[]u8 {
        const chunk = self.ring.pop() orelse return null;
        _ = self.bytes_used.fetchSub(chunk.frame.len, .acq_rel);
        return chunk.frame;
    }

    fn isEmpty(self: *SendQueue) bool {
        return self.ring.isEmpty();
    }
};

alloc: Allocator,
io: std.Io,
writer: NativeProcess.EventWriter,
events: EventQueue,
endpoint: Endpoint,
host: []u8,
path: []u8,
protocol: []u8,
framing: GenericFraming.Kind,
line_separator: []u8,
line_max_length: usize,
feed_queue: FeedQueue,
send_queue: SendQueue,
feed_event: std.Io.Event = .unset,
direct_wake: ?GenericTransport.Wake = null,
feed_ready: std.atomic.Value(bool) = .init(false),
stopped: std.atomic.Value(bool) = .init(false),
handle_released: std.atomic.Value(bool) = .init(false),
explicit_close: std.atomic.Value(bool) = .init(false),
close_requested: std.atomic.Value(bool) = .init(false),
send_requested: std.atomic.Value(bool) = .init(false),
close_frame: std.ArrayList(u8) = .empty,
refcount: RefCount(Self) = .init(2),
eof_reason: [max_reason]u8 = undefined,
eof_reason_len: usize = 0,
eof_reason_published: bool = false,

pub fn start(
    alloc: Allocator,
    io: std.Io,
    endpoint: Endpoint,
    host: []const u8,
    path: []const u8,
    protocol: []const u8,
    framing: GenericFraming.Config,
    writer: NativeProcess.EventWriter,
) !*Self {
    const self = try alloc.create(Self);
    errdefer alloc.destroy(self);
    const owned_host = try alloc.dupe(u8, host);
    errdefer alloc.free(owned_host);
    const owned_path = try alloc.dupe(u8, path);
    errdefer alloc.free(owned_path);
    const owned_protocol = try alloc.dupe(u8, protocol);
    errdefer alloc.free(owned_protocol);

    const framing_kind: GenericFraming.Kind = switch (framing) {
        .raw => .raw,
        .lines => .lines,
        .websocket => .websocket,
    };
    var line_separator: []u8 = &.{};
    var line_max_length: usize = GenericFraming.default_line_max_length;
    switch (framing) {
        .lines => |lines| {
            if (lines.separator.len == 0) return error.EmptyLineSeparator;
            if (lines.max_length == 0) return error.InvalidLineLengthLimit;
            line_separator = try alloc.dupe(u8, lines.separator);
            line_max_length = lines.max_length;
        },
        .raw, .websocket => {},
    }
    errdefer if (line_separator.len != 0) alloc.free(line_separator);

    var owned_endpoint = endpoint;
    switch (owned_endpoint) {
        .tcp => |*tcp| {
            const copy = try alloc.dupe(u8, tcp.host);
            tcp.host = copy;
        },
        .named_pipe => |name| {
            const copy = try alloc.dupe(u8, name);
            owned_endpoint = .{ .named_pipe = copy };
        },
        .fed => {},
    }
    errdefer switch (owned_endpoint) {
        .tcp => |tcp| alloc.free(tcp.host),
        .named_pipe => |name| alloc.free(name),
        .fed => {},
    };

    var wake: ?GenericTransport.Wake = null;
    if (endpoint != .fed) wake = try GenericTransport.Wake.init();
    errdefer if (wake) |*w| w.deinit();

    self.* = .{
        .alloc = alloc,
        .io = io,
        .writer = writer,
        .events = EventQueue.init(alloc, io, writer),
        .endpoint = owned_endpoint,
        .host = owned_host,
        .path = owned_path,
        .protocol = owned_protocol,
        .framing = framing_kind,
        .line_separator = line_separator,
        .line_max_length = line_max_length,
        .feed_queue = FeedQueue.init(alloc),
        .send_queue = SendQueue.init(alloc),
        .direct_wake = wake,
    };
    const thread = try std.Thread.spawn(.{}, run, .{self});
    thread.detach();
    return self;
}

pub fn finalize(raw: ?*anyopaque) callconv(.c) void {
    const self: *Self = @ptrCast(@alignCast(raw orelse return));
    self.stop();
    self.refcount.release();
}

pub fn destroy(self: *Self) void {
    if (self.direct_wake) |*wake| wake.deinit();
    self.events.deinit();
    self.feed_queue.deinit();
    self.send_queue.deinit();
    self.close_frame.deinit(self.alloc);
    self.alloc.free(self.host);
    self.alloc.free(self.path);
    self.alloc.free(self.protocol);
    if (self.line_separator.len != 0) self.alloc.free(self.line_separator);
    switch (self.endpoint) {
        .tcp => |tcp| self.alloc.free(tcp.host),
        .named_pipe => |name| self.alloc.free(name),
        .fed => {},
    }
    self.alloc.destroy(self);
}

pub fn stop(self: *Self) void {
    if (self.stopped.swap(true, .acq_rel)) return;
    self.explicit_close.store(true, .release);
    self.events.stop();
    self.feed_queue.signalEOF();
    self.signalWake();
    self.releaseHandle();
}

fn releaseHandle(self: *Self) void {
    if (self.handle_released.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
        self.refcount.release();
    }
}

pub fn feedReady(self: *Self) void {
    self.feed_ready.store(true, .release);
    self.feed_event.set(self.io);
}

pub fn feed(self: *Self, bytes: []const u8) bool {
    if (self.stopped.load(.acquire) or self.feed_queue.isEOF()) return false;
    if (!self.feed_queue.push(bytes)) {
        self.feed_queue.signalEOF();
        self.feed_event.set(self.io);
        return false;
    }
    self.feed_event.set(self.io);
    return true;
}

pub fn feedEOF(self: *Self, reason: []const u8) void {
    if (self.stopped.load(.acquire)) return;
    if (reason.len != 0 and !self.eof_reason_published) {
        self.eof_reason_len = @min(reason.len, max_reason);
        @memcpy(self.eof_reason[0..self.eof_reason_len], reason[0..self.eof_reason_len]);
        self.eof_reason_published = true;
    }
    self.feed_queue.signalEOF();
    self.feed_event.set(self.io);
}

fn signalWake(self: *Self) void {
    if (self.direct_wake) |*wake| wake.set();
    self.feed_event.set(self.io);
}

pub fn send(self: *Self, opcode: u8, payload: []const u8) !bool {
    if (payload.len > max_message) return error.WebSocketMessageTooLarge;
    if (self.framing != .websocket) {
        if (self.send_queue.push(payload)) {
            self.send_requested.store(true, .release);
            self.signalWake();
            return true;
        }
        return false;
    }
    if (opcode >= 8 and payload.len > 125) return error.ControlFrameTooLong;
    const copy = try self.alloc.dupe(u8, payload);
    defer self.alloc.free(copy);
    var frame: std.Io.Writer.Allocating = .init(self.alloc);
    defer frame.deinit();
    try WebSocket.encode(self.io, &frame.writer, opcode, copy);
    if (self.send_queue.push(frame.written())) {
        self.send_requested.store(true, .release);
        self.signalWake();
        return true;
    }
    return false;
}

pub fn closeWithStatus(self: *Self, status: ?u16, reason: []const u8) !void {
    if (status) |code| {
        if (self.framing != .websocket) {
            switch (self.endpoint) {
                .tcp, .named_pipe => self.explicit_close.store(true, .release),
                .fed => {},
            }
            self.close_requested.store(true, .release);
            self.signalWake();
            return;
        }
        var payload: [125]u8 = undefined;
        var payload_len: usize = 0;
        if (code != 1005 and code != 1006) {
            payload_len = 2;
            std.mem.writeInt(u16, payload[0..2], code, .big);
            if (reason.len != 0) {
                const reason_len = @min(reason.len, 123);
                @memcpy(payload[2..][0..reason_len], reason[0..reason_len]);
                payload_len += reason_len;
            }
        }
        var frame: std.Io.Writer.Allocating = .init(self.alloc);
        defer frame.deinit();
        try WebSocket.encode(self.io, &frame.writer, 8, payload[0..payload_len]);
        try self.close_frame.resize(self.alloc, frame.written().len);
        @memcpy(self.close_frame.items, frame.written());
        switch (self.endpoint) {
            .tcp, .named_pipe => self.explicit_close.store(true, .release),
            .fed => {},
        }
        self.close_requested.store(true, .release);
        self.signalWake();
    } else {
        self.stop();
    }
}

pub fn drain(self: *Self, env: emacs.Env, callback: emacs.Value, pipe_ended: bool) !void {
    try self.events.drain(env, callback, pipe_ended);
}

fn eofReason(self: *const Self) []const u8 {
    if (!self.eof_reason_published) return "";
    return self.eof_reason[0..self.eof_reason_len];
}

fn run(self: *Self) void {
    defer self.refcount.release();
    defer self.writer.close();
    defer self.events.finish();
    self.writer.onThreadEnter();
    defer NativeProcess.EventWriter.onThreadExit();

    switch (self.endpoint) {
        .tcp => |tcp| {
            const endpoint = GenericTransport.Endpoint{ .tcp = .{
                .host = tcp.host,
                .port = tcp.port,
            } };
            if (self.framing == .websocket) {
                self.runDirect(endpoint);
            } else {
                self.runDirectFraming(endpoint);
            }
        },
        .named_pipe => |name| {
            const endpoint = GenericTransport.Endpoint{ .named_pipe = name };
            if (self.framing == .websocket) {
                self.runDirect(endpoint);
            } else {
                self.runDirectFraming(endpoint);
            }
        },
        .fed => if (self.framing == .websocket)
            self.runFed()
        else
            self.runFedFraming(),
    }
}

fn runDirectFraming(self: *Self, endpoint: GenericTransport.Endpoint) void {
    var transport = GenericTransport.open(
        self.io,
        endpoint,
        &self.stopped,
        if (self.direct_wake) |*wake| wake else null,
    ) catch |err| {
        if (!self.explicit_close.load(.acquire)) {
            self.events.publishClose(null, @errorName(err)) catch {};
            self.events.finish();
        }
        return;
    };
    defer transport.deinit(self.io);

    if (self.explicit_close.load(.acquire)) return;
    self.events.publishOpen() catch |err| {
        std.log.warn("raw connection open event rejected: {s}", .{@errorName(err)});
        self.events.finish();
        return;
    };

    var line_framer: ?GenericFraming.LineFramer = null;
    if (self.framing == .lines) {
        line_framer = GenericFraming.LineFramer.init(
            self.alloc,
            self.line_separator,
            self.line_max_length,
        ) catch |err| {
            self.events.publishClose(null, @errorName(err)) catch {};
            self.events.finish();
            return;
        };
    }
    defer if (line_framer) |*framer| framer.deinit();

    while (!self.stopped.load(.acquire)) {
        if (self.direct_wake) |*wake| wake.reset();
        if (self.close_requested.load(.acquire)) {
            self.flushCloseGeneric(&transport);
            return;
        }

        var sent = false;
        while (self.send_queue.pop()) |frame| {
            sent = true;
            defer self.alloc.free(frame);
            const deadline = std.Io.Timestamp.now(self.io, .awake).nanoseconds +
                std.time.ns_per_s;
            transport.sendAllDeadline(
                self.io,
                &self.stopped,
                frame,
                deadline,
                if (self.direct_wake) |*wake| wake else null,
            ) catch |err| {
                if (!self.explicit_close.load(.acquire)) {
                    self.events.publishClose(null, @errorName(err)) catch {};
                    self.events.finish();
                }
                return;
            };
        }
        if (sent) continue;
        var receive_buffer: [64 * 1024]u8 = undefined;
        const read_result = transport.readOnceDeadline(
            self.io,
            &self.stopped,
            &receive_buffer,
            null,
            if (self.direct_wake) |*wake| wake else null,
        ) catch |err| {
            if (!self.explicit_close.load(.acquire)) {
                self.events.publishClose(null, @errorName(err)) catch {};
                self.events.finish();
            }
            return;
        };

        switch (read_result) {
            .data => |count| {
                const bytes = receive_buffer[0..count];
                if (line_framer) |*framer| {
                    framer.feed(bytes) catch |err| {
                        self.events.publishClose(null, @errorName(err)) catch {};
                        self.events.finish();
                        return;
                    };
                    while (true) {
                        const line = framer.takeLine() catch |err| {
                            self.events.publishClose(null, @errorName(err)) catch {};
                            self.events.finish();
                            return;
                        };
                        const payload = line orelse break;
                        {
                            self.events.publishMessage(2, payload) catch |err| {
                                std.log.warn("raw connection line event rejected: {s}", .{@errorName(err)});
                                self.events.finish();
                                self.alloc.free(payload);
                                return;
                            };
                            self.alloc.free(payload);
                        }
                    }
                } else {
                    self.events.publishMessage(2, bytes) catch |err| {
                        std.log.warn("raw connection data event rejected: {s}", .{@errorName(err)});
                        self.events.finish();
                        return;
                    };
                }
            },
            .would_block => continue,
            .eof => {
                if (line_framer) |*framer| {
                    const final_line = framer.finish() catch |err| {
                        if (!self.explicit_close.load(.acquire)) {
                            self.events.publishClose(null, @errorName(err)) catch {};
                            self.events.finish();
                        }
                        return;
                    };
                    if (final_line) |payload| {
                        self.events.publishMessage(2, payload) catch |err| {
                            std.log.warn("raw connection final line event rejected: {s}", .{@errorName(err)});
                            self.alloc.free(payload);
                            self.events.finish();
                            return;
                        };
                        self.alloc.free(payload);
                    }
                }
                if (!self.explicit_close.load(.acquire)) {
                    self.events.publishClose(null, "EOF") catch {};
                    self.events.finish();
                }
                return;
            },
        }
    }
}

fn flushCloseGeneric(
    self: *Self,
    transport: *GenericTransport.Transport,
) void {
    const deadline = std.Io.Timestamp.now(self.io, .awake).nanoseconds +
        std.time.ns_per_s;
    while (self.send_queue.pop()) |frame| {
        defer self.alloc.free(frame);
        if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline) break;
        transport.sendAllDeadline(
            self.io,
            &self.stopped,
            frame,
            deadline,
            if (self.direct_wake) |*wake| wake else null,
        ) catch break;
    }
    self.events.finish();
}

fn runFedFraming(self: *Self) void {
    while (!self.feed_ready.load(.acquire)) {
        self.feed_event.reset();
        if (self.stopped.load(.acquire) or
            self.explicit_close.load(.acquire) or
            self.close_requested.load(.acquire))
        {
            if (self.close_requested.load(.acquire)) {
                self.flushCloseFed();
            }
            return;
        }
        if (self.feed_queue.isEOF()) {
            const reason = if (self.eofReason().len != 0) self.eofReason() else "EOF";
            self.events.publishClose(null, reason) catch {};
            self.events.finish();
            return;
        }
        if (self.feed_ready.load(.acquire)) break;
        self.feed_event.wait(self.io) catch |err| switch (err) {
            error.Canceled => return,
            else => return,
        };
    }

    self.events.publishOpen() catch |err| {
        std.log.warn("raw connection open event rejected: {s}", .{@errorName(err)});
        self.events.finish();
        return;
    };

    var line_framer: ?GenericFraming.LineFramer = null;
    if (self.framing == .lines) {
        line_framer = GenericFraming.LineFramer.init(
            self.alloc,
            self.line_separator,
            self.line_max_length,
        ) catch |err| {
            self.events.publishClose(null, @errorName(err)) catch {};
            self.events.finish();
            return;
        };
    }
    defer if (line_framer) |*framer| framer.deinit();

    while (!self.stopped.load(.acquire) and !self.explicit_close.load(.acquire)) {
        self.feed_event.reset();
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }

        while (self.send_queue.pop()) |frame| {
            defer self.alloc.free(frame);
            self.events.publishWire(frame) catch |err| {
                std.log.warn("raw connection send wire event rejected: {s}", .{@errorName(err)});
            };
        }

        while (self.feed_queue.pop()) |chunk| {
            defer self.alloc.free(chunk);
            if (line_framer) |*framer| {
                framer.feed(chunk) catch |err| {
                    self.events.publishClose(null, @errorName(err)) catch {};
                    self.events.finish();
                    return;
                };
                while (true) {
                    const line = framer.takeLine() catch |err| {
                        self.events.publishClose(null, @errorName(err)) catch {};
                        self.events.finish();
                        return;
                    };
                    const payload = line orelse break;
                    {
                        self.events.publishMessage(2, payload) catch |err| {
                            std.log.warn("raw connection line event rejected: {s}", .{@errorName(err)});
                            self.events.finish();
                            self.alloc.free(payload);
                            return;
                        };
                        self.alloc.free(payload);
                    }
                }
            } else {
                self.events.publishMessage(2, chunk) catch |err| {
                    std.log.warn("raw connection data event rejected: {s}", .{@errorName(err)});
                    self.events.finish();
                    return;
                };
            }
        }

        if (self.stopped.load(.acquire) or self.explicit_close.load(.acquire)) return;
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }
        while (self.send_queue.pop()) |frame| {
            defer self.alloc.free(frame);
            self.events.publishWire(frame) catch |err| {
                std.log.warn("raw connection send wire event rejected: {s}", .{@errorName(err)});
            };
        }
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }
        if (self.feed_queue.isEOF() and self.feed_queue.isEmpty()) {
            if (line_framer) |*framer| {
                const final_line = framer.finish() catch |err| {
                    if (!self.explicit_close.load(.acquire)) {
                        self.events.publishClose(null, @errorName(err)) catch {};
                        self.events.finish();
                    }
                    return;
                };
                if (final_line) |payload| {
                    self.events.publishMessage(2, payload) catch |err| {
                        std.log.warn("raw connection final line event rejected: {s}", .{@errorName(err)});
                        self.alloc.free(payload);
                        self.events.finish();
                        return;
                    };
                    self.alloc.free(payload);
                }
            }
            const reason = if (self.eofReason().len != 0) self.eofReason() else "EOF";
            if (!self.explicit_close.load(.acquire)) {
                self.events.publishClose(null, reason) catch {};
                self.events.finish();
            }
            return;
        }
        self.feed_event.wait(self.io) catch |err| switch (err) {
            error.Canceled => return,
            else => return,
        };
    }
}

fn runDirect(self: *Self, endpoint: GenericTransport.Endpoint) void {
    switch (WebSocket.Connection.open(
        self.alloc,
        self.io,
        endpoint,
        self.host,
        self.path,
        self.protocol,
        max_message,
        &self.stopped,
        &self.close_requested,
        &self.send_requested,
        if (self.direct_wake) |*wake| wake else null,
    ) catch |err| {
        if (!self.explicit_close.load(.acquire)) {
            self.events.publishClose(null, @errorName(err)) catch {};
            self.events.finish();
        }
        return;
    }) {
        .rejected => |status| {
            if (self.explicit_close.load(.acquire)) return;
            var reason_buf: [16]u8 = undefined;
            const reason = std.fmt.bufPrint(&reason_buf, "HTTP {d}", .{status}) catch "HTTP rejection";
            self.events.publishClose(status, reason) catch {};
            self.events.finish();
        },
        .opened => |socket| {
            defer socket.deinit();
            if (self.explicit_close.load(.acquire)) return;
            self.events.publishOpen() catch |err| {
                std.log.warn("raw connection open event rejected: {s}", .{@errorName(err)});
                self.events.finish();
                return;
            };

            while (!self.stopped.load(.acquire)) {
                if (self.close_requested.load(.acquire)) {
                    self.flushCloseDirect(socket);
                    return;
                }

                while (self.send_queue.pop()) |frame| {
                    defer self.alloc.free(frame);
                    socket.sendEncoded(frame) catch |err| {
                        if (!self.explicit_close.load(.acquire)) {
                            self.events.publishClose(null, @errorName(err)) catch {};
                            self.events.finish();
                        }
                        return;
                    };
                }

                const event = socket.next() catch |err| {
                    if (!self.explicit_close.load(.acquire)) {
                        self.events.publishClose(null, @errorName(err)) catch {};
                        self.events.finish();
                    }
                    return;
                };
                if (event) |e| switch (e) {
                    .text => |payload| self.events.publishMessage(1, payload) catch |err| {
                        std.log.warn("raw connection text event rejected: {s}", .{@errorName(err)});
                        self.events.finish();
                        return;
                    },
                    .binary => |payload| self.events.publishMessage(2, payload) catch |err| {
                        std.log.warn("raw connection binary event rejected: {s}", .{@errorName(err)});
                        self.events.finish();
                        return;
                    },
                    .yield => continue,
                    .ping, .pong => {},
                    .close => |payload| {
                        if (self.explicit_close.load(.acquire)) return;
                        const status = if (payload.len == 0)
                            @as(?u16, 1005)
                        else
                            @as(?u16, std.mem.readInt(u16, payload[0..2], .big));
                        const reason = if (payload.len > 2) payload[2..] else "";
                        self.events.publishClose(status, reason) catch {};
                        self.events.finish();
                        return;
                    },
                } else {
                    if (self.close_requested.load(.acquire)) {
                        self.flushCloseDirect(socket);
                        return;
                    }
                    if (!self.explicit_close.load(.acquire)) {
                        self.events.publishClose(null, "EOF") catch {};
                        self.events.finish();
                    }
                    return;
                }
            }
        },
    }
}

fn flushCloseDirect(self: *Self, socket: *WebSocket.Connection) void {
    const deadline = std.Io.Timestamp.now(self.io, .awake).nanoseconds + std.time.ns_per_s;
    while (self.send_queue.pop()) |frame| {
        defer self.alloc.free(frame);
        if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline) break;
        socket.sendEncoded(frame) catch break;
    }
    if (self.close_frame.items.len != 0 and
        std.Io.Timestamp.now(self.io, .awake).nanoseconds < deadline)
    {
        socket.sendEncoded(self.close_frame.items) catch {};
    }
    self.events.finish();
}

fn flushCloseFed(self: *Self) void {
    while (self.send_queue.pop()) |frame| {
        defer self.alloc.free(frame);
        self.events.publishWire(frame) catch {};
    }
    if (self.close_frame.items.len != 0) {
        self.events.publishWire(self.close_frame.items) catch {};
    }
    self.events.finish();
}

fn runFed(self: *Self) void {
    var codec = WebSocket.Client.init(
        self.alloc,
        self.io,
        self.host,
        self.path,
        self.protocol,
        max_message,
    ) catch |err| {
        if (!self.explicit_close.load(.acquire)) {
            self.events.publishClose(null, @errorName(err)) catch {};
            self.events.finish();
        }
        return;
    };
    defer codec.deinit();

    const feed_started_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
    const fed_handshake_deadline_ns =
        feed_started_ns + GenericTransport.handshake_timeout_ns;

    while (!self.feed_ready.load(.acquire)) {
        self.feed_event.reset();
        if (self.stopped.load(.acquire)) return;
        if (self.explicit_close.load(.acquire)) return;
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }
        if (self.feed_queue.isEOF()) {
            const reason = if (self.eofReason().len != 0) self.eofReason() else "EOF";
            self.events.publishClose(null, reason) catch {};
            self.events.finish();
            return;
        }
        if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= fed_handshake_deadline_ns) {
            self.events.publishClose(null, "HandshakeTimeout") catch {};
            self.events.finish();
            return;
        }
        if (self.feed_ready.load(.acquire)) break;
        self.feed_event.waitTimeout(
            self.io,
            .{ .deadline = .{
                .clock = .awake,
                .raw = std.Io.Timestamp.fromNanoseconds(fed_handshake_deadline_ns),
            } },
        ) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
            else => return,
        };
    }
    if (self.feed_queue.isEOF()) {
        const reason = if (self.eofReason().len != 0) self.eofReason() else "EOF";
        self.events.publishClose(null, reason) catch {};
        self.events.finish();
        return;
    }

    self.events.publishWire(codec.request) catch |err| {
        std.log.warn("raw connection wire event rejected: {s}", .{@errorName(err)});
        self.events.finish();
        return;
    };

    var opened = false;
    var last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
    var ping_pending = false;
    var ping_sent_ns: i96 = 0;
    const handshake_deadline_ns = last_activity_ns + GenericTransport.handshake_timeout_ns;

    while (!self.explicit_close.load(.acquire)) {
        self.feed_event.reset();
        if (self.stopped.load(.acquire) or self.explicit_close.load(.acquire)) return;
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }

        while (self.send_queue.pop()) |frame| {
            defer self.alloc.free(frame);
            self.events.publishWire(frame) catch |err| {
                std.log.warn("raw connection send wire event rejected: {s}", .{@errorName(err)});
            };
        }

        if (self.feed_queue.isEOF() and self.feed_queue.isEmpty()) {
            const reason = if (self.eofReason().len != 0) self.eofReason() else "EOF";
            self.events.publishClose(null, reason) catch {};
            self.events.finish();
            return;
        }

        while (self.feed_queue.pop()) |chunk| {
            defer self.alloc.free(chunk);
            var remaining = chunk;
            while (codec.next(&remaining) catch |err| {
                if (!self.explicit_close.load(.acquire)) {
                    self.events.publishClose(null, @errorName(err)) catch {};
                    self.events.finish();
                }
                return;
            }) |event| {
                switch (event) {
                    .opened => {
                        opened = true;
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                        self.events.publishOpen() catch |err| {
                            std.log.warn("raw connection open event rejected: {s}", .{@errorName(err)});
                            self.events.finish();
                            return;
                        };
                    },
                    .rejected => |status| {
                        var reason_buf: [16]u8 = undefined;
                        const reason = std.fmt.bufPrint(&reason_buf, "HTTP {d}", .{status}) catch "HTTP rejection";
                        self.events.publishClose(status, reason) catch {};
                        self.events.finish();
                        return;
                    },
                    .text => |payload| {
                        self.events.publishMessage(1, payload) catch |err| {
                            std.log.warn("raw connection text event rejected: {s}", .{@errorName(err)});
                            self.events.finish();
                            return;
                        };
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    },
                    .binary => |payload| {
                        self.events.publishMessage(2, payload) catch |err| {
                            std.log.warn("raw connection binary event rejected: {s}", .{@errorName(err)});
                            self.events.finish();
                            return;
                        };
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    },
                    .ping => |payload| {
                        if (payload.len <= 125) {
                            var copy: [125]u8 = undefined;
                            @memcpy(copy[0..payload.len], payload);
                            var frame: std.Io.Writer.Allocating = .init(self.alloc);
                            defer frame.deinit();
                            WebSocket.encode(self.io, &frame.writer, 10, copy[0..payload.len]) catch |err| {
                                std.log.warn("raw connection pong encode failed: {s}", .{@errorName(err)});
                                continue;
                            };
                            self.events.publishWire(frame.written()) catch {};
                        }
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    },
                    .pong => {
                        ping_pending = false;
                        ping_sent_ns = 0;
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    },
                    .close => |payload| {
                        var copy: [125]u8 = undefined;
                        @memcpy(copy[0..payload.len], payload);
                        var frame: std.Io.Writer.Allocating = .init(self.alloc);
                        defer frame.deinit();
                        WebSocket.encode(self.io, &frame.writer, 8, copy[0..payload.len]) catch {};
                        self.events.publishWire(frame.written()) catch {};
                        const status = if (payload.len == 0)
                            @as(?u16, 1005)
                        else
                            @as(?u16, std.mem.readInt(u16, payload[0..2], .big));
                        const reason = if (payload.len > 2) payload[2..] else "";
                        self.events.publishClose(status, reason) catch {};
                        self.events.finish();
                        return;
                    },
                }
            }
        }

        if (!opened) {
            if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= handshake_deadline_ns) {
                self.events.publishClose(null, "HandshakeTimeout") catch {};
                self.events.finish();
                return;
            }
        } else {
            const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (ping_pending) {
                if (now - ping_sent_ns >= 10 * std.time.ns_per_s) {
                    self.events.publishClose(null, "KeepaliveTimeout") catch {};
                    self.events.finish();
                    return;
                }
            } else if (now - last_activity_ns >= 30 * std.time.ns_per_s) {
                var ping_payload = "rexel".*;
                var frame: std.Io.Writer.Allocating = .init(self.alloc);
                defer frame.deinit();
                WebSocket.encode(self.io, &frame.writer, 9, &ping_payload) catch {};
                self.events.publishWire(frame.written()) catch {};
                ping_pending = true;
                ping_sent_ns = now;
            }
        }

        if (self.stopped.load(.acquire) or self.explicit_close.load(.acquire)) return;
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }
        while (self.send_queue.pop()) |frame| {
            defer self.alloc.free(frame);
            self.events.publishWire(frame) catch |err| {
                std.log.warn("raw connection send wire event rejected: {s}", .{@errorName(err)});
            };
        }
        if (self.feed_queue.isEOF() and self.feed_queue.isEmpty()) {
            const reason = if (self.eofReason().len != 0) self.eofReason() else "EOF";
            self.events.publishClose(null, reason) catch {};
            self.events.finish();
            return;
        }

        const fed_next_deadline_ns = if (!opened)
            handshake_deadline_ns
        else if (ping_pending)
            ping_sent_ns + 10 * std.time.ns_per_s
        else
            last_activity_ns + 30 * std.time.ns_per_s;
        self.feed_event.waitTimeout(
            self.io,
            .{ .deadline = .{
                .clock = .awake,
                .raw = std.Io.Timestamp.fromNanoseconds(fed_next_deadline_ns),
            } },
        ) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return,
            else => return,
        };
    }
}

fn eventBytes(event: Event) usize {
    return switch (event) {
        .open => 1,
        .message => |message| message.payload.len,
        .control => |payload| payload.len,
        .close => |close| close.reason.len,
        .wire => |wire| wire.len,
    };
}

fn eventFree(alloc: Allocator, event: Event) void {
    switch (event) {
        .open => {},
        .message => |message| alloc.free(message.payload),
        .control => |payload| alloc.free(payload),
        .close => |close| alloc.free(close.reason),
        .wire => |wire| alloc.free(wire),
    }
}

test "message event queue backpressure rearms on take" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var queue = EventQueue.init(
        std.testing.allocator,
        threaded.io(),
        null,
    );
    defer queue.deinit();
    queue.pending_limit = 4;

    try queue.publishWire("1234");

    var started: std.Io.Event = .unset;
    var published: std.Io.Event = .unset;
    var succeeded: std.atomic.Value(bool) = .init(false);
    const Publisher = struct {
        fn run(
            event_queue: *EventQueue,
            io: std.Io,
            started_event: *std.Io.Event,
            done: *std.Io.Event,
            succeeded_result: *std.atomic.Value(bool),
        ) void {
            started_event.set(io);
            event_queue.publishWire("x") catch |err| {
                std.log.debug("test event queue publish failed: {s}", .{@errorName(err)});
                done.set(io);
                return;
            };
            succeeded_result.store(true, .release);
            done.set(io);
        }
    };
    const thread = try std.Thread.spawn(.{}, Publisher.run, .{
        &queue,
        threaded.io(),
        &started,
        &published,
        &succeeded,
    });

    try started.wait(threaded.io());
    try queue.backpressure_waiting.waitTimeout(
        threaded.io(),
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromMilliseconds(1000),
        } },
    );

    switch (queue.take()) {
        .wire => |wire| {
            try std.testing.expectEqualStrings("1234", wire);
            std.testing.allocator.free(wire);
        },
        else => return error.ExpectedWireEvent,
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

    switch (queue.take()) {
        .wire => |wire| {
            try std.testing.expectEqualStrings("x", wire);
            std.testing.allocator.free(wire);
        },
        else => return error.ExpectedBackpressureEvent,
    }
    queue.stop();
}

test "message event queue stop unblocks backpressure" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var queue = EventQueue.init(
        std.testing.allocator,
        threaded.io(),
        null,
    );
    defer queue.deinit();
    queue.pending_limit = 1;
    try queue.publishWire("a");

    var started: std.Io.Event = .unset;
    var finished: std.Io.Event = .unset;
    var closed: std.atomic.Value(bool) = .init(false);
    const Publisher = struct {
        fn run(
            event_queue: *EventQueue,
            io: std.Io,
            started_event: *std.Io.Event,
            done: *std.Io.Event,
            closed_result: *std.atomic.Value(bool),
        ) void {
            started_event.set(io);
            const accepted = event_queue.publishWire("b");
            if (accepted) |_| {} else |err| {
                closed_result.store(err == error.RawEventQueueClosed, .release);
            }
            done.set(io);
        }
    };
    const thread = try std.Thread.spawn(.{}, Publisher.run, .{
        &queue,
        threaded.io(),
        &started,
        &finished,
        &closed,
    });
    try started.wait(threaded.io());
    try queue.backpressure_waiting.waitTimeout(
        threaded.io(),
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromMilliseconds(1000),
        } },
    );
    queue.stop();
    try finished.waitTimeout(
        threaded.io(),
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromMilliseconds(1000),
        } },
    );
    thread.join();
    try std.testing.expect(closed.load(.acquire));
}
