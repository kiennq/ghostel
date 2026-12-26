const std = @import("std");

const websocket = @import("websocket").client;
const GenericTransport = @import("GenericTransport.zig");

const Allocator = std.mem.Allocator;

const handshake_max_header_len: usize = 16 * 1024;

pub const Event = union(enum) {
    opened,
    rejected: u16,
    text: []const u8,
    binary: []const u8,
    ping: []const u8,
    pong: []const u8,
    close: []const u8,
};

pub const Client = struct {
    allocator: Allocator,
    request: []const u8,
    key: [24]u8,
    protocol: [128]u8,
    protocol_len: usize,
    max_message: usize,
    handler: websocket.FrameHandler,
    handshake_complete: bool,
    closed: bool,
    handshake_buffer: [handshake_max_header_len]u8,
    handshake_len: usize,
    handshake_parser: std.http.HeadParser,
    message_buffer: std.ArrayList(u8),

    pub fn init(
        alloc: Allocator,
        io: std.Io,
        host: []const u8,
        path: []const u8,
        protocol: []const u8,
        max_message: usize,
    ) !Client {
        if (!isValidHost(host)) return error.InvalidHost;
        if (!isValidPath(path)) return error.InvalidPath;
        if (!isValidProtocol(protocol)) return error.InvalidProtocol;

        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);

        var request_buffer: [8192]u8 = undefined;
        var request_writer: std.Io.Writer = .fixed(&request_buffer);
        if (protocol.len == 0) {
            try request_writer.print(
                "GET {s} HTTP/1.1\r\n" ++
                    "Host: {s}\r\n" ++
                    "Upgrade: websocket\r\n" ++
                    "Connection: Upgrade\r\n" ++
                    "Sec-WebSocket-Key: {s}\r\n" ++
                    "Sec-WebSocket-Version: 13\r\n\r\n",
                .{ path, host, &key },
            );
        } else {
            try request_writer.print(
                "GET {s} HTTP/1.1\r\n" ++
                    "Host: {s}\r\n" ++
                    "Upgrade: websocket\r\n" ++
                    "Connection: Upgrade\r\n" ++
                    "Sec-WebSocket-Key: {s}\r\n" ++
                    "Sec-WebSocket-Version: 13\r\n" ++
                    "Sec-WebSocket-Protocol: {s}\r\n\r\n",
                .{ path, host, &key, protocol },
            );
        }

        const request = try alloc.dupe(u8, request_writer.buffered());
        errdefer alloc.free(request);

        var protocol_buffer: [128]u8 = undefined;
        @memcpy(protocol_buffer[0..protocol.len], protocol);

        return .{
            .allocator = alloc,
            .request = request,
            .key = key,
            .protocol = protocol_buffer,
            .protocol_len = protocol.len,
            .max_message = max_message,
            .handler = .init(.{}),
            .handshake_complete = false,
            .closed = false,
            .handshake_buffer = undefined,
            .handshake_len = 0,
            .handshake_parser = .{},
            .message_buffer = .empty,
        };
    }

    pub fn next(self: *Client, input: *[]u8) !?Event {
        if (self.closed) {
            input.* = input.*[input.*.len..];
            return null;
        }
        if (!self.handshake_complete) {
            return self.nextHandshake(input);
        }

        const original = input.*;
        var remaining = original;

        while (true) {
            const feed_result = try self.handler.feed(remaining);
            if (feed_result.consumed > remaining.len) return error.ProtocolError;
            remaining = remaining[feed_result.consumed..];

            switch (feed_result.message) {
                .data => |payload| {
                    if (self.handler.messageCompressed()) return error.CompressionUnsupported;
                    try self.appendMessage(payload);
                    continue;
                },
                .data_end => |end| {
                    if (end.compressed) return error.CompressionUnsupported;

                    const payload = self.message_buffer.items;
                    // The view stays valid until the next message writes to this buffer.
                    self.message_buffer.items.len = 0;
                    input.* = remaining;
                    return switch (end.opcode) {
                        .text => if (std.unicode.utf8ValidateSlice(payload))
                            .{ .text = payload }
                        else
                            error.InvalidUtf8,
                        .binary => .{ .binary = payload },
                        else => error.ProtocolError,
                    };
                },
                .ping => |payload| {
                    input.* = remaining;
                    return .{ .ping = payload };
                },
                .pong => |payload| {
                    input.* = remaining;
                    return .{ .pong = payload };
                },
                .close => |payload| {
                    try validateClosePayload(payload);
                    self.closed = true;
                    input.* = remaining;
                    return .{ .close = payload };
                },
                .need_more => {
                    input.* = original[original.len..];
                    return null;
                },
            }
        }
    }

    pub fn deinit(self: *Client) void {
        self.allocator.free(self.request);
        self.request = &.{};
        self.message_buffer.deinit(self.allocator);
    }

    fn nextHandshake(self: *Client, input: *[]u8) !?Event {
        const available = @min(input.len, self.handshake_buffer.len - self.handshake_len);
        const consumed = self.handshake_parser.feed(input.*[0..available]);
        @memcpy(self.handshake_buffer[self.handshake_len..][0..consumed], input.*[0..consumed]);
        self.handshake_len += consumed;
        input.* = input.*[consumed..];

        const response = self.handshake_buffer[0..self.handshake_len];
        if (response.len >= 13) {
            const status = try parseStatus(response[0..13]);
            if (status != 101) {
                self.closed = true;
                return .{ .rejected = status };
            }
        }

        if (self.handshake_parser.state != .finished) {
            if (response.len == self.handshake_buffer.len) return error.HandshakeRejected;
            return null;
        }
        try validateHandshakeResponse(response, &self.key, self.protocol[0..self.protocol_len]);
        self.handshake_complete = true;
        return .opened;
    }

    fn appendMessage(self: *Client, payload: []const u8) !void {
        if (payload.len > self.max_message -| self.message_buffer.items.len) {
            return error.MessageTooLarge;
        }
        const required = self.message_buffer.items.len + payload.len;
        if (required > self.message_buffer.capacity) {
            const capacity = @min(self.max_message, @max(4096, required, self.message_buffer.capacity *| 2));
            try self.message_buffer.ensureTotalCapacityPrecise(self.allocator, capacity);
        }
        self.message_buffer.appendSliceAssumeCapacity(payload);
    }
};

pub fn encode(
    io: std.Io,
    writer: *std.Io.Writer,
    opcode: u8,
    payload: []u8,
) !void {
    const frame_opcode: websocket.Opcode = @fromBackingInt(
        std.math.cast(u4, opcode) orelse return error.InvalidOpcode,
    );
    if (frame_opcode.isReserved()) return error.InvalidOpcode;
    if (frame_opcode.isControl() and payload.len > websocket.max_control_payload_len) {
        return error.ControlFrameTooLong;
    }

    var mask_key: websocket.MaskKey = undefined;
    try io.randomSecure(&mask_key);

    const header: websocket.FrameHeader.Buffer = .init(.{
        .fin = true,
        .rsv = .empty,
        .opcode = frame_opcode,
        .payload_len = @intCast(payload.len),
        .mask_key = mask_key,
    });
    try header.write(writer);

    if (payload.len != 0) {
        var mask: websocket.Mask = .init(mask_key);
        mask.apply(payload);
        try writer.writeAll(payload);
    }
}

pub const Connection = struct {
    const Transport = GenericTransport.Transport;

    const receive_buffer_len: usize = 64 * 1024;
    const keepalive_silence_ns: i96 = 30 * std.time.ns_per_s;
    const keepalive_ack_ns: i96 = 10 * std.time.ns_per_s;
    const control_reply_ns: i96 = std.time.ns_per_s;

    pub const OpenResult = union(enum) {
        opened: *Self,
        rejected: u16,
    };

    pub const ConnectionEvent = union(enum) {
        yield,
        text: []const u8,
        binary: []const u8,
        ping: []const u8,
        pong: []const u8,
        close: []const u8,
    };

    const Self = @This();

    allocator: Allocator,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    transport: Transport,
    codec: Client,
    pending: [receive_buffer_len]u8,
    pending_len: usize,
    last_activity_ns: i96,
    ping_pending: bool,
    ping_sent_ns: i96,
    closed: bool,
    wake: ?*const std.atomic.Value(bool),
    send_wake: ?*std.atomic.Value(bool),
    wake_event: ?*GenericTransport.Wake,

    pub fn open(
        allocator: Allocator,
        io: std.Io,
        endpoint: GenericTransport.Endpoint,
        host: []const u8,
        path: []const u8,
        protocol: []const u8,
        max_message: usize,
        stop: *const std.atomic.Value(bool),
        wake: ?*const std.atomic.Value(bool),
        send_wake: ?*std.atomic.Value(bool),
        wake_event: ?*GenericTransport.Wake,
    ) !OpenResult {
        if (stop.load(.seq_cst)) return error.Stopped;

        var codec = try Client.init(
            allocator,
            io,
            host,
            path,
            protocol,
            max_message,
        );
        errdefer codec.deinit();

        var transport = try GenericTransport.open(io, endpoint, stop, wake_event);
        errdefer transport.deinit(io);

        const handshake_deadline_ns =
            std.Io.Timestamp.now(io, .awake).nanoseconds +
            GenericTransport.handshake_timeout_ns;

        transport.sendAllDeadline(
            io,
            stop,
            codec.request,
            handshake_deadline_ns,
            wake_event,
        ) catch |err| switch (err) {
            error.OperationTimeout => return error.HandshakeTimeout,
            else => |e| return e,
        };

        var receive_buffer: [handshake_max_header_len]u8 = undefined;
        while (true) {
            if (wake_event) |event| event.reset();
            if (stop.load(.seq_cst)) return error.Stopped;
            if (wake) |flag| if (flag.load(.acquire)) return error.Stopped;
            if (std.Io.Timestamp.now(io, .awake).nanoseconds >= handshake_deadline_ns) {
                return error.HandshakeTimeout;
            }

            const read_result = transport.readOnceDeadline(
                io,
                stop,
                &receive_buffer,
                handshake_deadline_ns,
                wake_event,
            ) catch |err| switch (err) {
                error.OperationTimeout => return error.HandshakeTimeout,
                else => |e| return e,
            };
            switch (read_result) {
                .data => |count| {
                    var input: []u8 = receive_buffer[0..count];
                    while (try codec.next(&input)) |event| {
                        switch (event) {
                            .opened => {
                                const self = try allocator.create(Self);
                                errdefer allocator.destroy(self);
                                self.* = .{
                                    .allocator = allocator,
                                    .io = io,
                                    .stop = stop,
                                    .transport = transport,
                                    .codec = codec,
                                    .pending = undefined,
                                    .pending_len = 0,
                                    .last_activity_ns = std.Io.Timestamp.now(io, .awake).nanoseconds,
                                    .ping_pending = false,
                                    .ping_sent_ns = 0,
                                    .closed = false,
                                    .wake = wake,
                                    .send_wake = send_wake,
                                    .wake_event = wake_event,
                                };
                                if (input.len != 0) {
                                    if (input.len > self.pending.len) return error.ProtocolError;
                                    @memcpy(self.pending[0..input.len], input);
                                    self.pending_len = input.len;
                                }
                                return .{ .opened = self };
                            },
                            .rejected => |status| {
                                transport.deinit(io);
                                codec.deinit();
                                return .{ .rejected = status };
                            },
                            .text, .binary, .ping, .pong, .close => return error.HandshakeRejected,
                        }
                    }
                },
                .would_block => {},
                .eof => return error.HandshakeRejected,
            }
        }
    }

    pub fn deinit(self: *Self) void {
        if (!self.closed) self.transport.deinit(self.io);
        self.closed = true;
        self.codec.deinit();
        self.allocator.destroy(self);
    }

    pub fn sendFrame(self: *Self, opcode: u8, payload: []u8) !void {
        var frame: std.Io.Writer.Allocating = .init(self.allocator);
        defer frame.deinit();
        try encode(self.io, &frame.writer, opcode, payload);
        const deadline = std.Io.Timestamp.now(self.io, .awake).nanoseconds + control_reply_ns;
        try self.transport.sendAllDeadline(
            self.io,
            self.stop,
            frame.written(),
            deadline,
            self.wake_event,
        );
    }

    pub fn sendEncoded(self: *Self, frame: []const u8) !void {
        const deadline = std.Io.Timestamp.now(self.io, .awake).nanoseconds + control_reply_ns;
        try self.transport.sendAllDeadline(
            self.io,
            self.stop,
            frame,
            deadline,
            self.wake_event,
        );
    }

    pub fn next(self: *Self) !?ConnectionEvent {
        if (self.closed) return null;
        if (self.send_wake) |send_wake| {
            if (send_wake.swap(false, .acq_rel)) return .yield;
        }
        if (self.wake) |wake| {
            if (wake.load(.acquire)) return .yield;
        }
        if (self.stop.load(.seq_cst)) {
            self.closeTransport();
            return null;
        }

        var receive_buffer: [receive_buffer_len]u8 = undefined;
        var receive_len: usize = 0;
        if (self.pending_len != 0) {
            @memcpy(receive_buffer[0..self.pending_len], self.pending[0..self.pending_len]);
            receive_len = self.pending_len;
            self.pending_len = 0;
        }

        while (true) {
            if (receive_len == 0) {
                if (self.send_wake) |send_wake| {
                    if (send_wake.swap(false, .acq_rel)) return .yield;
                }
                if (self.wake) |wake| {
                    if (wake.load(.acquire)) return .yield;
                }
            }
            if (receive_len != 0) {
                var remaining = receive_buffer[0..receive_len];
                receive_len = 0;
                while (true) {
                    if (self.send_wake) |send_wake| {
                        if (send_wake.swap(false, .acq_rel)) {
                            if (remaining.len != 0) {
                                if (remaining.len > self.pending.len) return error.ProtocolError;
                                @memcpy(self.pending[0..remaining.len], remaining);
                                self.pending_len = remaining.len;
                            }
                            return .yield;
                        }
                    }
                    if (self.wake) |wake| {
                        if (wake.load(.acquire)) {
                            if (remaining.len != 0) {
                                if (remaining.len > self.pending.len) return error.ProtocolError;
                                @memcpy(self.pending[0..remaining.len], remaining);
                                self.pending_len = remaining.len;
                            }
                            return .yield;
                        }
                    }
                    const event = try self.codec.next(&remaining);
                    if (event == null) break;
                    switch (event.?) {
                        .opened => continue,
                        .rejected => return error.HandshakeRejected,
                        .binary => |payload| {
                            self.last_activity_ns = nowNs(self.io);
                            if (remaining.len != 0) {
                                if (remaining.len > self.pending.len) return error.ProtocolError;
                                @memcpy(self.pending[0..remaining.len], remaining);
                                self.pending_len = remaining.len;
                            }
                            return .{ .binary = payload };
                        },
                        .text => |payload| {
                            self.last_activity_ns = nowNs(self.io);
                            if (remaining.len != 0) {
                                if (remaining.len > self.pending.len) return error.ProtocolError;
                                @memcpy(self.pending[0..remaining.len], remaining);
                                self.pending_len = remaining.len;
                            }
                            return .{ .text = payload };
                        },
                        .ping => |payload| {
                            self.last_activity_ns = nowNs(self.io);
                            try self.sendPong(payload);
                            if (remaining.len == 0) break;
                        },
                        .pong => |payload| {
                            self.last_activity_ns = nowNs(self.io);
                            self.ping_pending = false;
                            self.ping_sent_ns = 0;
                            if (remaining.len == 0) break;
                            if (remaining.len != 0) {
                                if (remaining.len > self.pending.len) return error.ProtocolError;
                                @memcpy(self.pending[0..remaining.len], remaining);
                                self.pending_len = remaining.len;
                            }
                            return .{ .pong = payload };
                        },
                        .close => |payload| {
                            self.sendCloseResponse(payload) catch {};
                            self.closeTransport();
                            return .{ .close = payload };
                        },
                    }
                }
            }

            if (self.stop.load(.seq_cst)) {
                self.closeTransport();
                return null;
            }

            if (self.wake_event) |event| event.reset();
            if (self.send_wake) |send_wake| {
                if (send_wake.swap(false, .acq_rel)) return .yield;
            }
            if (self.wake) |wake| {
                if (wake.load(.acquire)) return .yield;
            }
            if (self.stop.load(.seq_cst)) {
                self.closeTransport();
                return null;
            }
            const read_result = self.transport.readOnceDeadline(
                self.io,
                self.stop,
                &receive_buffer,
                self.nextKeepaliveDeadline(),
                self.wake_event,
            ) catch |err| switch (err) {
                error.OperationTimeout => .would_block,
                else => |e| return e,
            };
            switch (read_result) {
                .data => |count| {
                    if (count == 0) {
                        self.closeTransport();
                        return null;
                    }
                    receive_len = count;
                },
                .would_block => {
                    const now = nowNs(self.io);
                    if (self.ping_pending) {
                        if (now - self.ping_sent_ns >= keepalive_ack_ns) {
                            self.closeTransport();
                            return error.KeepaliveTimeout;
                        }
                    } else if (now - self.last_activity_ns >= keepalive_silence_ns) {
                        try self.sendPing();
                        self.ping_pending = true;
                        self.ping_sent_ns = now;
                    }
                },
                .eof => {
                    self.closeTransport();
                    return null;
                },
            }
        }
    }

    fn closeTransport(self: *Self) void {
        if (self.closed) return;
        self.transport.deinit(self.io);
        self.closed = true;
    }

    fn nextKeepaliveDeadline(self: *const Self) i96 {
        if (self.ping_pending) {
            return self.ping_sent_ns + keepalive_ack_ns;
        }
        return self.last_activity_ns + keepalive_silence_ns;
    }

    fn sendPong(self: *Self, payload: []const u8) !void {
        if (payload.len > 125) return error.ProtocolError;
        var copy: [125]u8 = undefined;
        @memcpy(copy[0..payload.len], payload);
        var frame: std.Io.Writer.Allocating = .init(self.allocator);
        defer frame.deinit();
        try encode(self.io, &frame.writer, 0xA, copy[0..payload.len]);
        const deadline = nowNs(self.io) + control_reply_ns;
        try self.transport.sendAllDeadline(
            self.io,
            self.stop,
            frame.written(),
            deadline,
            self.wake_event,
        );
    }

    fn sendPing(self: *Self) !void {
        var payload = "rexel".*;
        var frame: std.Io.Writer.Allocating = .init(self.allocator);
        defer frame.deinit();
        try encode(self.io, &frame.writer, 0x9, &payload);
        const deadline = nowNs(self.io) + control_reply_ns;
        try self.transport.sendAllDeadline(
            self.io,
            self.stop,
            frame.written(),
            deadline,
            self.wake_event,
        );
    }

    fn sendCloseResponse(self: *Self, payload: []const u8) !void {
        var copy: [125]u8 = undefined;
        @memcpy(copy[0..payload.len], payload);
        var frame: std.Io.Writer.Allocating = .init(self.allocator);
        defer frame.deinit();
        try encode(self.io, &frame.writer, 0x8, copy[0..payload.len]);
        const deadline = nowNs(self.io) + control_reply_ns;
        try self.transport.sendAllDeadline(
            self.io,
            self.stop,
            frame.written(),
            deadline,
            self.wake_event,
        );
    }

    fn nowNs(io: std.Io) i96 {
        return std.Io.Timestamp.now(io, .awake).nanoseconds;
    }
};

fn isValidHost(host: []const u8) bool {
    if (host.len == 0 or host.len > 2048) return false;
    for (host) |c| {
        if (c == '\r' or c == '\n' or c == 0 or c == ' ' or c == '/' or
            c == '\\' or c == '?' or c == '#' or c == '@' or c < 0x20 or c == 0x7f)
        {
            return false;
        }
        const valid = switch (c) {
            '0'...'9',
            'a'...'z',
            'A'...'Z',
            '.',
            '-',
            '_',
            ':',
            '[',
            ']',
            '%',
            => true,
            else => false,
        };
        if (!valid) return false;
    }
    return true;
}

fn isValidPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 2048 or path[0] != '/') return false;
    for (path) |c| {
        if (c == '\r' or c == '\n' or c == 0 or c == '#' or c == '\\' or c == ' ') return false;
        if (c < 0x20 or c == 0x7f) return false;
    }
    return true;
}

fn isValidProtocol(protocol: []const u8) bool {
    if (protocol.len > 128) return false;
    if (protocol.len == 0) return true;
    for (protocol) |c| {
        const valid = switch (c) {
            '0'...'9',
            'a'...'z',
            'A'...'Z',
            '!',
            '#',
            '$',
            '%',
            '&',
            '\'',
            '*',
            '+',
            '-',
            '.',
            '^',
            '_',
            '`',
            '|',
            '~',
            => true,
            else => false,
        };
        if (!valid) return false;
    }
    return true;
}

fn parseStatus(prefix: *const [13]u8) !u16 {
    if ((!std.mem.eql(u8, prefix[0..9], "HTTP/1.0 ") and
        !std.mem.eql(u8, prefix[0..9], "HTTP/1.1 ")) or
        (prefix[12] != ' ' and prefix[12] != '\r'))
        return error.HandshakeRejected;
    // Response.Head.parse assumes the three status bytes are decimal.
    for (prefix[9..12]) |c| if (!std.ascii.isDigit(c)) return error.HandshakeRejected;
    return std.fmt.parseInt(u16, prefix[9..12], 10) catch return error.HandshakeRejected;
}

fn validateHandshakeResponse(
    response: []const u8,
    key: []const u8,
    protocol: []const u8,
) !void {
    if (response.len < 13 or !std.mem.endsWith(u8, response, "\r\n\r\n")) return error.HandshakeRejected;
    var lines = std.mem.splitSequence(u8, response, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.findAny(u8, line, "\r\n") != null) return error.HandshakeRejected;
    }

    const head = std.http.Client.Response.Head.parse(response) catch return error.HandshakeRejected;
    if (head.version != .@"HTTP/1.1" or head.status != .switching_protocols) return error.HandshakeRejected;

    var accept_key: websocket.AcceptKey = undefined;
    _ = websocket.computeAcceptKey(key, &accept_key);

    const Field = enum { upgrade, connection, accept, subprotocol };
    var seen: std.EnumSet(Field) = .empty;
    var headers = head.iterateHeaders();
    while (headers.next()) |header| {
        const name = std.mem.trim(u8, header.name, " \t");
        const field: Field =
            if (std.ascii.eqlIgnoreCase(name, "Upgrade")) .upgrade else if (std.ascii.eqlIgnoreCase(name, "Connection")) .connection else if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Accept")) .accept else if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Protocol")) .subprotocol else if (std.ascii.eqlIgnoreCase(name, "Sec-WebSocket-Extensions")) return error.HandshakeRejected else continue;
        if (seen.contains(field)) return error.HandshakeRejected;
        seen.insert(field);
        const valid = switch (field) {
            .upgrade => std.ascii.eqlIgnoreCase(header.value, "websocket"),
            .connection => blk: {
                var tokens = std.mem.splitScalar(u8, header.value, ',');
                while (tokens.next()) |token| {
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, token, " \t"), "upgrade")) break :blk true;
                }
                break :blk false;
            },
            .accept => std.mem.eql(u8, header.value, &accept_key),
            .subprotocol => if (protocol.len == 0)
                false
            else
                std.mem.eql(u8, header.value, protocol),
        };
        if (!valid) return error.HandshakeRejected;
    }
    if (protocol.len == 0) {
        if (!seen.contains(.upgrade) or !seen.contains(.connection) or !seen.contains(.accept)) {
            return error.HandshakeRejected;
        }
    } else if (seen.count() != std.EnumSet(Field).len) {
        return error.HandshakeRejected;
    }
}

fn validateClosePayload(payload: []const u8) !void {
    const parsed = try websocket.parseClosePayload(payload);
    if (parsed) |close_payload| {
        if (!std.unicode.utf8ValidateSlice(close_payload.reason)) {
            return error.InvalidUtf8;
        }
    }
}

test "client init owns request and validates fields" {
    var client = try Client.init(
        std.testing.allocator,
        std.testing.io,
        "127.0.0.1:1234",
        "/api/data",
        "rexel-output",
        16 * 1024 * 1024,
    );
    defer client.deinit();

    try std.testing.expect(std.mem.indexOf(u8, client.request, "GET /api/data HTTP/1.1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, client.request, "Host: 127.0.0.1:1234\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, client.request, "Sec-WebSocket-Protocol: rexel-output\r\n") != null);

    var empty_protocol = try Client.init(
        std.testing.allocator,
        std.testing.io,
        "127.0.0.1:1234",
        "/api/data",
        "",
        16 * 1024 * 1024,
    );
    defer empty_protocol.deinit();

    try std.testing.expect(std.mem.indexOf(u8, empty_protocol.request, "Sec-WebSocket-Protocol") == null);
    try std.testing.expectEqual(@as(usize, 0), empty_protocol.protocol_len);

    try std.testing.expectError(
        error.InvalidHost,
        Client.init(std.testing.allocator, std.testing.io, "bad\r\nhost", "/", "rexel", 16),
    );
    try std.testing.expectError(
        error.InvalidPath,
        Client.init(std.testing.allocator, std.testing.io, "localhost", "/bad\r\npath", "rexel", 16),
    );
    try std.testing.expectError(
        error.InvalidProtocol,
        Client.init(std.testing.allocator, std.testing.io, "localhost", "/", "wrong protocol", 16),
    );
}

test "handshake response split across calls" {
    var client = try Client.init(
        std.testing.allocator,
        std.testing.io,
        "127.0.0.1:1234",
        "/api/data",
        "rexel-output",
        16,
    );
    defer client.deinit();

    var accept_key: websocket.AcceptKey = undefined;
    _ = websocket.computeAcceptKey(&client.key, &accept_key);

    var response: [512]u8 = undefined;
    var response_writer: std.Io.Writer = .fixed(&response);
    try response_writer.print(
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n" ++
            "Sec-WebSocket-Protocol: rexel-output\r\n\r\n",
        .{&accept_key},
    );
    const bytes = response_writer.buffered();
    const split = 23;

    var first: [23]u8 = undefined;
    @memcpy(&first, bytes[0..split]);
    var first_slice: []u8 = &first;
    try std.testing.expect((try client.next(&first_slice)) == null);
    try std.testing.expectEqual(@as(usize, 0), first_slice.len);

    var second_buffer: [512]u8 = undefined;
    @memcpy(second_buffer[0 .. bytes.len - split], bytes[split..]);
    var second_slice: []u8 = second_buffer[0 .. bytes.len - split];
    switch ((try client.next(&second_slice)).?) {
        .opened => {},
        else => return error.ProtocolError,
    }
    try std.testing.expectEqual(@as(usize, 0), second_slice.len);
}

test "empty protocol handshake accepts omission and rejects unsolicited protocol" {
    var client = try Client.init(
        std.testing.allocator,
        std.testing.io,
        "127.0.0.1:1234",
        "/api/data",
        "",
        16,
    );
    defer client.deinit();

    var accept_key: websocket.AcceptKey = undefined;
    _ = websocket.computeAcceptKey(&client.key, &accept_key);

    var response: [512]u8 = undefined;
    var response_writer: std.Io.Writer = .fixed(&response);
    try response_writer.print(
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n\r\n",
        .{&accept_key},
    );
    var response_slice: []u8 = response_writer.buffered();
    switch ((try client.next(&response_slice)).?) {
        .opened => {},
        else => return error.ProtocolError,
    }
    try std.testing.expectEqual(@as(usize, 0), response_slice.len);

    var unsolicited = try Client.init(
        std.testing.allocator,
        std.testing.io,
        "127.0.0.1:1234",
        "/api/data",
        "",
        16,
    );
    defer unsolicited.deinit();
    _ = websocket.computeAcceptKey(&unsolicited.key, &accept_key);

    var unsolicited_writer: std.Io.Writer = .fixed(&response);
    try unsolicited_writer.print(
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n" ++
            "Sec-WebSocket-Protocol: rexel-output\r\n\r\n",
        .{&accept_key},
    );
    var unsolicited_slice: []u8 = unsolicited_writer.buffered();
    try std.testing.expectError(error.HandshakeRejected, unsolicited.next(&unsolicited_slice));
}

test "upgrade validates the status and negotiated headers" {
    const accept = "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n";
    const protocol = "Sec-WebSocket-Protocol: rexel-output\r\n";
    const wrong_protocol = "Sec-WebSocket-Protocol: wrong-protocol\r\n";
    const upgrade = "Upgrade: WebSocket\r\nConnection: keep-alive, Upgrade\r\n";
    const switching = "HTTP/1.1 101 Switching Protocols\r\n";
    for ([_]struct { bytes: []const u8, want: anyerror!Event }{
        .{ .bytes = switching ++ upgrade ++ accept ++ protocol ++ "\r\n", .want = .opened },
        .{ .bytes = switching ++ upgrade ++ accept ++ wrong_protocol ++ "\r\n", .want = error.HandshakeRejected },
        .{ .bytes = switching ++ upgrade ++ protocol ++ "\r\n", .want = error.HandshakeRejected },
        .{ .bytes = switching ++ upgrade ++ accept ++ protocol ++ protocol ++ "\r\n", .want = error.HandshakeRejected },
        .{ .bytes = switching ++ upgrade ++ accept ++ protocol ++ "Sec-WebSocket-Extensions: deflate\r\n\r\n", .want = error.HandshakeRejected },
        .{ .bytes = "HTTP/1.1 1010 Invalid\r\n" ++ upgrade ++ accept ++ protocol ++ "\r\n", .want = error.HandshakeRejected },
        .{ .bytes = "HTTP/1.1 1x1 Invalid\r\n" ++ upgrade ++ accept ++ protocol ++ "\r\n", .want = error.HandshakeRejected },
        .{ .bytes = switching ++ "Upgrade: WebSocket\nConnection: Upgrade\r\n" ++ accept ++ protocol ++ "\r\n", .want = error.HandshakeRejected },
        .{ .bytes = "HTTP/1.1 403 Forbidden\r\n", .want = .{ .rejected = 403 } },
    }) |case| {
        var client = try testClient(16);
        defer client.deinit();
        client.key = "dGhlIHNhbXBsZSBub25jZQ==".*;
        var storage: [512]u8 = undefined;
        @memcpy(storage[0..case.bytes.len], case.bytes);
        var prefix: []u8 = storage[0..11];
        try std.testing.expect((try client.next(&prefix)) == null);
        var remaining = storage[11..case.bytes.len];
        if (case.want) |event| {
            try std.testing.expectEqualDeep(event, (try client.next(&remaining)).?);
        } else |err| {
            try std.testing.expectError(err, client.next(&remaining));
        }
    }
}

test "large handshake snapshot preserves following frame" {
    const header_len: usize = 16384;
    const frame_payload_len: usize = 32768;
    const frame_len: usize = 4 + frame_payload_len;
    const snapshot_len: usize = header_len + frame_len;

    var client = try Client.init(
        std.testing.allocator,
        std.testing.io,
        "127.0.0.1:1234",
        "/api/data",
        "rexel-output",
        frame_payload_len,
    );
    defer client.deinit();

    var accept_key: websocket.AcceptKey = undefined;
    _ = websocket.computeAcceptKey(&client.key, &accept_key);

    var snapshot: [snapshot_len]u8 = undefined;
    var prefix: [512]u8 = undefined;
    var prefix_writer: std.Io.Writer = .fixed(&prefix);
    try prefix_writer.print(
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n" ++
            "Sec-WebSocket-Protocol: rexel-output\r\n" ++
            "X-Padding: ",
        .{&accept_key},
    );
    const prefix_bytes = prefix_writer.buffered();

    @memcpy(snapshot[0..prefix_bytes.len], prefix_bytes);
    var offset = prefix_bytes.len;
    const padding_len = header_len - offset - 4;
    @memset(snapshot[offset..][0..padding_len], 'A');
    offset += padding_len;
    @memcpy(snapshot[offset..][0..4], "\r\n\r\n");
    offset += 4;
    try std.testing.expectEqual(header_len, offset);

    snapshot[offset] = 0x82;
    snapshot[offset + 1] = 126;
    snapshot[offset + 2] = 0x80;
    snapshot[offset + 3] = 0x00;
    offset += 4;
    @memset(snapshot[offset..][0..frame_payload_len], 'z');

    const split = header_len - 4;
    var first_slice: []u8 = snapshot[0..split];
    try std.testing.expect((try client.next(&first_slice)) == null);
    try std.testing.expectEqual(@as(usize, 0), first_slice.len);

    var remaining_slice: []u8 = snapshot[split..];
    switch ((try client.next(&remaining_slice)).?) {
        .opened => {},
        else => return error.ProtocolError,
    }
    try std.testing.expectEqual(frame_len, remaining_slice.len);

    switch ((try client.next(&remaining_slice)).?) {
        .binary => |payload| {
            try std.testing.expectEqual(frame_payload_len, payload.len);
            try std.testing.expectEqual(@as(u8, 'z'), payload[0]);
            try std.testing.expectEqual(@as(u8, 'z'), payload[payload.len - 1]);
        },
        else => return error.ProtocolError,
    }
    try std.testing.expectEqual(@as(usize, 0), remaining_slice.len);
}

fn testClient(limit: usize) !Client {
    return Client.init(std.testing.allocator, std.testing.io, "localhost", "/", "rexel-output", limit);
}

test "binary frame and exact data end" {
    var client = try testClient(16);
    defer client.deinit();

    client.handshake_complete = true;
    var frame = [_]u8{ 0x82, 3, 'a', 'b', 'c' };
    var input: []u8 = &frame;
    switch ((try client.next(&input)).?) {
        .binary => |payload| try std.testing.expectEqualStrings("abc", payload),
        else => return error.ProtocolError,
    }
    try std.testing.expectEqual(@as(usize, 0), input.len);
}

test "split frame header and payload" {
    var client = try testClient(16);
    defer client.deinit();
    client.handshake_complete = true;

    var header = [_]u8{ 0x82, 3 };
    var header_input: []u8 = &header;
    try std.testing.expect((try client.next(&header_input)) == null);
    try std.testing.expectEqual(@as(usize, 0), header_input.len);

    var payload = [_]u8{ 'x', 'y', 'z' };
    var payload_input: []u8 = &payload;
    switch ((try client.next(&payload_input)).?) {
        .binary => |value| try std.testing.expectEqualStrings("xyz", value),
        else => return error.ProtocolError,
    }
}

test "fragmented text validates across fragments" {
    var client = try testClient(16);
    defer client.deinit();
    client.handshake_complete = true;

    var first = [_]u8{ 0x01, 3, 'h', 'i', '!' };
    var first_input: []u8 = &first;
    try std.testing.expect((try client.next(&first_input)) == null);

    var second = [_]u8{ 0x80, 2, '?', '!' };
    var second_input: []u8 = &second;
    switch ((try client.next(&second_input)).?) {
        .text => |payload| try std.testing.expectEqualStrings("hi!?!", payload),
        else => return error.ProtocolError,
    }
}

test "ping and pong events" {
    var client = try testClient(16);
    defer client.deinit();
    client.handshake_complete = true;

    var ping = [_]u8{ 0x89, 5, 'r', 'e', 'x', 'e', 'l' };
    var ping_input: []u8 = &ping;
    switch ((try client.next(&ping_input)).?) {
        .ping => |payload| try std.testing.expectEqualStrings("rexel", payload),
        else => return error.ProtocolError,
    }

    var pong = [_]u8{ 0x8A, 2, 'o', 'k' };
    var pong_input: []u8 = &pong;
    switch ((try client.next(&pong_input)).?) {
        .pong => |payload| try std.testing.expectEqualStrings("ok", payload),
        else => return error.ProtocolError,
    }
}

test "invalid masked and text frames" {
    var client = try testClient(16);
    defer client.deinit();
    client.handshake_complete = true;

    var masked = [_]u8{ 0x82, 0x80, 0, 0, 0, 0 };
    var masked_input: []u8 = &masked;
    try std.testing.expectError(error.MaskNotAllowed, client.next(&masked_input));
    client.handler.reset();

    var invalid_text = [_]u8{ 0x81, 1, 0xff };
    var invalid_input: []u8 = &invalid_text;
    try std.testing.expectError(error.InvalidUtf8, client.next(&invalid_input));
}

test "encode emits masked fin frame" {
    var frame: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&frame);
    var payload = "hi".*;
    for ([_]u8{ 0x3, 0x12 }) |opcode| {
        try std.testing.expectError(error.InvalidOpcode, encode(std.testing.io, &writer, opcode, &payload));
    }
    try encode(std.testing.io, &writer, 0x2, &payload);

    const bytes = writer.buffered();
    try std.testing.expectEqual(@as(u8, 0x82), bytes[0]);
    try std.testing.expect(bytes[1] & 0x80 != 0);
    try std.testing.expectEqual(@as(u8, 2), bytes[1] & 0x7f);
}
