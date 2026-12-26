const std = @import("std");

const GenericFraming = @import("GenericFraming.zig");
const GenericTransport = @import("GenericTransport.zig");
const MessageConnection = @import("MessageConnection.zig");

fn initLineFramer(self: *MessageConnection.Self) !?GenericFraming.LineFramer {
    if (self.framing != .lines) return null;
    return try GenericFraming.LineFramer.init(
        self.alloc,
        self.line_separator,
        self.line_max_length,
    );
}

fn deliverChunk(
    self: *MessageConnection.Self,
    framer: ?*GenericFraming.LineFramer,
    chunk: []const u8,
) bool {
    if (framer) |line_framer| {
        line_framer.feed(chunk) catch |err| {
            self.publishCloseEvent(null, @errorName(err));
            return false;
        };
        while (true) {
            const line = line_framer.takeLine() catch |err| {
                self.publishCloseEvent(null, @errorName(err));
                return false;
            };
            const payload = line orelse break;
            self.events.publishMessage(2, payload) catch |err| {
                std.log.warn("raw connection line event rejected: {s}", .{@errorName(err)});
                self.alloc.free(payload);
                return false;
            };
            self.alloc.free(payload);
        }
    } else {
        self.events.publishMessage(2, chunk) catch |err| {
            std.log.warn("raw connection data event rejected: {s}", .{@errorName(err)});
            return false;
        };
    }
    return true;
}

fn finishChunkStream(
    self: *MessageConnection.Self,
    framer: ?*GenericFraming.LineFramer,
    reason: []const u8,
) bool {
    if (framer) |line_framer| {
        const final_line = line_framer.finish() catch |err| {
            self.publishCloseUnlessExplicit(null, @errorName(err));
            return false;
        };
        if (final_line) |payload| {
            self.events.publishMessage(2, payload) catch |err| {
                std.log.warn("raw connection final line event rejected: {s}", .{@errorName(err)});
                self.alloc.free(payload);
                return false;
            };
            self.alloc.free(payload);
        }
    }
    self.publishCloseUnlessExplicit(null, reason);
    return true;
}

pub fn runDirectFraming(
    self: *MessageConnection.Self,
    endpoint: GenericTransport.Endpoint,
) void {
    var transport = GenericTransport.open(
        self.io,
        endpoint,
        &self.stopped,
        if (self.direct_wake) |*wake| wake else null,
    ) catch |err| {
        self.publishCloseUnlessExplicit(null, @errorName(err));
        return;
    };
    defer transport.deinit(self.io);

    if (self.explicit_close.load(.acquire)) return;
    if (!self.publishOpenEvent()) return;

    var line_framer = initLineFramer(self) catch |err| {
        self.publishCloseEvent(null, @errorName(err));
        return;
    };
    defer if (line_framer) |*framer| framer.deinit();

    while (!self.stopped.load(.acquire)) {
        if (self.direct_wake) |*wake| wake.reset();
        if (self.close_requested.load(.acquire)) {
            flushCloseGeneric(self, &transport);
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
                self.publishCloseUnlessExplicit(null, @errorName(err));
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
            self.publishCloseUnlessExplicit(null, @errorName(err));
            return;
        };

        switch (read_result) {
            .data => |count| {
                const framer = if (line_framer) |*active| active else null;
                if (!deliverChunk(self, framer, receive_buffer[0..count])) return;
            },
            .would_block => continue,
            .eof => {
                const framer = if (line_framer) |*active| active else null;
                _ = finishChunkStream(self, framer, "EOF");
                return;
            },
        }
    }
}

fn flushCloseGeneric(
    self: *MessageConnection.Self,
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
}

pub fn runFedFraming(self: *MessageConnection.Self) void {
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
            self.publishFedEOF();
            return;
        }
        if (self.feed_ready.load(.acquire)) break;
        self.feed_event.wait(self.io) catch |err| switch (err) {
            error.Canceled => return,
            else => return,
        };
    }

    if (!self.publishOpenEvent()) return;

    var line_framer = initLineFramer(self) catch |err| {
        self.publishCloseEvent(null, @errorName(err));
        return;
    };
    defer if (line_framer) |*framer| framer.deinit();

    while (!self.stopped.load(.acquire) and !self.explicit_close.load(.acquire)) {
        self.feed_event.reset();
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }

        self.drainFedSend();

        while (self.feed_queue.pop()) |chunk| {
            defer self.alloc.free(chunk);
            const framer = if (line_framer) |*active| active else null;
            if (!deliverChunk(self, framer, chunk)) return;
        }

        if (self.stopped.load(.acquire) or self.explicit_close.load(.acquire)) return;
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }
        self.drainFedSend();
        if (self.close_requested.load(.acquire)) {
            self.flushCloseFed();
            return;
        }
        if (self.feed_queue.isEOF() and self.feed_queue.isEmpty()) {
            const reason = if (self.eofReason().len != 0) self.eofReason() else "EOF";
            const framer = if (line_framer) |*active| active else null;
            _ = finishChunkStream(self, framer, reason);
            return;
        }
        self.feed_event.wait(self.io) catch |err| switch (err) {
            error.Canceled => return,
            else => return,
        };
    }
}
