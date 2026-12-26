const std = @import("std");
const builtin = @import("builtin");

pub const handshake_timeout_ns: i96 = 5 * std.time.ns_per_s;

pub const Endpoint = union(enum) {
    tcp: struct {
        host: []const u8,
        port: u16,
    },
    named_pipe: []const u8,
};

pub const ReadResult = union(enum) {
    data: usize,
    would_block,
    eof,
};

pub fn deadlineMilliseconds(now_ns: i96, deadline_ns: i96) c_int {
    if (deadline_ns <= now_ns) return 0;
    const remaining = deadline_ns - now_ns;
    const milliseconds = @divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    if (milliseconds <= 0) return 1;
    if (milliseconds > std.math.maxInt(c_int)) return std.math.maxInt(c_int);
    return @intCast(milliseconds);
}

pub fn deadlineMillisecondsDword(now_ns: i96, deadline_ns: i96) c_ulong {
    return @intCast(deadlineMilliseconds(now_ns, deadline_ns));
}

pub const Wake = struct {
    handle: if (builtin.os.tag == .windows) @import("windows_c").HANDLE else [2]std.posix.fd_t,

    pub fn init() !Wake {
        if (comptime builtin.os.tag == .windows) {
            const c = @import("windows_c");
            const handle = c.CreateEventW(null, c.TRUE, c.FALSE, null);
            if (handle == null or handle == c.INVALID_HANDLE_VALUE) return error.WakeEventUnavailable;
            return .{ .handle = handle };
        }
        return .{ .handle = try std.Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }) };
    }

    pub fn deinit(self: *Wake) void {
        if (comptime builtin.os.tag == .windows) {
            _ = @import("windows_c").CloseHandle(self.handle);
        } else {
            for (self.handle) |fd| std.Io.Threaded.closeFd(fd);
        }
    }

    pub fn set(self: *Wake) void {
        if (comptime builtin.os.tag == .windows) {
            const c = @import("windows_c");
            if (c.SetEvent(self.handle) == 0) {
                std.log.warn("raw connection wake failed: {d}", .{c.GetLastError()});
            }
            return;
        }
        const byte = [_]u8{1};
        while (true) {
            switch (std.posix.errno(std.posix.system.write(self.handle[1], &byte, byte.len))) {
                .SUCCESS => return,
                .INTR => continue,
                .AGAIN => return,
                else => |err| {
                    std.log.warn("raw connection wake failed: {s}", .{@tagName(err)});
                    return;
                },
            }
        }
    }

    pub fn reset(self: *Wake) void {
        if (comptime builtin.os.tag == .windows) {
            const c = @import("windows_c");
            if (c.ResetEvent(self.handle) == 0) {
                std.log.warn("raw connection wake reset failed: {d}", .{c.GetLastError()});
            }
            return;
        }
        var bytes: [64]u8 = undefined;
        while (true) {
            const result = std.posix.system.read(self.handle[0], &bytes, bytes.len);
            switch (std.posix.errno(result)) {
                .SUCCESS => if (result == 0) return,
                .INTR => continue,
                .AGAIN => return,
                else => |err| {
                    std.log.warn("raw connection wake reset failed: {s}", .{@tagName(err)});
                    return;
                },
            }
        }
    }
};

const WindowsHandle = if (builtin.os.tag == .windows) @import("windows_c").HANDLE else usize;

pub const WindowsWaitResult = enum {
    ready,
    wake,
    timeout,
    failed,
};

pub fn waitWindowsObject(wake: ?*Wake, object: WindowsHandle, timeout: c_ulong) WindowsWaitResult {
    if (comptime builtin.os.tag != .windows) return .failed;
    const c = @import("windows_c");
    const wait = if (wake) |w| blk: {
        var handles = [_]c.HANDLE{ w.handle, object };
        break :blk c.WaitForMultipleObjects(2, &handles, c.FALSE, timeout);
    } else c.WaitForSingleObject(object, timeout);
    if (wake != null and wait == c.WAIT_OBJECT_0) return .wake;
    if (wait == c.WAIT_TIMEOUT) return .timeout;
    if (wait == c.WAIT_ABANDONED or wait == c.WAIT_FAILED) return .failed;
    if (wait != c.WAIT_OBJECT_0 + @as(c.DWORD, if (wake == null) 0 else 1)) return .failed;
    return .ready;
}

const TcpBackend = switch (builtin.os.tag) {
    .windows => @import("WindowsTcpTransport.zig"),
    else => @import("PosixTcpTransport.zig"),
};

const NamedPipeBackend = if (builtin.os.tag == .windows)
    @import("WindowsNamedPipeTransport.zig")
else
    struct {
        pub const Transport = struct {};
    };

pub const Transport = union(enum) {
    tcp: TcpBackend.Transport,
    named_pipe: NamedPipeBackend.Transport,

    pub fn deinit(self: *Transport, io: std.Io) void {
        switch (self.*) {
            .tcp => |*tcp| tcp.deinit(io),
            .named_pipe => |*pipe| {
                if (comptime builtin.os.tag == .windows) pipe.deinit(io);
            },
        }
    }

    pub fn sendAllDeadline(
        self: *Transport,
        io: std.Io,
        stop: *const std.atomic.Value(bool),
        data: []const u8,
        deadline_ns: i96,
        wake: ?*Wake,
    ) !void {
        switch (self.*) {
            .tcp => |*tcp| try tcp.sendAllDeadline(io, stop, data, deadline_ns, wake),
            .named_pipe => |*pipe| {
                if (comptime builtin.os.tag == .windows) {
                    try pipe.sendAllDeadline(io, stop, data, deadline_ns, wake);
                } else {
                    return error.UnsupportedNamedPipe;
                }
            },
        }
    }

    pub fn readOnceDeadline(
        self: *Transport,
        io: std.Io,
        stop: *const std.atomic.Value(bool),
        buffer: []u8,
        deadline_ns: ?i96,
        wake: ?*Wake,
    ) !ReadResult {
        switch (self.*) {
            .tcp => |*tcp| return tcp.readOnceDeadline(io, stop, buffer, deadline_ns, wake),
            .named_pipe => |*pipe| {
                if (comptime builtin.os.tag == .windows) {
                    return pipe.readOnceDeadline(io, stop, buffer, deadline_ns, wake);
                } else {
                    return error.UnsupportedNamedPipe;
                }
            },
        }
    }
};

pub fn open(
    io: std.Io,
    endpoint: Endpoint,
    stop: *const std.atomic.Value(bool),
    wake: ?*Wake,
) !Transport {
    if (stop.load(.seq_cst)) return error.Stopped;
    return switch (endpoint) {
        .tcp => |tcp| blk: {
            if (tcp.host.len == 0 or tcp.port == 0) return error.InvalidTcpEndpoint;
            var host = tcp.host;
            if (host[0] == '[' and std.mem.findScalar(u8, host, ']') == host.len - 1) {
                host = host[1 .. host.len - 1];
                if (host.len > 2048) return error.InvalidTcpEndpoint;
            }
            break :blk .{ .tcp = try TcpBackend.open(io, host, tcp.port, stop, wake) };
        },
        .named_pipe => |name| {
            if (comptime builtin.os.tag != .windows) return error.UnsupportedNamedPipe;
            return .{ .named_pipe = try NamedPipeBackend.open(io, name, stop, wake) };
        },
    };
}

test "generic transport wake is immediate and rearmable" {
    var wake = try Wake.init();
    defer wake.deinit();

    wake.set();
    if (comptime builtin.os.tag == .windows) {
        const c = @import("windows_c");
        try std.testing.expect(c.WaitForSingleObject(wake.handle, 0) == c.WAIT_OBJECT_0);
    } else {
        var fds = [_]std.posix.pollfd{
            .{ .fd = wake.handle[0], .events = std.posix.POLL.IN, .revents = undefined },
        };
        try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 0));
        try std.testing.expect(fds[0].revents & std.posix.POLL.IN != 0);
    }

    wake.reset();
    if (comptime builtin.os.tag == .windows) {
        const c = @import("windows_c");
        try std.testing.expect(c.WaitForSingleObject(wake.handle, 0) == c.WAIT_TIMEOUT);
    } else {
        var fds = [_]std.posix.pollfd{
            .{ .fd = wake.handle[0], .events = std.posix.POLL.IN, .revents = undefined },
        };
        try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
    }

    wake.set();
    if (comptime builtin.os.tag == .windows) {
        const c = @import("windows_c");
        try std.testing.expect(c.WaitForSingleObject(wake.handle, 0) == c.WAIT_OBJECT_0);
    } else {
        var fds = [_]std.posix.pollfd{
            .{ .fd = wake.handle[0], .events = std.posix.POLL.IN, .revents = undefined },
        };
        try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 0));
    }
    wake.reset();
}

test "generic transport stop wake unblocks a blocked operation" {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var wake = try Wake.init();
    defer wake.deinit();

    var started: std.Io.Event = .unset;
    var finished: std.Io.Event = .unset;
    var ready: std.atomic.Value(bool) = .init(false);
    const Waiter = struct {
        fn run(
            wake_handle: *Wake,
            io: std.Io,
            started_event: *std.Io.Event,
            finished_event: *std.Io.Event,
            ready_result: *std.atomic.Value(bool),
        ) void {
            started_event.set(io);
            if (comptime builtin.os.tag == .windows) {
                const c = @import("windows_c");
                ready_result.store(
                    c.WaitForSingleObject(wake_handle.handle, 1000) == c.WAIT_OBJECT_0,
                    .release,
                );
            } else {
                var fds = [_]std.posix.pollfd{
                    .{ .fd = wake_handle.handle[0], .events = std.posix.POLL.IN, .revents = undefined },
                };
                const ready_count = std.posix.poll(&fds, 1000) catch 0;
                ready_result.store(ready_count != 0 and
                    fds[0].revents & std.posix.POLL.IN != 0, .release);
            }
            finished_event.set(io);
        }
    };
    const thread = try std.Thread.spawn(.{}, Waiter.run, .{
        &wake,
        threaded.io(),
        &started,
        &finished,
        &ready,
    });

    try started.wait(threaded.io());
    const start_ns = std.Io.Timestamp.now(threaded.io(), .awake).nanoseconds;
    wake.set();
    try finished.waitTimeout(
        threaded.io(),
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromMilliseconds(1000),
        } },
    );
    const elapsed_ns = std.Io.Timestamp.now(threaded.io(), .awake).nanoseconds - start_ns;
    thread.join();
    try std.testing.expect(ready.load(.acquire));
    try std.testing.expect(elapsed_ns < 250 * std.time.ns_per_ms);
}

test "generic transport deadline waits use remaining time" {
    try std.testing.expectEqual(@as(c_int, 0), deadlineMilliseconds(100, 100));
    try std.testing.expectEqual(@as(c_int, 1), deadlineMilliseconds(
        100,
        100 + std.time.ns_per_ms,
    ));
    try std.testing.expectEqual(@as(c_int, 2), deadlineMilliseconds(
        100,
        100 + std.time.ns_per_ms + 1,
    ));
}
