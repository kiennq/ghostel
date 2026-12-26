const std = @import("std");
const GenericFraming = @import("GenericFraming.zig");
const GenericTransport = @import("GenericTransport.zig");
const TerminalStream = @import("TerminalStream.zig");

fn initLineFramer(stream: *const TerminalStream) !?GenericFraming.LineFramer {
    if (stream.framing != .lines) return null;
    return try GenericFraming.LineFramer.init(
        stream.alloc,
        stream.line_separator,
        stream.line_max_length,
    );
}

pub fn runDirect(stream: *TerminalStream, endpoint: GenericTransport.Endpoint) !void {
    const wake = if (stream.direct_wake) |*event| event else null;
    var transport = try GenericTransport.open(stream.io, endpoint, &stream.stopped, wake);
    defer transport.deinit(stream.io);
    try stream.checkRunning();
    try stream.transportReady();

    var input = stream.genericDelimitedInput();
    defer input.pending.deinit(stream.alloc);
    var framer = try initLineFramer(stream);
    defer if (framer) |*line| line.deinit();
    const line = if (framer) |*value| value else null;

    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        if (wake) |event| event.reset();
        while (stream.command_queue.pop()) |command| {
            switch (command) {
                .send => |item| {
                    defer stream.alloc.free(item.bytes);
                    const deadline = std.Io.Timestamp.now(stream.io, .awake).nanoseconds +
                        std.time.ns_per_s;
                    try transport.sendAllDeadline(stream.io, &stream.stopped, item.bytes, deadline, wake);
                },
                else => if (try stream.processTerminalCommand(command, &input, line)) return,
            }
        }
        try stream.checkRunning();
        if (!stream.command_queue.isEmpty() or stream.command_wake.swap(false, .acq_rel)) continue;
        switch (try transport.readOnceDeadline(stream.io, &stream.stopped, &buffer, null, wake)) {
            .data => |count| try stream.processGenericChunk(line, &input, buffer[0..count], false, 0),
            .would_block => continue,
            .eof => return stream.finishGenericLineFramer(line, &input),
        }
    }
}

pub fn runFed(stream: *TerminalStream) !void {
    var input = stream.genericDelimitedInput();
    defer input.pending.deinit(stream.alloc);
    var framer = try initLineFramer(stream);
    defer if (framer) |*line| line.deinit();
    const line = if (framer) |*value| value else null;
    try stream.transportReady();

    while (true) {
        stream.feed_event.reset();
        while (stream.command_queue.pop()) |command| {
            switch (command) {
                .send => |item| {
                    defer stream.alloc.free(item.bytes);
                    try stream.events.publishTerminalWire(&stream.writer, item.bytes);
                },
                .close => {
                    try stream.finishGenericLineFramer(line, &input);
                    if (try stream.processTerminalCommand(command, &input, line)) return;
                },
                else => if (try stream.processTerminalCommand(command, &input, line)) return,
            }
        }
        try stream.checkRunning();
        if (!stream.command_queue.isEmpty() or stream.command_wake.swap(false, .acq_rel)) continue;
        if (stream.command_queue.isEOF()) return;
        try stream.feed_event.wait(stream.io);
    }
}
