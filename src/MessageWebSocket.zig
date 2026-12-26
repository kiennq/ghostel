const std = @import("std");

const GenericTransport = @import("GenericTransport.zig");
const MessageConnection = @import("MessageConnection.zig");
const WebSocket = @import("WebSocket.zig");

fn publishHTTPRejected(self: *MessageConnection.Self, status: u16) void {
    if (self.explicit_close.load(.acquire)) return;
    var reason_buf: [16]u8 = undefined;
    const reason = std.fmt.bufPrint(&reason_buf, "HTTP {d}", .{status}) catch "HTTP rejection";
    self.events.publishClose(status, reason) catch |err| {
        std.log.warn("raw connection close event rejected: {s}", .{@errorName(err)});
    };
}

pub fn runDirect(
    self: *MessageConnection.Self,
    endpoint: GenericTransport.Endpoint,
) void {
    switch (WebSocket.Connection.open(
        self.alloc,
        self.io,
        endpoint,
        self.host,
        self.path,
        self.protocol,
        MessageConnection.max_message,
        &self.stopped,
        &self.close_requested,
        &self.send_requested,
        if (self.direct_wake) |*wake| wake else null,
    ) catch |err| {
        self.publishCloseUnlessExplicit(null, @errorName(err));
        return;
    }) {
        .rejected => |status| publishHTTPRejected(self, status),
        .opened => |socket| {
            defer socket.deinit();
            if (self.explicit_close.load(.acquire)) return;
            if (!self.publishOpenEvent()) return;

            while (!self.stopped.load(.acquire)) {
                if (self.close_requested.load(.acquire)) {
                    flushCloseDirect(self, socket);
                    return;
                }

                while (self.send_queue.pop()) |frame| {
                    defer self.alloc.free(frame);
                    socket.sendEncoded(frame) catch |err| {
                        self.publishCloseUnlessExplicit(null, @errorName(err));
                        return;
                    };
                }

                const event = socket.next() catch |err| {
                    self.publishCloseUnlessExplicit(null, @errorName(err));
                    return;
                };
                if (event) |e| switch (e) {
                    .text => |payload| self.events.publishMessage(1, payload) catch |err| {
                        std.log.warn("raw connection text event rejected: {s}", .{@errorName(err)});
                        return;
                    },
                    .binary => |payload| self.events.publishMessage(2, payload) catch |err| {
                        std.log.warn("raw connection binary event rejected: {s}", .{@errorName(err)});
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
                        self.events.publishClose(status, reason) catch |err| {
                            std.log.warn("raw connection close event rejected: {s}", .{@errorName(err)});
                        };
                        return;
                    },
                } else {
                    if (self.close_requested.load(.acquire)) {
                        flushCloseDirect(self, socket);
                        return;
                    }
                    self.publishCloseUnlessExplicit(null, "EOF");
                    return;
                }
            }
        },
    }
}

fn flushCloseDirect(
    self: *MessageConnection.Self,
    socket: *WebSocket.Connection,
) void {
    const deadline = std.Io.Timestamp.now(self.io, .awake).nanoseconds + std.time.ns_per_s;
    while (self.send_queue.pop()) |frame| {
        defer self.alloc.free(frame);
        if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline) break;
        socket.sendEncoded(frame) catch break;
    }
    if (self.close_frame.items.len != 0 and
        std.Io.Timestamp.now(self.io, .awake).nanoseconds < deadline)
    {
        socket.sendEncoded(self.close_frame.items) catch |err| {
            std.log.warn("raw connection close frame send failed: {s}", .{@errorName(err)});
        };
    }
}

pub fn runFed(self: *MessageConnection.Self) void {
    var codec = WebSocket.Client.init(
        self.alloc,
        self.io,
        self.host,
        self.path,
        self.protocol,
        MessageConnection.max_message,
    ) catch |err| {
        self.publishCloseUnlessExplicit(null, @errorName(err));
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
            self.publishFedEOF();
            return;
        }
        if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= fed_handshake_deadline_ns) {
            self.publishCloseUnlessExplicit(null, "HandshakeTimeout");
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
        self.publishFedEOF();
        return;
    }

    self.events.publishWire(codec.request) catch |err| {
        std.log.warn("raw connection wire event rejected: {s}", .{@errorName(err)});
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

        self.drainFedSend();

        if (self.feed_queue.isEOF() and self.feed_queue.isEmpty()) {
            self.publishFedEOF();
            return;
        }

        while (self.feed_queue.pop()) |chunk| {
            defer self.alloc.free(chunk);
            var remaining = chunk;
            while (codec.next(&remaining) catch |err| {
                self.publishCloseUnlessExplicit(null, @errorName(err));
                return;
            }) |event| {
                switch (event) {
                    .opened => {
                        opened = true;
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                        if (!self.publishOpenEvent()) return;
                    },
                    .rejected => |status| {
                        publishHTTPRejected(self, status);
                        return;
                    },
                    .text => |payload| {
                        self.events.publishMessage(1, payload) catch |err| {
                            std.log.warn("raw connection text event rejected: {s}", .{@errorName(err)});
                            return;
                        };
                        last_activity_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
                    },
                    .binary => |payload| {
                        self.events.publishMessage(2, payload) catch |err| {
                            std.log.warn("raw connection binary event rejected: {s}", .{@errorName(err)});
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
                            self.events.publishWire(frame.written()) catch |err| {
                                std.log.warn("raw connection pong wire event rejected: {s}", .{@errorName(err)});
                            };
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
                        WebSocket.encode(self.io, &frame.writer, 8, copy[0..payload.len]) catch |err| {
                            std.log.warn("raw connection close frame encode failed: {s}", .{@errorName(err)});
                        };
                        self.events.publishWire(frame.written()) catch |err| {
                            std.log.warn("raw connection close wire event rejected: {s}", .{@errorName(err)});
                        };
                        const status = if (payload.len == 0)
                            @as(?u16, 1005)
                        else
                            @as(?u16, std.mem.readInt(u16, payload[0..2], .big));
                        const reason = if (payload.len > 2) payload[2..] else "";
                        self.events.publishClose(status, reason) catch |err| {
                            std.log.warn("raw connection close event rejected: {s}", .{@errorName(err)});
                        };
                        return;
                    },
                }
            }
        }

        if (!opened) {
            if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= handshake_deadline_ns) {
                self.publishCloseUnlessExplicit(null, "HandshakeTimeout");
                return;
            }
        } else {
            const now = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
            if (ping_pending) {
                if (now - ping_sent_ns >= 10 * std.time.ns_per_s) {
                    self.publishCloseUnlessExplicit(null, "KeepaliveTimeout");
                    return;
                }
            } else if (now - last_activity_ns >= 30 * std.time.ns_per_s) {
                var ping_payload = "rexel".*;
                var frame: std.Io.Writer.Allocating = .init(self.alloc);
                defer frame.deinit();
                WebSocket.encode(self.io, &frame.writer, 9, &ping_payload) catch |err| {
                    std.log.warn("raw connection ping encode failed: {s}", .{@errorName(err)});
                };
                self.events.publishWire(frame.written()) catch |err| {
                    std.log.warn("raw connection ping wire event rejected: {s}", .{@errorName(err)});
                };
                ping_pending = true;
                ping_sent_ns = now;
            }
        }

        if (self.stopped.load(.acquire) or self.explicit_close.load(.acquire)) return;
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }
        self.drainFedSend();
        if (self.feed_queue.isEOF() and self.feed_queue.isEmpty()) {
            self.publishFedEOF();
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
