const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

pub const poll_interval_ms: i32 = 250;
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

const windows_api = if (builtin.os.tag == .windows) struct {
    pub const SOCKET = usize;
    pub const INVALID_SOCKET: SOCKET = std.math.maxInt(SOCKET);
    pub const SOCKET_ERROR: c_int = -1;
    pub const WSAEVENT = @import("windows_c").HANDLE;

    pub const WSAData = if (builtin.cpu.arch == .x86_64) extern struct {
        wVersion: u16,
        wHighVersion: u16,
        iMaxSockets: u16,
        iMaxUdpDg: u16,
        lpVendorInfo: ?*anyopaque,
        szDescription: [257]u8,
        szSystemStatus: [129]u8,
    } else extern struct {
        wVersion: u16,
        wHighVersion: u16,
        szDescription: [257]u8,
        szSystemStatus: [129]u8,
        iMaxSockets: u16,
        iMaxUdpDg: u16,
        lpVendorInfo: ?*anyopaque,
    };

    pub const timeval = extern struct {
        sec: c_long,
        usec: c_long,
    };

    pub const fd_set = extern struct {
        fd_count: c_uint,
        fd_array: [64]SOCKET,
    };

    pub const sockaddr = extern struct {
        family: u16,
        data: [14]u8,
    };

    pub const addrinfo = extern struct {
        ai_flags: c_int,
        ai_family: c_int,
        ai_socktype: c_int,
        ai_protocol: c_int,
        ai_addrlen: usize,
        ai_canonname: ?[*:0]u8,
        ai_addr: ?*sockaddr,
        ai_next: ?*addrinfo,
    };

    pub const WSANETWORKEVENTS = extern struct {
        lNetworkEvents: c_long,
        iErrorCode: [10]c_int,
    };

    pub const AF_UNSPEC: c_int = 0;
    pub const SOCK_STREAM: c_int = 1;
    pub const IPPROTO_TCP: c_int = 6;
    pub const FIONBIO: c_long = @as(c_long, @bitCast(@as(u32, 0x8004667E)));
    pub const SOL_SOCKET: c_int = 65535;
    pub const SO_ERROR: c_int = 4103;
    pub const FD_READ: c_long = 1 << 0;
    pub const FD_CLOSE_BIT = 5;
    pub const FD_CLOSE: c_long = 1 << FD_CLOSE_BIT;

    pub const WSAEWOULDBLOCK: c_int = 10035;
    pub const WSAEINPROGRESS: c_int = 10036;
    pub const WSAEALREADY: c_int = 10037;
    pub const WSAEINVAL: c_int = 10022;

    pub extern "ws2_32" fn WSAStartup(
        wVersionRequested: u16,
        lpWSAData: ?*WSAData,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn WSACleanup() callconv(.winapi) c_int;
    pub extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    pub extern "ws2_32" fn WSACreateEvent() callconv(.winapi) WSAEVENT;
    pub extern "ws2_32" fn WSACloseEvent(hEvent: WSAEVENT) callconv(.winapi) c_int;
    pub extern "ws2_32" fn WSAEventSelect(
        s: SOCKET,
        hEventObject: WSAEVENT,
        lNetworkEvents: c_long,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn WSAEnumNetworkEvents(
        s: SOCKET,
        hEventObject: WSAEVENT,
        lpNetworkEvents: *WSANETWORKEVENTS,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn socket(
        af: c_int,
        type_: c_int,
        protocol: c_int,
    ) callconv(.winapi) SOCKET;
    pub extern "ws2_32" fn connect(
        s: SOCKET,
        name: *const sockaddr,
        namelen: c_int,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn recv(
        s: SOCKET,
        buf: [*]u8,
        len: c_int,
        flags: c_int,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn send(
        s: SOCKET,
        buf: [*]const u8,
        len: c_int,
        flags: c_int,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) c_int;
    pub extern "ws2_32" fn ioctlsocket(
        s: SOCKET,
        cmd: c_long,
        argp: *c_ulong,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn getsockopt(
        s: SOCKET,
        level: c_int,
        optname: c_int,
        optval: *c_int,
        optlen: *c_int,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn select(
        nfds: c_int,
        readfds: ?*fd_set,
        writefds: ?*fd_set,
        exceptfds: ?*fd_set,
        timeout: ?*const timeval,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn getaddrinfo(
        node: [*:0]const u8,
        service: [*:0]const u8,
        hints: *const addrinfo,
        result: **addrinfo,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn freeaddrinfo(res: *addrinfo) callconv(.winapi) void;
} else struct {};

const TcpHandle = if (builtin.os.tag == .windows) struct {
    socket: usize,
    read_event: windows_api.WSAEVENT,
    wsa_started: bool,
} else std.Io.net.Stream;

const PipeHandle = if (builtin.os.tag == .windows) struct {
    handle: @import("windows_c").HANDLE,
    read_event: @import("windows_c").HANDLE,
    write_event: @import("windows_c").HANDLE,
    read_pending: bool,
    read_overlapped: @import("windows_c").OVERLAPPED,
    read_buffer: [64 * 1024]u8,
    read_tail: [64 * 1024]u8,
    read_tail_len: usize,
} else struct {};

pub const Transport = union(enum) {
    tcp: TcpHandle,
    named_pipe: PipeHandle,

    pub fn deinit(self: *Transport, io: std.Io) void {
        switch (self.*) {
            .tcp => |*tcp| {
                if (comptime builtin.os.tag == .windows) {
                    _ = windows_api.closesocket(tcp.socket);
                    _ = windows_api.WSACloseEvent(tcp.read_event);
                    if (tcp.wsa_started) _ = windows_api.WSACleanup();
                    tcp.socket = windows_api.INVALID_SOCKET;
                    tcp.read_event = null;
                    tcp.wsa_started = false;
                } else {
                    tcp.close(io);
                }
            },
            .named_pipe => |*pipe| {
                if (comptime builtin.os.tag == .windows) {
                    const c = @import("windows_c");
                    if (pipe.read_pending) {
                        _ = c.CancelIoEx(pipe.handle, &pipe.read_overlapped);
                        var transferred: c.DWORD = 0;
                        _ = c.GetOverlappedResult(
                            pipe.handle,
                            &pipe.read_overlapped,
                            &transferred,
                            c.TRUE,
                        );
                        pipe.read_pending = false;
                    }
                    if (pipe.read_event != c.INVALID_HANDLE_VALUE) _ = c.CloseHandle(pipe.read_event);
                    if (pipe.write_event != c.INVALID_HANDLE_VALUE) _ = c.CloseHandle(pipe.write_event);
                    if (pipe.handle != c.INVALID_HANDLE_VALUE) _ = c.CloseHandle(pipe.handle);
                    pipe.read_event = c.INVALID_HANDLE_VALUE;
                    pipe.write_event = c.INVALID_HANDLE_VALUE;
                    pipe.handle = c.INVALID_HANDLE_VALUE;
                }
            },
        }
    }

    pub fn sendAllDeadline(
        self: *Transport,
        io: std.Io,
        stop: *const std.atomic.Value(bool),
        data: []const u8,
        deadline_ns: i96,
    ) !void {
        if (data.len == 0) return;
        if (stop.load(.seq_cst)) return error.Stopped;
        switch (self.*) {
            .tcp => |stream| try sendTcp(stream, io, stop, data, deadline_ns),
            .named_pipe => |*pipe| {
                if (comptime builtin.os.tag == .windows)
                    try sendPipe(pipe.handle, pipe.write_event, io, stop, data, deadline_ns)
                else
                    return error.UnsupportedNamedPipe;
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
        if (buffer.len == 0) return .would_block;
        if (stop.load(.seq_cst)) return error.Stopped;
        if (deadline_ns) |deadline| {
            if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) {
                return error.OperationTimeout;
            }
        }
        switch (self.*) {
            .tcp => |stream| return try readTcp(stream, io, stop, buffer, wake),
            .named_pipe => |*pipe| {
                if (comptime builtin.os.tag == .windows) {
                    return try readPipe(pipe, io, stop, buffer, deadline_ns, wake);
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
) !Transport {
    if (stop.load(.seq_cst)) return error.Stopped;
    return switch (endpoint) {
        .tcp => |tcp| .{ .tcp = try openTcp(io, tcp.host, tcp.port, stop) },
        .named_pipe => |name| {
            if (comptime builtin.os.tag != .windows) {
                return error.UnsupportedNamedPipe;
            } else {
                return .{ .named_pipe = try openNamedPipe(io, name, stop) };
            }
        },
    };
}

fn openTcp(
    io: std.Io,
    host: []const u8,
    port: u16,
    stop: *const std.atomic.Value(bool),
) !TcpHandle {
    if (host.len == 0 or port == 0) return error.InvalidTcpEndpoint;

    var literal_host: [2048]u8 = undefined;
    var host_text = host;
    if (host.len >= 2 and host[0] == '[') {
        if (std.mem.findScalar(u8, host, ']')) |end| {
            if (end == host.len - 1) {
                if (host[1..end].len > literal_host.len) return error.InvalidTcpEndpoint;
                @memcpy(literal_host[0..host[1..end].len], host[1..end]);
                host_text = literal_host[0..host[1..end].len];
            }
        }
    }

    if (comptime builtin.os.tag == .windows) {
        return openTcpWindows(io, host_text, port, stop);
    }

    if (std.Io.net.IpAddress.parse(host_text, port)) |address| {
        return std.Io.net.IpAddress.connect(
            &address,
            io,
            .{
                .mode = .stream,
                .protocol = .tcp,
                // Zig 0.17 panics for timed POSIX connects; the handshake stays bounded.
                .timeout = .none,
            },
        );
    } else |_| {}

    const name = try std.Io.net.HostName.init(host_text);
    return try std.Io.net.HostName.connect(
        name,
        io,
        port,
        .{
            .mode = .stream,
            .protocol = .tcp,
            .timeout = .none,
        },
    );
}

fn openTcpWindows(
    io: std.Io,
    host: []const u8,
    port: u16,
    stop: *const std.atomic.Value(bool),
) !TcpHandle {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedTcpTransport;

    var wsa_data: windows_api.WSAData = undefined;
    if (windows_api.WSAStartup(0x0202, &wsa_data) != 0) {
        return error.NetworkUnavailable;
    }
    const wsa_started = true;
    errdefer {
        if (wsa_started) _ = windows_api.WSACleanup();
    }

    var host_z: [2049]u8 = undefined;
    if (host.len >= host_z.len) return error.InvalidTcpEndpoint;
    @memcpy(host_z[0..host.len], host);
    host_z[host.len] = 0;
    const host_ptr: [*:0]const u8 = @ptrCast(host_z[0..host.len :0].ptr);

    var service_z: [16]u8 = undefined;
    const service_ptr = std.mem.printSentinel(&service_z, "{d}", .{port}, 0) catch
        return error.InvalidTcpPort;

    var hints: windows_api.addrinfo = .{
        .ai_flags = 0,
        .ai_family = windows_api.AF_UNSPEC,
        .ai_socktype = windows_api.SOCK_STREAM,
        .ai_protocol = windows_api.IPPROTO_TCP,
        .ai_addrlen = 0,
        .ai_canonname = null,
        .ai_addr = null,
        .ai_next = null,
    };
    var result: *windows_api.addrinfo = undefined;
    if (windows_api.getaddrinfo(host_ptr, service_ptr, &hints, &result) != 0) {
        return error.UnknownHostName;
    }
    defer windows_api.freeaddrinfo(result);

    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + handshake_timeout_ns;
    var addr: ?*windows_api.addrinfo = result;
    while (addr) |entry| : (addr = entry.ai_next) {
        if (stop.load(.seq_cst)) return error.Stopped;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return error.HandshakeTimeout;
        }

        const sock = windows_api.socket(
            entry.ai_family,
            entry.ai_socktype,
            entry.ai_protocol,
        );
        if (sock == windows_api.INVALID_SOCKET) continue;

        var nonblocking: c_ulong = 1;
        if (windows_api.ioctlsocket(sock, windows_api.FIONBIO, &nonblocking) != 0) {
            _ = windows_api.closesocket(sock);
            continue;
        }

        if (windows_api.connect(
            sock,
            entry.ai_addr orelse {
                _ = windows_api.closesocket(sock);
                continue;
            },
            @intCast(entry.ai_addrlen),
        ) != 0) {
            const connect_error = windows_api.WSAGetLastError();
            switch (connect_error) {
                windows_api.WSAEWOULDBLOCK,
                windows_api.WSAEINPROGRESS,
                windows_api.WSAEALREADY,
                windows_api.WSAEINVAL,
                => {},
                else => {
                    _ = windows_api.closesocket(sock);
                    continue;
                },
            }

            var connected = false;
            while (!connected) {
                if (stop.load(.seq_cst)) {
                    _ = windows_api.closesocket(sock);
                    return error.Stopped;
                }
                if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
                    _ = windows_api.closesocket(sock);
                    return error.HandshakeTimeout;
                }

                var writefds: windows_api.fd_set = undefined;
                writefds.fd_count = 1;
                writefds.fd_array[0] = sock;
                var exceptfds: windows_api.fd_set = undefined;
                exceptfds.fd_count = 1;
                exceptfds.fd_array[0] = sock;
                var timeout = windows_api.timeval{
                    .sec = 0,
                    .usec = poll_interval_ms * 1000,
                };
                const selected = windows_api.select(
                    0,
                    null,
                    &writefds,
                    &exceptfds,
                    &timeout,
                );
                if (selected == windows_api.SOCKET_ERROR) {
                    _ = windows_api.closesocket(sock);
                    break;
                }
                if (selected == 0) continue;

                var so_error: c_int = 0;
                var so_error_len: c_int = @sizeOf(c_int);
                if (windows_api.getsockopt(
                    sock,
                    windows_api.SOL_SOCKET,
                    windows_api.SO_ERROR,
                    &so_error,
                    &so_error_len,
                ) != 0 or so_error != 0) {
                    _ = windows_api.closesocket(sock);
                    break;
                }
                connected = true;
            }
            if (!connected) continue;
        }

        const read_event = windows_api.WSACreateEvent();
        if (read_event == null) {
            _ = windows_api.closesocket(sock);
            return error.NetworkUnavailable;
        }
        if (windows_api.WSAEventSelect(sock, read_event, windows_api.FD_READ | windows_api.FD_CLOSE) == windows_api.SOCKET_ERROR) {
            _ = windows_api.WSACloseEvent(read_event);
            _ = windows_api.closesocket(sock);
            return error.NetworkUnavailable;
        }

        return .{
            .socket = sock,
            .read_event = read_event,
            .wsa_started = true,
        };
    }

    return error.ConnectionRefused;
}

fn sendTcp(
    stream: TcpHandle,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    data: []const u8,
    deadline_ns: i96,
) !void {
    if (comptime builtin.os.tag == .windows) {
        try sendTcpWindows(stream.socket, io, stop, data, deadline_ns);
        return;
    }
    var offset: usize = 0;
    while (offset < data.len) {
        if (stop.load(.seq_cst)) return error.Stopped;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return error.OperationTimeout;
        }

        const result = io.operateTimeout(
            .{
                .net_write = .{
                    .socket_handle = stream.socket.handle,
                    .header = &.{},
                    .data = &.{data[offset..]},
                    .splat = 1,
                },
            },
            .{ .duration = .{
                .clock = .awake,
                .raw = std.Io.Duration.fromMilliseconds(poll_interval_ms),
            } },
        ) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return error.Canceled,
            else => |e| return e,
        };
        const sent = try result.net_write;
        if (sent == 0) return error.ConnectionClosed;
        offset += sent;
    }
}

fn sendTcpWindows(
    sock: usize,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    data: []const u8,
    deadline_ns: i96,
) !void {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedTcpTransport;
    var offset: usize = 0;
    while (offset < data.len) {
        if (stop.load(.seq_cst)) return error.Stopped;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return error.OperationTimeout;
        }
        const remaining = data.len - offset;
        const sent = windows_api.send(
            sock,
            data[offset..].ptr,
            @intCast(@min(remaining, @as(usize, std.math.maxInt(c_int)))),
            0,
        );
        if (sent > 0) {
            offset += @intCast(sent);
            continue;
        }
        if (sent == 0) return error.ConnectionClosed;
        const send_error = windows_api.WSAGetLastError();
        if (send_error != windows_api.WSAEWOULDBLOCK) return error.ConnectionClosed;

        var writefds: windows_api.fd_set = undefined;
        writefds.fd_count = 1;
        writefds.fd_array[0] = sock;
        var exceptfds: windows_api.fd_set = undefined;
        exceptfds.fd_count = 1;
        exceptfds.fd_array[0] = sock;
        var timeout = windows_api.timeval{
            .sec = 0,
            .usec = poll_interval_ms * 1000,
        };
        const selected = windows_api.select(
            0,
            null,
            &writefds,
            &exceptfds,
            &timeout,
        );
        if (selected == windows_api.SOCKET_ERROR) return error.ConnectionClosed;
        if (selected > 0) {
            var so_error: c_int = 0;
            var so_error_len: c_int = @sizeOf(c_int);
            if (windows_api.getsockopt(
                sock,
                windows_api.SOL_SOCKET,
                windows_api.SO_ERROR,
                &so_error,
                &so_error_len,
            ) != 0 or so_error != 0) return error.ConnectionClosed;
        }
    }
}

fn readTcp(
    stream: TcpHandle,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    buffer: []u8,
    wake: ?*Wake,
) !ReadResult {
    if (comptime builtin.os.tag == .windows) {
        return readTcpWindows(stream, stop, buffer, wake);
    }
    if (stop.load(.seq_cst)) return error.Stopped;
    if (wake) |w| {
        var fds = [_]std.posix.pollfd{
            .{ .fd = w.handle[0], .events = std.posix.POLL.IN },
            .{ .fd = stream.socket.handle, .events = std.posix.POLL.IN },
        };
        if (try std.posix.poll(&fds, poll_interval_ms) == 0) return .would_block;
        if (stop.load(.seq_cst)) return error.Stopped;
        if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0)
            return error.WakeEventUnavailable;
        if (fds[0].revents & std.posix.POLL.IN != 0) return .would_block;
        if (fds[1].revents & std.posix.POLL.NVAL != 0) return error.ConnectionClosed;
        if (fds[1].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0)
            return .would_block;
        while (true) {
            const result = std.posix.system.recvfrom(
                stream.socket.handle,
                @ptrCast(buffer.ptr),
                buffer.len,
                std.posix.MSG.DONTWAIT,
                null,
                null,
            );
            switch (std.posix.errno(result)) {
                .SUCCESS => return if (result == 0) .eof else .{ .data = @intCast(result) },
                .INTR => continue,
                .AGAIN => return .would_block,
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
        }
    }
    var buffers = [_][]u8{buffer};
    const result = io.operateTimeout(
        .{
            .net_read = .{
                .socket_handle = stream.socket.handle,
                .data = &buffers,
            },
        },
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromMilliseconds(poll_interval_ms),
        } },
    ) catch |err| switch (err) {
        error.Timeout => return .would_block,
        error.Canceled => return error.Canceled,
        else => |e| return e,
    };
    const read_result = result.net_read catch |err| switch (err) {
        error.ConnectionResetByPeer => return .eof,
        else => |e| return e,
    };
    if (read_result.data_len == 0) return .eof;
    return .{ .data = read_result.data_len };
}

fn readTcpWindows(
    stream: TcpHandle,
    stop: *const std.atomic.Value(bool),
    buffer: []u8,
    wake: ?*Wake,
) !ReadResult {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedTcpTransport;
    if (stop.load(.seq_cst)) return error.Stopped;

    const c = @import("windows_c");
    const first = try recvTcpWindows(stream.socket, buffer);
    if (first != .would_block) return first;
    const wait = if (wake) |w| blk: {
        var handles = [_]c.HANDLE{ w.handle, stream.read_event };
        break :blk c.WaitForMultipleObjects(2, &handles, c.FALSE, poll_interval_ms);
    } else c.WaitForSingleObject(stream.read_event, poll_interval_ms);
    if (wake != null and wait == c.WAIT_OBJECT_0) return .would_block;
    if (wait == c.WAIT_TIMEOUT) return .would_block;
    if (wait == c.WAIT_ABANDONED or wait == c.WAIT_FAILED) return error.ConnectionClosed;
    if (wait != c.WAIT_OBJECT_0 + @as(c.DWORD, if (wake == null) 0 else 1)) return error.ConnectionClosed;

    var events: windows_api.WSANETWORKEVENTS = undefined;
    if (windows_api.WSAEnumNetworkEvents(stream.socket, stream.read_event, &events) == windows_api.SOCKET_ERROR)
        return error.ConnectionClosed;
    const next = try recvTcpWindows(stream.socket, buffer);
    if (next != .would_block) return next;
    if (events.lNetworkEvents & windows_api.FD_CLOSE != 0) {
        if (events.iErrorCode[windows_api.FD_CLOSE_BIT] != 0) return error.ConnectionClosed;
        return .eof;
    }
    return .would_block;
}

fn recvTcpWindows(sock: usize, buffer: []u8) !ReadResult {
    const received = windows_api.recv(
        sock,
        buffer.ptr,
        @intCast(@min(buffer.len, @as(usize, std.math.maxInt(c_int)))),
        0,
    );
    if (received == 0) return .eof;
    if (received > 0) return .{ .data = @intCast(received) };

    const receive_error = windows_api.WSAGetLastError();
    if (receive_error == windows_api.WSAEWOULDBLOCK) return .would_block;
    return error.ConnectionClosed;
}

fn openNamedPipe(
    io: std.Io,
    name: []const u8,
    stop: *const std.atomic.Value(bool),
) !PipeHandle {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedNamedPipe;
    const c = @import("windows_c");

    if (name.len == 0 or name.len > 4096) return error.InvalidNamedPipeName;
    for (name) |byte| {
        if (byte == 0) return error.NamedPipeNameContainsNul;
        if (byte == '\r' or byte == '\n') return error.InvalidNamedPipeName;
    }

    var full: [4096]u8 = undefined;
    const full_len = if (std.mem.startsWith(u8, name, "\\\\.\\pipe\\")) blk: {
        if (name.len > full.len) return error.InvalidNamedPipeName;
        @memcpy(full[0..name.len], name);
        break :blk name.len;
    } else blk: {
        const prefix = "\\\\.\\pipe\\";
        if (prefix.len + name.len > full.len) return error.InvalidNamedPipeName;
        @memcpy(full[0..prefix.len], prefix);
        @memcpy(full[prefix.len .. prefix.len + name.len], name);
        break :blk prefix.len + name.len;
    };

    var wide: [4097]u16 = undefined;
    const wide_len = std.unicode.utf8ToUtf16Le(&wide, full[0..full_len]) catch
        return error.InvalidNamedPipeName;
    wide[wide_len] = 0;

    const read_event = c.CreateEventW(null, c.TRUE, c.FALSE, null);
    if (read_event == c.INVALID_HANDLE_VALUE or read_event == null) return error.NamedPipeUnavailable;
    errdefer _ = c.CloseHandle(read_event);
    const write_event = c.CreateEventW(null, c.TRUE, c.FALSE, null);
    if (write_event == c.INVALID_HANDLE_VALUE or write_event == null) return error.NamedPipeUnavailable;
    errdefer _ = c.CloseHandle(write_event);

    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + handshake_timeout_ns;

    while (true) {
        if (stop.load(.seq_cst)) return error.Stopped;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return error.NamedPipeBusy;
        }

        const handle = c.CreateFileW(
            wide[0..wide_len :0].ptr,
            c.GENERIC_READ | c.GENERIC_WRITE,
            c.FILE_SHARE_READ | c.FILE_SHARE_WRITE,
            null,
            c.OPEN_EXISTING,
            c.FILE_FLAG_OVERLAPPED | 0x00100000 | 0x00010000,
            null,
        );
        if (handle != c.INVALID_HANDLE_VALUE) {
            return .{
                .handle = handle,
                .read_event = read_event,
                .write_event = write_event,
                .read_pending = false,
                .read_overlapped = std.mem.zeroes(c.OVERLAPPED),
                .read_buffer = undefined,
                .read_tail = undefined,
                .read_tail_len = 0,
            };
        }

        const error_code = c.GetLastError();
        if (error_code != c.ERROR_PIPE_BUSY) return error.NamedPipeUnavailable;
        if (c.WaitNamedPipeW(wide[0..wide_len :0].ptr, 250) == 0) {
            const wait_error = c.GetLastError();
            if (wait_error != c.ERROR_SEM_TIMEOUT) return error.NamedPipeUnavailable;
        }
    }
}

fn sendPipe(
    handle: @import("windows_c").HANDLE,
    event: @import("windows_c").HANDLE,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    data: []const u8,
    deadline_ns: i96,
) !void {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedNamedPipe;
    const c = @import("windows_c");

    var offset: usize = 0;
    while (offset < data.len) {
        if (stop.load(.seq_cst)) return error.Stopped;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return error.OperationTimeout;
        }

        _ = c.ResetEvent(event);
        var overlapped = std.mem.zeroes(c.OVERLAPPED);
        overlapped.hEvent = event;

        var written: c.DWORD = 0;
        const chunk_len = @min(data.len - offset, @as(usize, 64 * 1024));
        if (c.WriteFile(
            handle,
            data[offset..].ptr,
            @intCast(chunk_len),
            &written,
            &overlapped,
        ) != 0) {
            offset += written;
            continue;
        }

        switch (c.GetLastError()) {
            c.ERROR_IO_PENDING => {},
            c.ERROR_BROKEN_PIPE, c.ERROR_NO_DATA, c.ERROR_INVALID_HANDLE => return error.ConnectionClosed,
            else => return error.IoFailed,
        }

        var completed = false;
        while (!completed) {
            if (stop.load(.seq_cst)) {
                _ = c.CancelIoEx(handle, &overlapped);
                _ = c.GetOverlappedResult(handle, &overlapped, &written, c.TRUE);
                return error.Stopped;
            }
            if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
                _ = c.CancelIoEx(handle, &overlapped);
                _ = c.GetOverlappedResult(handle, &overlapped, &written, c.TRUE);
                return error.OperationTimeout;
            }

            switch (c.WaitForSingleObject(event, poll_interval_ms)) {
                c.WAIT_OBJECT_0 => completed = true,
                c.WAIT_TIMEOUT => continue,
                c.WAIT_ABANDONED, c.WAIT_FAILED => {
                    _ = c.CancelIoEx(handle, &overlapped);
                    _ = c.GetOverlappedResult(handle, &overlapped, &written, c.TRUE);
                    return error.IoFailed;
                },
                else => return error.IoFailed,
            }
        }

        if (c.GetOverlappedResult(handle, &overlapped, &written, c.TRUE) == 0) {
            switch (c.GetLastError()) {
                c.ERROR_OPERATION_ABORTED, c.ERROR_BROKEN_PIPE, c.ERROR_NO_DATA => return error.ConnectionClosed,
                else => return error.IoFailed,
            }
        }
        if (written == 0) return error.ConnectionClosed;
        offset += written;
    }
}

fn readPipe(
    pipe: *PipeHandle,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    buffer: []u8,
    deadline_ns: ?i96,
    wake: ?*Wake,
) !ReadResult {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedNamedPipe;
    const c = @import("windows_c");

    if (pipe.read_tail_len != 0) {
        const count = @min(pipe.read_tail_len, buffer.len);
        @memcpy(buffer[0..count], pipe.read_tail[0..count]);
        if (count != pipe.read_tail_len) {
            std.mem.copyForwards(
                u8,
                pipe.read_tail[0 .. pipe.read_tail_len - count],
                pipe.read_tail[count..pipe.read_tail_len],
            );
        }
        pipe.read_tail_len -= count;
        return .{ .data = count };
    }

    if (!pipe.read_pending) {
        _ = c.ResetEvent(pipe.read_event);
        pipe.read_overlapped = std.mem.zeroes(c.OVERLAPPED);
        pipe.read_overlapped.hEvent = pipe.read_event;

        var read: c.DWORD = 0;
        if (c.ReadFile(
            pipe.handle,
            pipe.read_buffer[0..].ptr,
            @intCast(@min(pipe.read_buffer.len, @as(usize, std.math.maxInt(c.DWORD)))),
            &read,
            &pipe.read_overlapped,
        ) != 0) {
            if (read == 0) return .eof;
            const count = @min(@as(usize, read), buffer.len);
            @memcpy(buffer[0..count], pipe.read_buffer[0..count]);
            if (read > count) {
                pipe.read_tail_len = @as(usize, read) - count;
                @memcpy(pipe.read_tail[0..pipe.read_tail_len], pipe.read_buffer[count..@as(usize, read)]);
            }
            return .{ .data = count };
        }

        switch (c.GetLastError()) {
            c.ERROR_IO_PENDING => pipe.read_pending = true,
            c.ERROR_OPERATION_ABORTED => return if (stop.load(.seq_cst)) error.Stopped else .eof,
            c.ERROR_BROKEN_PIPE, c.ERROR_NO_DATA, c.ERROR_INVALID_HANDLE => return .eof,
            else => return error.IoFailed,
        }
    }

    while (true) {
        if (stop.load(.seq_cst)) {
            _ = c.CancelIoEx(pipe.handle, &pipe.read_overlapped);
            var transferred: c.DWORD = 0;
            _ = c.GetOverlappedResult(
                pipe.handle,
                &pipe.read_overlapped,
                &transferred,
                c.TRUE,
            );
            pipe.read_pending = false;
            return error.Stopped;
        }
        if (deadline_ns) |deadline| {
            if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) {
                _ = c.CancelIoEx(pipe.handle, &pipe.read_overlapped);
                var transferred: c.DWORD = 0;
                _ = c.GetOverlappedResult(
                    pipe.handle,
                    &pipe.read_overlapped,
                    &transferred,
                    c.TRUE,
                );
                pipe.read_pending = false;
                return error.OperationTimeout;
            }
        }

        const wait = if (wake) |w| blk: {
            var handles = [_]c.HANDLE{ w.handle, pipe.read_event };
            break :blk c.WaitForMultipleObjects(2, &handles, c.FALSE, poll_interval_ms);
        } else c.WaitForSingleObject(pipe.read_event, poll_interval_ms);
        if (wake != null and wait == c.WAIT_OBJECT_0) return .would_block;
        if (wait == c.WAIT_OBJECT_0 + @as(c.DWORD, if (wake == null) 0 else 1)) {
            var read: c.DWORD = 0;
            pipe.read_pending = false;
            if (c.GetOverlappedResult(
                pipe.handle,
                &pipe.read_overlapped,
                &read,
                c.TRUE,
            ) == 0) {
                switch (c.GetLastError()) {
                    c.ERROR_OPERATION_ABORTED, c.ERROR_BROKEN_PIPE, c.ERROR_NO_DATA => return .eof,
                    else => return error.IoFailed,
                }
            }
            if (read == 0) return .eof;
            const count = @min(@as(usize, read), buffer.len);
            @memcpy(buffer[0..count], pipe.read_buffer[0..count]);
            if (read > count) {
                pipe.read_tail_len = @as(usize, read) - count;
                @memcpy(pipe.read_tail[0..pipe.read_tail_len], pipe.read_buffer[count..@as(usize, read)]);
            }
            return .{ .data = count };
        }
        switch (wait) {
            c.WAIT_TIMEOUT => return .would_block,
            c.WAIT_ABANDONED, c.WAIT_FAILED => return error.IoFailed,
            else => return error.IoFailed,
        }
    }
}
