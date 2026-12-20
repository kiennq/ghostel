const std = @import("std");
const builtin = @import("builtin");
const GenericTransport = @import("GenericTransport.zig");

const SocketWait = union(enum) {
    ready: @FieldType(std.posix.pollfd, "revents"),
    wake,
    timeout,
};

fn waitSocket(
    fd: std.posix.fd_t,
    events: @FieldType(std.posix.pollfd, "events"),
    stop: *const std.atomic.Value(bool),
    wake: ?*GenericTransport.Wake,
    timeout: c_int,
) !SocketWait {
    var fds = [_]std.posix.pollfd{
        .{ .fd = fd, .events = events, .revents = 0 },
        .{ .fd = if (wake) |w| w.handle[0] else -1, .events = std.posix.POLL.IN, .revents = 0 },
    };
    if (try std.posix.poll(&fds, timeout) == 0) return .timeout;
    if (stop.load(.seq_cst)) return error.Stopped;
    if (fds[1].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0)
        return error.WakeEventUnavailable;
    if (fds[1].revents & std.posix.POLL.IN != 0) return .wake;
    if (fds[0].revents & std.posix.POLL.NVAL != 0) return error.ConnectionClosed;
    return .{ .ready = fds[0].revents };
}

fn socketFailed(fd: std.posix.fd_t) bool {
    var so_error: c_int = 0;
    var len: std.posix.socklen_t = @sizeOf(c_int);
    const result = std.posix.system.getsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.ERROR,
        @ptrCast(&so_error),
        &len,
    );
    return std.posix.errno(result) != .SUCCESS or so_error != 0;
}

pub const Transport = struct {
    fd: std.posix.fd_t,

    pub fn deinit(self: *Transport, _: std.Io) void {
        std.Io.Threaded.closeFd(self.fd);
    }

    pub fn sendAllDeadline(
        self: *Transport,
        io: std.Io,
        stop: *const std.atomic.Value(bool),
        data: []const u8,
        deadline_ns: i96,
        wake: ?*GenericTransport.Wake,
    ) !void {
        if (data.len == 0) return;
        if (stop.load(.seq_cst)) return error.Stopped;

        var offset: usize = 0;
        while (offset < data.len) {
            if (stop.load(.seq_cst)) return error.Stopped;
            if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
                return error.OperationTimeout;
            }

            const send_flags: u32 = if (comptime @hasDecl(std.posix.MSG, "NOSIGNAL"))
                std.posix.MSG.NOSIGNAL
            else
                0;
            const sent_result = std.posix.system.sendto(
                self.fd,
                data[offset..].ptr,
                data.len - offset,
                send_flags,
                null,
                0,
            );
            switch (std.posix.errno(sent_result)) {
                .SUCCESS => {
                    if (sent_result == 0) return error.ConnectionClosed;
                    offset += @intCast(sent_result);
                    continue;
                },
                .INTR => continue,
                .AGAIN => {},
                .PIPE, .NOTCONN => return error.SocketUnconnected,
                .CONNRESET => return error.ConnectionClosed,
                .TIMEDOUT => return error.OperationTimeout,
                .NETDOWN => return error.NetworkDown,
                .NETUNREACH => return error.NetworkUnreachable,
                .HOSTUNREACH => return error.HostUnreachable,
                .NOBUFS, .NOMEM => return error.SystemResources,
                else => return error.IoFailed,
            }

            const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
            if (now_ns >= deadline_ns) return error.OperationTimeout;
            const timeout = GenericTransport.deadlineMilliseconds(now_ns, deadline_ns);
            switch (try waitSocket(self.fd, std.posix.POLL.OUT, stop, wake, timeout)) {
                .timeout => continue,
                .wake => wake.?.reset(),
                .ready => |revents| if (revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0 and
                    socketFailed(self.fd))
                {
                    return error.ConnectionClosed;
                },
            }
        }
    }

    pub fn readOnceDeadline(
        self: *Transport,
        io: std.Io,
        stop: *const std.atomic.Value(bool),
        buffer: []u8,
        deadline_ns: ?i96,
        wake: ?*GenericTransport.Wake,
    ) !GenericTransport.ReadResult {
        if (buffer.len == 0) return .would_block;
        if (stop.load(.seq_cst)) return error.Stopped;
        if (deadline_ns) |deadline| {
            if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) {
                return error.OperationTimeout;
            }
        }

        while (true) {
            const recv_result = std.posix.system.recvfrom(
                self.fd,
                @ptrCast(buffer.ptr),
                buffer.len,
                std.posix.MSG.DONTWAIT,
                null,
                null,
            );
            switch (std.posix.errno(recv_result)) {
                .SUCCESS => return if (recv_result == 0) .eof else .{ .data = @intCast(recv_result) },
                .INTR => continue,
                .AGAIN => {},
                .CONNRESET => return .eof,
                .CONNABORTED => return error.ConnectionClosed,
                .TIMEDOUT => return error.ConnectionTimedOut,
                .PIPE, .NOTCONN => return error.SocketUnconnected,
                .NETDOWN => return error.NetworkDown,
                .NETUNREACH => return error.NetworkUnreachable,
                .HOSTUNREACH => return error.HostUnreachable,
                .NOBUFS, .NOMEM => return error.SystemResources,
                else => |err| return std.posix.unexpectedErrno(err),
            }

            if (stop.load(.seq_cst)) return error.Stopped;
            if (deadline_ns) |deadline| {
                if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) {
                    return .would_block;
                }
            }

            const timeout: c_int = if (deadline_ns) |deadline|
                GenericTransport.deadlineMilliseconds(
                    std.Io.Timestamp.now(io, .awake).nanoseconds,
                    deadline,
                )
            else
                -1;
            if (try waitSocket(self.fd, std.posix.POLL.IN, stop, wake, timeout) == .wake)
                return .would_block;
        }
    }
};

pub fn open(
    io: std.Io,
    host: []const u8,
    port: u16,
    stop: *const std.atomic.Value(bool),
    wake: ?*GenericTransport.Wake,
) !Transport {
    if (host.len == 0 or port == 0) return error.InvalidTcpEndpoint;

    if (std.Io.net.IpAddress.parse(host, port)) |address| {
        return openAddress(io, address, stop, wake);
    } else |_| {}

    const name = try std.Io.net.HostName.init(host);
    var lookup_results: [32]std.Io.net.HostName.LookupResult = undefined;
    var lookup_queue: std.Io.Queue(std.Io.net.HostName.LookupResult) =
        .init(&lookup_results);
    var lookup_future = io.async(std.Io.net.HostName.lookup, .{
        name,
        io,
        &lookup_queue,
        .{ .port = port },
    });
    defer lookup_future.cancel(io) catch |err| {
        std.log.debug("tcp host lookup cancel failed: {s}", .{@errorName(err)});
    };

    var last_error: ?anyerror = null;
    while (lookup_queue.getOne(io)) |result| switch (result) {
        .address => |address| {
            if (openAddress(io, address, stop, wake)) |stream| {
                return stream;
            } else |err| switch (err) {
                error.Stopped,
                error.HandshakeTimeout,
                => return err,
                else => |e| last_error = e,
            }
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => {
            lookup_future.await(io) catch |lookup_err| switch (lookup_err) {
                error.Canceled => return error.Canceled,
                else => |e| last_error = e,
            };
            return last_error orelse error.UnknownHostName;
        },
    }
}

fn openAddress(
    io: std.Io,
    address: std.Io.net.IpAddress,
    stop: *const std.atomic.Value(bool),
    wake: ?*GenericTransport.Wake,
) !Transport {
    const family: u32 = switch (address) {
        .ip4 => std.posix.AF.INET,
        .ip6 => std.posix.AF.INET6,
    };
    const socket_type: u32 = std.posix.SOCK.STREAM |
        if (comptime @hasDecl(std.posix.SOCK, "CLOEXEC"))
            std.posix.SOCK.CLOEXEC
        else
            0;
    const socket_result = std.posix.system.socket(
        family,
        socket_type,
        std.posix.IPPROTO.TCP,
    );
    const fd = switch (std.posix.errno(socket_result)) {
        .SUCCESS => @as(std.posix.fd_t, @intCast(socket_result)),
        .MFILE, .NFILE => return error.SystemResources,
        .NOMEM => return error.SystemResources,
        .PROTOTYPE, .PROTONOSUPPORT, .PFNOSUPPORT, .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        else => return error.NetworkUnavailable,
    };
    errdefer std.Io.Threaded.closeFd(fd);

    const cloexec_result = std.posix.system.fcntl(
        fd,
        std.posix.F.SETFD,
        @as(c_int, std.posix.FD_CLOEXEC),
    );
    if (std.posix.errno(cloexec_result) != .SUCCESS) return error.IoFailed;

    if (comptime builtin.os.tag == .macos) {
        if (comptime @hasDecl(std.posix.SO, "NOSIGPIPE")) {
            var enabled: c_int = 1;
            try std.posix.setsockopt(
                fd,
                std.posix.SOL.SOCKET,
                std.posix.SO.NOSIGPIPE,
                std.mem.asBytes(&enabled),
            );
        }
    }

    const flags_result = std.posix.system.fcntl(
        fd,
        std.posix.F.GETFL,
        @as(c_int, 0),
    );
    if (std.posix.errno(flags_result) != .SUCCESS) return error.IoFailed;
    const flags = @as(u32, @intCast(flags_result));
    const nonblocking = flags | @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    const set_result = std.posix.system.fcntl(
        fd,
        std.posix.F.SETFL,
        @as(c_int, @bitCast(nonblocking)),
    );
    if (std.posix.errno(set_result) != .SUCCESS) return error.IoFailed;

    var addr_storage: std.Io.Threaded.PosixAddress = undefined;
    const addr_len = std.Io.Threaded.addressToPosix(&address, &addr_storage);
    const addr_ptr: *const std.posix.sockaddr = @ptrCast(&addr_storage.any);

    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + GenericTransport.handshake_timeout_ns;
    const connect_result = std.posix.system.connect(fd, addr_ptr, addr_len);
    var connecting = false;
    switch (std.posix.errno(connect_result)) {
        .SUCCESS => {},
        .INPROGRESS, .ALREADY, .INTR, .AGAIN => connecting = true,
        .CONNREFUSED, .CONNRESET, .NOTCONN => return error.ConnectionRefused,
        .NETDOWN => return error.NetworkDown,
        .NETUNREACH => return error.NetworkUnreachable,
        .HOSTUNREACH => return error.HostUnreachable,
        .TIMEDOUT => return error.HandshakeTimeout,
        else => return error.ConnectionRefused,
    }

    if (!connecting) return .{ .fd = fd };

    while (true) {
        if (stop.load(.seq_cst)) return error.Stopped;
        const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (now_ns >= deadline_ns) return error.HandshakeTimeout;

        const timeout = GenericTransport.deadlineMilliseconds(now_ns, deadline_ns);
        switch (try waitSocket(fd, std.posix.POLL.OUT, stop, wake, timeout)) {
            .timeout => continue,
            .wake => {
                wake.?.reset();
                continue;
            },
            .ready => |revents| if (revents == 0) continue,
        }
        if (socketFailed(fd)) return error.ConnectionRefused;
        return .{ .fd = fd };
    }
}
