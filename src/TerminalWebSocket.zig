const std = @import("std");

const GenericTransport = @import("GenericTransport.zig");
const TerminalStream = @import("TerminalStream.zig");
const WebSocket = @import("WebSocket.zig");

const max_native_message: usize = 16 * 1024 * 1024;
const keepalive_silence_ns: i96 = 30 * std.time.ns_per_s;
const keepalive_ack_ns: i96 = 10 * std.time.ns_per_s;
const handshake_timeout_ns: i96 = 5 * std.time.ns_per_s;

pub fn runDirect(
    stream: *TerminalStream,
    endpoint: GenericTransport.Endpoint,
) !void {
    switch (try WebSocket.Connection.open(
        stream.alloc,
        stream.io,
        endpoint,
        stream.host,
        stream.path,
        stream.protocol,
        max_native_message,
        &stream.stopped,
        null,
        &stream.command_wake,
        if (stream.direct_wake) |*wake| wake else null,
    )) {
        .rejected => return error.HandshakeRejected,
        .opened => |socket| {
            defer socket.deinit();
            if (stream.hello.len != 0) {
                try socket.sendFrame(2, stream.hello);
            }
            try stream.transportReady();

            var input = stream.genericDelimitedInput();
            defer input.pending.deinit(stream.alloc);

            while (!stream.stopped.load(.acquire)) {
                try stream.checkRunning();
                if (stream.direct_wake) |*wake| wake.reset();
                while (stream.command_queue.pop()) |command| {
                    switch (command) {
                        .send => |item| {
                            defer stream.alloc.free(item.bytes);
                            try socket.sendFrame(2, item.bytes);
                        },
                        .close => {
                            if (try stream.processTerminalCommand(command, &input, null)) return;
                        },
                        else => {
                            if (try stream.processTerminalCommand(command, &input, null)) return;
                        },
                    }
                }
                if (stream.stopped.load(.acquire)) return error.StreamStopped;
                if (!stream.command_queue.isEmpty()) continue;
                if (stream.command_wake.swap(false, .acq_rel)) continue;

                const event = try socket.next() orelse return;
                switch (event) {
                    .text => |bytes| {
                        try stream.processTerminalWebSocketPayload(&input, bytes, false, 0);
                    },
                    .binary => |bytes| {
                        try stream.processTerminalWebSocketPayload(&input, bytes, false, 0);
                    },
                    .yield => continue,
                    .ping, .pong => {},
                    .close => |payload| {
                        freezeCloseReason(stream, payload);
                        return;
                    },
                }
            }
            return error.StreamStopped;
        },
    }
}

pub fn runFed(stream: *TerminalStream) !void {
    var client = try WebSocket.Client.init(
        stream.alloc,
        stream.io,
        stream.host,
        stream.path,
        stream.protocol,
        max_native_message,
    );
    defer client.deinit();

    var input = stream.genericDelimitedInput();
    defer input.pending.deinit(stream.alloc);

    const started = std.Io.Timestamp.now(stream.io, .awake).nanoseconds;
    const handshake_deadline = started + handshake_timeout_ns;

    while (!stream.feed_ready.load(.acquire)) {
        stream.feed_event.reset();
        if (stream.stopped.load(.acquire)) return error.StreamStopped;
        if (stream.command_queue.isEOF() and stream.command_queue.isEmpty()) return;
        while (stream.command_queue.peek()) |command| {
            switch (command) {
                .feed => |item| {
                    if (!item.local) break;
                    const queued = stream.command_queue.pop() orelse break;
                    if (try stream.processTerminalCommand(queued, &input, null)) return;
                },
                .send => break,
                .close => {
                    const queued = stream.command_queue.pop() orelse break;
                    if (try stream.processTerminalCommand(queued, &input, null)) return;
                },
                else => {
                    const queued = stream.command_queue.pop() orelse break;
                    if (try stream.processTerminalCommand(queued, &input, null)) return;
                },
            }
        }
        if (stream.stopped.load(.acquire)) return error.StreamStopped;
        if (stream.feed_ready.load(.acquire)) break;
        stream.feed_event.waitTimeout(stream.io, .{ .deadline = .{
            .clock = .awake,
            .raw = std.Io.Timestamp.fromNanoseconds(handshake_deadline),
        } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
            else => |wait_err| return wait_err,
        };
        if (std.Io.Timestamp.now(stream.io, .awake).nanoseconds >= handshake_deadline)
            return error.HandshakeTimeout;
    }

    if (stream.stopped.load(.acquire)) return error.StreamStopped;
    try stream.events.publishTerminalWire(&stream.writer, client.request);

    var transport_opened = false;
    var last_activity = std.Io.Timestamp.now(stream.io, .awake).nanoseconds;
    var ping_pending = false;
    var ping_sent: i96 = 0;

    while (!stream.stopped.load(.acquire)) {
        stream.feed_event.reset();
        if (stream.stopped.load(.acquire)) return error.StreamStopped;
        if (stream.command_queue.isEOF() and stream.command_queue.isEmpty()) return;

        while (stream.command_queue.pop()) |command| {
            switch (command) {
                .feed => |item| {
                    if (item.local) {
                        if (try stream.processTerminalCommand(command, &input, null)) return;
                        continue;
                    }
                    defer stream.alloc.free(item.bytes);
                    var remaining = item.bytes;
                    while (try client.next(&remaining)) |event| {
                        switch (event) {
                            .opened => {
                                transport_opened = true;
                                last_activity = std.Io.Timestamp.now(stream.io, .awake).nanoseconds;
                                if (stream.hello.len != 0) {
                                    try publishTerminalWireFrame(
                                        stream,
                                        2,
                                        stream.hello,
                                    );
                                }
                                try stream.transportReady();
                            },
                            .rejected => |status| {
                                var reason: [16]u8 = undefined;
                                const text = std.fmt.bufPrint(&reason, "HTTP {d}", .{status}) catch "HTTP rejected";
                                stream.freezeEOFReason(text);
                                return error.HandshakeRejected;
                            },
                            .text => |bytes| {
                                try stream.processTerminalWebSocketPayload(
                                    &input,
                                    bytes,
                                    item.no_reply,
                                    item.reply_id,
                                );
                                last_activity = std.Io.Timestamp.now(stream.io, .awake).nanoseconds;
                            },
                            .binary => |bytes| {
                                try stream.processTerminalWebSocketPayload(
                                    &input,
                                    bytes,
                                    item.no_reply,
                                    item.reply_id,
                                );
                                last_activity = std.Io.Timestamp.now(stream.io, .awake).nanoseconds;
                            },
                            .ping => |payload| {
                                if (payload.len > 125) return error.ProtocolError;
                                var pong_payload: [125]u8 = undefined;
                                @memcpy(pong_payload[0..payload.len], payload);
                                try publishTerminalWireFrame(
                                    stream,
                                    10,
                                    pong_payload[0..payload.len],
                                );
                                last_activity = std.Io.Timestamp.now(stream.io, .awake).nanoseconds;
                            },
                            .pong => {
                                ping_pending = false;
                                ping_sent = 0;
                                last_activity = std.Io.Timestamp.now(stream.io, .awake).nanoseconds;
                            },
                            .close => |payload| {
                                freezeCloseReason(stream, payload);
                                return;
                            },
                        }
                    }
                },
                .send => |item| {
                    defer stream.alloc.free(item.bytes);
                    try publishTerminalWireFrame(stream, 2, item.bytes);
                },
                .close => {
                    if (try stream.processTerminalCommand(command, &input, null)) return;
                },
                else => {
                    if (try stream.processTerminalCommand(command, &input, null)) return;
                },
            }
        }

        if (stream.stopped.load(.acquire)) return error.StreamStopped;
        if (stream.command_queue.isEOF() and stream.command_queue.isEmpty()) return;
        if (!stream.command_queue.isEmpty()) continue;
        if (stream.command_wake.swap(false, .acq_rel)) continue;

        const now = std.Io.Timestamp.now(stream.io, .awake).nanoseconds;
        var deadline = handshake_deadline;
        if (!transport_opened) {
            if (now >= handshake_deadline) return error.HandshakeTimeout;
        } else {
            if (ping_pending) {
                if (now >= ping_sent + keepalive_ack_ns) {
                    return error.KeepaliveTimeout;
                }
                deadline = ping_sent + keepalive_ack_ns;
            } else if (now >= last_activity + keepalive_silence_ns) {
                var ping_payload = "rexel".*;
                try publishTerminalWireFrame(stream, 9, &ping_payload);
                ping_pending = true;
                ping_sent = now;
                deadline = now + keepalive_ack_ns;
            } else {
                deadline = last_activity + keepalive_silence_ns;
            }
        }

        stream.feed_event.waitTimeout(stream.io, .{ .deadline = .{
            .clock = .awake,
            .raw = std.Io.Timestamp.fromNanoseconds(deadline),
        } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return error.Canceled,
            else => |wait_err| return wait_err,
        };
    }
    return error.StreamStopped;
}

fn freezeCloseReason(stream: *TerminalStream, payload: []const u8) void {
    if (payload.len == 0) return;
    if (payload.len < 2) return;
    const status = std.mem.readInt(u16, payload[0..2], .big);
    if (payload.len > 2) {
        stream.freezeEOFReason(payload[2..]);
        return;
    }
    var reason: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&reason, "WebSocket close {d}", .{status}) catch "WebSocket close";
    stream.freezeEOFReason(text);
}

fn publishTerminalWireFrame(
    stream: *TerminalStream,
    opcode: u8,
    payload: []u8,
) !void {
    var frame: std.Io.Writer.Allocating = .init(stream.alloc);
    defer frame.deinit();
    try WebSocket.encode(stream.io, &frame.writer, opcode, payload);
    try stream.events.publishTerminalWire(&stream.writer, frame.written());
}
