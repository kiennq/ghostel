const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;

pub const handshake_timeout_ns: i96 = 5 * std.time.ns_per_s;

fn deadlineMilliseconds(now_ns: i96, deadline_ns: i96) c_int {
    if (deadline_ns <= now_ns) return 0;
    const remaining = deadline_ns - now_ns;
    const milliseconds = @divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    if (milliseconds <= 0) return 1;
    if (milliseconds > std.math.maxInt(c_int)) return std.math.maxInt(c_int);
    return @intCast(milliseconds);
}

fn deadlineMillisecondsDword(now_ns: i96, deadline_ns: i96) c_ulong {
    if (deadline_ns <= now_ns) return 0;
    const milliseconds = deadlineMilliseconds(now_ns, deadline_ns);
    return @intCast(milliseconds);
}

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

const WindowsTcpConnectResult = enum {
    connected,
    retry,
    failed,
};

fn classifyWindowsTcpConnectEvents(l_network_events: c_long, i_error_code: *const [10]c_int) WindowsTcpConnectResult {
    if (l_network_events & (1 << 4) == 0) return .retry;
    if (i_error_code[4] != 0) return .failed;
    return .connected;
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

    pub const sockaddr = extern struct {
        family: u16,
        data: [14]u8,
    };

    pub const sockaddr_in = extern struct {
        family: u16,
        port: u16,
        addr: u32,
        zero: [8]u8,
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
    pub const AF_INET: c_int = 2;
    pub const SOCK_STREAM: c_int = 1;
    pub const IPPROTO_TCP: c_int = 6;
    pub const FIONBIO: c_long = @as(c_long, @bitCast(@as(u32, 0x8004667E)));
    pub const SOL_SOCKET: c_int = 65535;
    pub const SO_ERROR: c_int = 4103;
    pub const FD_READ: c_long = 1 << 0;
    pub const FD_WRITE: c_long = 1 << 1;
    pub const FD_CONNECT: c_long = 1 << 4;
    pub const FD_CONNECT_BIT: usize = 4;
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
    pub extern "ws2_32" fn bind(
        s: SOCKET,
        name: *const sockaddr,
        namelen: c_int,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn listen(
        s: SOCKET,
        backlog: c_int,
    ) callconv(.winapi) c_int;
    pub extern "ws2_32" fn accept(
        s: SOCKET,
        addr: ?*sockaddr,
        addrlen: ?*c_int,
    ) callconv(.winapi) SOCKET;
    pub extern "ws2_32" fn getsockname(
        s: SOCKET,
        addr: *sockaddr,
        addrlen: *c_int,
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
    write_event: windows_api.WSAEVENT,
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
                    _ = windows_api.WSACloseEvent(tcp.write_event);
                    if (tcp.wsa_started) _ = windows_api.WSACleanup();
                    tcp.socket = windows_api.INVALID_SOCKET;
                    tcp.read_event = null;
                    tcp.write_event = null;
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
        wake: ?*Wake,
    ) !void {
        if (data.len == 0) return;
        if (stop.load(.seq_cst)) return error.Stopped;
        switch (self.*) {
            .tcp => |*stream| try sendTcp(stream, io, stop, data, deadline_ns, wake),
            .named_pipe => |*pipe| {
                if (comptime builtin.os.tag == .windows)
                    try sendPipe(pipe.handle, pipe.write_event, io, stop, data, deadline_ns, wake)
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
                switch (self.*) {
                    .named_pipe => {},
                    .tcp => return error.OperationTimeout,
                }
            }
        }
        switch (self.*) {
            .tcp => |stream| return try readTcp(stream, io, stop, buffer, deadline_ns, wake),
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
    wake: ?*Wake,
) !Transport {
    if (stop.load(.seq_cst)) return error.Stopped;
    return switch (endpoint) {
        .tcp => |tcp| .{ .tcp = try openTcp(io, tcp.host, tcp.port, stop, wake) },
        .named_pipe => |name| {
            if (comptime builtin.os.tag != .windows) {
                return error.UnsupportedNamedPipe;
            } else {
                return .{ .named_pipe = try openNamedPipe(io, name, stop, wake) };
            }
        },
    };
}

fn openTcp(
    io: std.Io,
    host: []const u8,
    port: u16,
    stop: *const std.atomic.Value(bool),
    wake: ?*Wake,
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
        return openTcpWindows(io, host_text, port, stop, wake);
    }

    if (std.Io.net.IpAddress.parse(host_text, port)) |address| {
        return openTcpPosixAddress(io, address, stop, wake);
    } else |_| {}

    const name = try std.Io.net.HostName.init(host_text);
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
            if (openTcpPosixAddress(io, address, stop, wake)) |stream| {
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

fn openTcpPosixAddress(
    io: std.Io,
    address: std.Io.net.IpAddress,
    stop: *const std.atomic.Value(bool),
    wake: ?*Wake,
) !TcpHandle {
    if (comptime builtin.os.tag == .windows) return error.UnsupportedTcpTransport;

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
    const deadline_ns = start_ns + handshake_timeout_ns;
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

    if (!connecting) {
        return .{ .socket = .{
            .handle = fd,
            .address = address,
        } };
    }

    while (true) {
        if (stop.load(.seq_cst)) return error.Stopped;
        const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (now_ns >= deadline_ns) return error.HandshakeTimeout;

        var fds = [_]std.posix.pollfd{
            .{ .fd = -1, .events = 0, .revents = undefined },
            .{ .fd = -1, .events = 0, .revents = undefined },
        };
        if (wake) |w| {
            fds[0] = .{ .fd = w.handle[0], .events = std.posix.POLL.IN, .revents = undefined };
            fds[1] = .{ .fd = fd, .events = std.posix.POLL.OUT, .revents = undefined };
        } else {
            fds[0] = .{ .fd = fd, .events = std.posix.POLL.OUT, .revents = undefined };
        }
        const timeout = deadlineMilliseconds(now_ns, deadline_ns);
        const ready = try std.posix.poll(&fds, timeout);
        if (ready == 0) continue;
        if (stop.load(.seq_cst)) return error.Stopped;
        if (wake) |w| {
            if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
                return error.WakeEventUnavailable;
            }
            if (fds[0].revents & std.posix.POLL.IN != 0) {
                w.reset();
                continue;
            }
        }
        const socket_index: usize = if (wake != null) 1 else 0;
        const socket_revents = fds[socket_index].revents;
        if (socket_revents & std.posix.POLL.NVAL != 0) return error.ConnectionClosed;
        if (socket_revents == 0) continue;

        var so_error: c_int = 0;
        var so_error_len: std.posix.socklen_t = @sizeOf(c_int);
        const so_result = std.posix.system.getsockopt(
            fd,
            std.posix.SOL.SOCKET,
            std.posix.SO.ERROR,
            @ptrCast(&so_error),
            &so_error_len,
        );
        if (std.posix.errno(so_result) != .SUCCESS or so_error != 0) {
            return error.ConnectionRefused;
        }
        return .{ .socket = .{
            .handle = fd,
            .address = address,
        } };
    }
}

fn openTcpWindows(
    io: std.Io,
    host: []const u8,
    port: u16,
    stop: *const std.atomic.Value(bool),
    wake: ?*Wake,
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

        const connect_event = windows_api.WSACreateEvent();
        if (connect_event == null) {
            _ = windows_api.closesocket(sock);
            return error.NetworkUnavailable;
        }
        if (windows_api.WSAEventSelect(sock, connect_event, windows_api.FD_CONNECT) == windows_api.SOCKET_ERROR) {
            _ = windows_api.WSACloseEvent(connect_event);
            _ = windows_api.closesocket(sock);
            continue;
        }

        var connected = false;
        if (windows_api.connect(
            sock,
            entry.ai_addr orelse {
                _ = windows_api.WSACloseEvent(connect_event);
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
                    _ = windows_api.WSACloseEvent(connect_event);
                    _ = windows_api.closesocket(sock);
                    continue;
                },
            }

            while (!connected) {
                if (stop.load(.seq_cst)) {
                    _ = windows_api.WSACloseEvent(connect_event);
                    _ = windows_api.closesocket(sock);
                    return error.Stopped;
                }
                const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
                if (now_ns >= deadline_ns) {
                    _ = windows_api.WSACloseEvent(connect_event);
                    _ = windows_api.closesocket(sock);
                    return error.HandshakeTimeout;
                }

                const c = @import("windows_c");
                const timeout = deadlineMillisecondsDword(now_ns, deadline_ns);
                const wait = if (wake) |w| blk: {
                    var handles = [_]c.HANDLE{ w.handle, connect_event };
                    break :blk c.WaitForMultipleObjects(2, &handles, c.FALSE, timeout);
                } else c.WaitForSingleObject(connect_event, timeout);
                switch (wait) {
                    c.WAIT_OBJECT_0 => {
                        if (wake != null) {
                            if (wake) |w| w.reset();
                            continue;
                        }
                        var network_events: windows_api.WSANETWORKEVENTS = undefined;
                        if (windows_api.WSAEnumNetworkEvents(
                            sock,
                            connect_event,
                            &network_events,
                        ) == windows_api.SOCKET_ERROR) {
                            break;
                        }
                        switch (classifyWindowsTcpConnectEvents(
                            network_events.lNetworkEvents,
                            &network_events.iErrorCode,
                        )) {
                            .connected => {},
                            .retry => continue,
                            .failed => break,
                        }
                        var so_error: c_int = 0;
                        var so_error_len: c_int = @sizeOf(c_int);
                        if (windows_api.getsockopt(
                            sock,
                            windows_api.SOL_SOCKET,
                            windows_api.SO_ERROR,
                            &so_error,
                            &so_error_len,
                        ) != 0 or so_error != 0) {
                            break;
                        }
                        connected = true;
                    },
                    c.WAIT_OBJECT_0 + 1 => {
                        var network_events: windows_api.WSANETWORKEVENTS = undefined;
                        if (windows_api.WSAEnumNetworkEvents(
                            sock,
                            connect_event,
                            &network_events,
                        ) == windows_api.SOCKET_ERROR) {
                            break;
                        }
                        switch (classifyWindowsTcpConnectEvents(
                            network_events.lNetworkEvents,
                            &network_events.iErrorCode,
                        )) {
                            .connected => {},
                            .retry => continue,
                            .failed => break,
                        }
                        var so_error: c_int = 0;
                        var so_error_len: c_int = @sizeOf(c_int);
                        if (windows_api.getsockopt(
                            sock,
                            windows_api.SOL_SOCKET,
                            windows_api.SO_ERROR,
                            &so_error,
                            &so_error_len,
                        ) != 0 or so_error != 0) {
                            break;
                        }
                        connected = true;
                    },
                    c.WAIT_TIMEOUT => continue,
                    c.WAIT_ABANDONED, c.WAIT_FAILED => break,
                    else => break,
                }
            }
            if (!connected) {
                _ = windows_api.WSACloseEvent(connect_event);
                _ = windows_api.closesocket(sock);
                continue;
            }
        } else {
            connected = true;
        }

        _ = windows_api.WSACloseEvent(connect_event);

        const read_event = windows_api.WSACreateEvent();
        if (read_event == null) {
            _ = windows_api.closesocket(sock);
            return error.NetworkUnavailable;
        }
        const write_event = windows_api.WSACreateEvent();
        if (write_event == null) {
            _ = windows_api.WSACloseEvent(read_event);
            _ = windows_api.closesocket(sock);
            return error.NetworkUnavailable;
        }
        if (windows_api.WSAEventSelect(sock, read_event, windows_api.FD_READ | windows_api.FD_CLOSE) == windows_api.SOCKET_ERROR) {
            _ = windows_api.WSACloseEvent(read_event);
            _ = windows_api.WSACloseEvent(write_event);
            _ = windows_api.closesocket(sock);
            return error.NetworkUnavailable;
        }

        return .{
            .socket = sock,
            .read_event = read_event,
            .write_event = write_event,
            .wsa_started = true,
        };
    }

    return error.ConnectionRefused;
}

fn sendTcp(
    stream: *TcpHandle,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    data: []const u8,
    deadline_ns: i96,
    wake: ?*Wake,
) !void {
    if (comptime builtin.os.tag == .windows) {
        try sendTcpWindows(stream, io, stop, data, deadline_ns, wake);
        return;
    }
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
            stream.socket.handle,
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
        var fds = [_]std.posix.pollfd{
            .{ .fd = -1, .events = 0, .revents = undefined },
            .{ .fd = -1, .events = 0, .revents = undefined },
        };
        if (wake) |w| {
            fds[0] = .{ .fd = w.handle[0], .events = std.posix.POLL.IN, .revents = undefined };
            fds[1] = .{ .fd = stream.socket.handle, .events = std.posix.POLL.OUT, .revents = undefined };
        } else {
            fds[0] = .{ .fd = stream.socket.handle, .events = std.posix.POLL.OUT, .revents = undefined };
        }
        const timeout = deadlineMilliseconds(now_ns, deadline_ns);
        const ready = try std.posix.poll(&fds, timeout);
        if (ready == 0) continue;
        if (stop.load(.seq_cst)) return error.Stopped;
        if (wake) |w| {
            if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
                return error.WakeEventUnavailable;
            }
            if (fds[0].revents & std.posix.POLL.IN != 0) {
                w.reset();
                if (stop.load(.seq_cst)) return error.Stopped;
                continue;
            }
        }
        const socket_index: usize = if (wake != null) 1 else 0;
        const socket_revents = fds[socket_index].revents;
        if (socket_revents & std.posix.POLL.NVAL != 0) return error.ConnectionClosed;
        if (socket_revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
            var so_error: c_int = 0;
            var so_error_len: std.posix.socklen_t = @sizeOf(c_int);
            const so_result = std.posix.system.getsockopt(
                stream.socket.handle,
                std.posix.SOL.SOCKET,
                std.posix.SO.ERROR,
                @ptrCast(&so_error),
                &so_error_len,
            );
            if (std.posix.errno(so_result) != .SUCCESS or so_error != 0) {
                return error.ConnectionClosed;
            }
        }
    }
}

fn restoreWindowsTcpReadEvent(stream: *TcpHandle) void {
    if (comptime builtin.os.tag != .windows) return;
    if (windows_api.WSAEventSelect(
        stream.socket,
        stream.read_event,
        windows_api.FD_READ | windows_api.FD_CLOSE,
    ) == windows_api.SOCKET_ERROR) {
        std.log.warn("failed to restore Windows TCP read readiness", .{});
    }
}

fn sendTcpWindows(
    stream: *TcpHandle,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    data: []const u8,
    deadline_ns: i96,
    wake: ?*Wake,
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
            stream.socket,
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

        if (windows_api.WSAEventSelect(
            stream.socket,
            stream.write_event,
            windows_api.FD_WRITE | windows_api.FD_CLOSE,
        ) == windows_api.SOCKET_ERROR) {
            return error.ConnectionClosed;
        }
        errdefer restoreWindowsTcpReadEvent(stream);

        var write_ready = false;
        while (!write_ready) {
            if (stop.load(.seq_cst)) return error.Stopped;
            const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
            if (now_ns >= deadline_ns) return error.OperationTimeout;

            const c = @import("windows_c");
            const timeout = deadlineMillisecondsDword(now_ns, deadline_ns);
            const wait = if (wake) |w| blk: {
                var handles = [_]c.HANDLE{ w.handle, stream.write_event };
                break :blk c.WaitForMultipleObjects(2, &handles, c.FALSE, timeout);
            } else c.WaitForSingleObject(stream.write_event, timeout);
            switch (wait) {
                c.WAIT_OBJECT_0 => {
                    if (wake != null) {
                        if (wake) |w| w.reset();
                        continue;
                    }
                    var network_events: windows_api.WSANETWORKEVENTS = undefined;
                    if (windows_api.WSAEnumNetworkEvents(
                        stream.socket,
                        stream.write_event,
                        &network_events,
                    ) == windows_api.SOCKET_ERROR) return error.ConnectionClosed;
                    if (network_events.lNetworkEvents & windows_api.FD_CLOSE != 0) {
                        return error.ConnectionClosed;
                    }
                    var so_error: c_int = 0;
                    var so_error_len: c_int = @sizeOf(c_int);
                    if (windows_api.getsockopt(
                        stream.socket,
                        windows_api.SOL_SOCKET,
                        windows_api.SO_ERROR,
                        &so_error,
                        &so_error_len,
                    ) != 0 or so_error != 0) return error.ConnectionClosed;
                    write_ready = true;
                },
                c.WAIT_OBJECT_0 + 1 => {
                    var network_events: windows_api.WSANETWORKEVENTS = undefined;
                    if (windows_api.WSAEnumNetworkEvents(
                        stream.socket,
                        stream.write_event,
                        &network_events,
                    ) == windows_api.SOCKET_ERROR) return error.ConnectionClosed;
                    if (network_events.lNetworkEvents & windows_api.FD_CLOSE != 0) {
                        return error.ConnectionClosed;
                    }
                    var so_error: c_int = 0;
                    var so_error_len: c_int = @sizeOf(c_int);
                    if (windows_api.getsockopt(
                        stream.socket,
                        windows_api.SOL_SOCKET,
                        windows_api.SO_ERROR,
                        &so_error,
                        &so_error_len,
                    ) != 0 or so_error != 0) return error.ConnectionClosed;
                    write_ready = true;
                },
                c.WAIT_TIMEOUT => continue,
                c.WAIT_ABANDONED, c.WAIT_FAILED => return error.IoFailed,
                else => return error.IoFailed,
            }
        }
        if (windows_api.WSAEventSelect(
            stream.socket,
            stream.read_event,
            windows_api.FD_READ | windows_api.FD_CLOSE,
        ) == windows_api.SOCKET_ERROR) {
            return error.ConnectionClosed;
        }
    }
}

fn readTcp(
    stream: TcpHandle,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    buffer: []u8,
    deadline_ns: ?i96,
    wake: ?*Wake,
) !ReadResult {
    if (comptime builtin.os.tag == .windows) {
        return readTcpWindows(stream, io, stop, buffer, deadline_ns, wake);
    }
    if (stop.load(.seq_cst)) return error.Stopped;

    while (true) {
        const recv_result = std.posix.system.recvfrom(
            stream.socket.handle,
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
            deadlineMilliseconds(
                std.Io.Timestamp.now(io, .awake).nanoseconds,
                deadline,
            )
        else
            -1;
        var fds = [_]std.posix.pollfd{
            .{ .fd = -1, .events = 0, .revents = undefined },
            .{ .fd = -1, .events = 0, .revents = undefined },
        };
        if (wake) |w| {
            fds[0] = .{ .fd = w.handle[0], .events = std.posix.POLL.IN, .revents = undefined };
            fds[1] = .{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = undefined };
        } else {
            fds[0] = .{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = undefined };
        }
        const ready = try std.posix.poll(&fds, timeout);
        if (ready == 0) continue;
        if (stop.load(.seq_cst)) return error.Stopped;
        if (wake != null) {
            if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0)
                return error.WakeEventUnavailable;
            if (fds[0].revents & std.posix.POLL.IN != 0) return .would_block;
        }
        const socket_index: usize = if (wake != null) 1 else 0;
        if (fds[socket_index].revents & std.posix.POLL.NVAL != 0)
            return error.ConnectionClosed;
        if (fds[socket_index].revents &
            (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0)
        {
            continue;
        }
    }
}

fn readTcpWindows(
    stream: TcpHandle,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    buffer: []u8,
    deadline_ns: ?i96,
    wake: ?*Wake,
) !ReadResult {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedTcpTransport;
    if (stop.load(.seq_cst)) return error.Stopped;

    const c = @import("windows_c");
    const first = try recvTcpWindows(stream.socket, buffer);
    if (first != .would_block) return first;
    const timeout: c.DWORD = if (deadline_ns) |deadline|
        deadlineMillisecondsDword(
            std.Io.Timestamp.now(io, .awake).nanoseconds,
            deadline,
        )
    else
        c.INFINITE;
    if (stop.load(.seq_cst)) return error.Stopped;
    const wait = if (wake) |w| blk: {
        var handles = [_]c.HANDLE{ w.handle, stream.read_event };
        break :blk c.WaitForMultipleObjects(2, &handles, c.FALSE, timeout);
    } else c.WaitForSingleObject(stream.read_event, timeout);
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
    wake: ?*Wake,
) !PipeHandle {
    if (comptime builtin.os.tag != .windows) return error.UnsupportedNamedPipe;
    _ = wake;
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
        const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (now_ns >= deadline_ns) {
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
        const wait_timeout = deadlineMillisecondsDword(now_ns, deadline_ns);
        if (c.WaitNamedPipeW(wide[0..wide_len :0].ptr, wait_timeout) == 0) {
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
    wake: ?*Wake,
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

            const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
            const timeout = deadlineMillisecondsDword(now_ns, deadline_ns);
            const wait = if (wake) |w| blk: {
                var handles = [_]c.HANDLE{ w.handle, event };
                break :blk c.WaitForMultipleObjects(2, &handles, c.FALSE, timeout);
            } else c.WaitForSingleObject(event, timeout);
            switch (wait) {
                c.WAIT_OBJECT_0 => {
                    if (wake == null) {
                        completed = true;
                    } else {
                        if (wake) |w| w.reset();
                        if (stop.load(.seq_cst)) {
                            _ = c.CancelIoEx(handle, &overlapped);
                            _ = c.GetOverlappedResult(handle, &overlapped, &written, c.TRUE);
                            return error.Stopped;
                        }
                        continue;
                    }
                },
                c.WAIT_OBJECT_0 + 1 => completed = true,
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

        const timeout = if (deadline_ns) |deadline|
            deadlineMillisecondsDword(
                std.Io.Timestamp.now(io, .awake).nanoseconds,
                deadline,
            )
        else
            c.INFINITE;
        const wait = if (wake) |w| blk: {
            var handles = [_]c.HANDLE{ w.handle, pipe.read_event };
            break :blk c.WaitForMultipleObjects(2, &handles, c.FALSE, timeout);
        } else c.WaitForSingleObject(pipe.read_event, timeout);
        if (wake != null and wait == c.WAIT_OBJECT_0) {
            if (wake) |w| w.reset();
            return .would_block;
        }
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
            c.WAIT_TIMEOUT => {
                if (deadline_ns) |deadline| {
                    if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) {
                        return .would_block;
                    }
                }
                continue;
            },
            c.WAIT_ABANDONED, c.WAIT_FAILED => return error.IoFailed,
            else => return error.IoFailed,
        }
    }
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

test "windows tcp connect event requires FD_CONNECT and no connect error" {
    if (comptime builtin.os.tag != .windows) return;
    var i_error_code: [10]c_int = undefined;
    @memset(i_error_code[0..], 0);
    try std.testing.expectEqual(
        WindowsTcpConnectResult.retry,
        classifyWindowsTcpConnectEvents(0, &i_error_code),
    );
    try std.testing.expectEqual(
        WindowsTcpConnectResult.connected,
        classifyWindowsTcpConnectEvents(windows_api.FD_CONNECT, &i_error_code),
    );
    i_error_code[windows_api.FD_CONNECT_BIT] = 10061;
    try std.testing.expectEqual(
        WindowsTcpConnectResult.failed,
        classifyWindowsTcpConnectEvents(windows_api.FD_CONNECT, &i_error_code),
    );
}

test "windows tcp send backpressure restores read readiness" {
    if (comptime builtin.os.tag != .windows) return;
    const c = @import("windows_c");

    var wsa_data: windows_api.WSAData = undefined;
    try std.testing.expectEqual(@as(c_int, 0), windows_api.WSAStartup(0x0202, &wsa_data));
    defer _ = windows_api.WSACleanup();

    const listener = windows_api.socket(
        windows_api.AF_INET,
        windows_api.SOCK_STREAM,
        windows_api.IPPROTO_TCP,
    );
    try std.testing.expect(listener != windows_api.INVALID_SOCKET);
    defer _ = windows_api.closesocket(listener);

    var listener_addr: windows_api.sockaddr_in = .{
        .family = @intCast(windows_api.AF_INET),
        .port = std.mem.nativeToBig(u16, 0),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
        .zero = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 },
    };
    try std.testing.expectEqual(
        @as(c_int, 0),
        windows_api.bind(
            listener,
            @ptrCast(&listener_addr),
            @intCast(@sizeOf(windows_api.sockaddr_in)),
        ),
    );
    try std.testing.expectEqual(@as(c_int, 0), windows_api.listen(listener, 1));

    var actual_addr: windows_api.sockaddr_in = undefined;
    var actual_addr_len: c_int = @intCast(@sizeOf(windows_api.sockaddr_in));
    try std.testing.expectEqual(
        @as(c_int, 0),
        windows_api.getsockname(
            listener,
            @ptrCast(&actual_addr),
            &actual_addr_len,
        ),
    );
    const port = std.mem.bigToNative(u16, actual_addr.port);

    var stop = std.atomic.Value(bool).init(false);
    var wake = try Wake.init();
    defer wake.deinit();
    var transport: Transport = .{
        .tcp = try openTcpWindows(
            std.testing.io,
            "127.0.0.1",
            port,
            &stop,
            &wake,
        ),
    };
    defer transport.deinit(std.testing.io);

    var peer_addr: windows_api.sockaddr_in = undefined;
    var peer_addr_len: c_int = @intCast(@sizeOf(windows_api.sockaddr_in));
    const peer_socket = windows_api.accept(
        listener,
        @ptrCast(&peer_addr),
        &peer_addr_len,
    );
    try std.testing.expect(peer_socket != windows_api.INVALID_SOCKET);
    defer _ = windows_api.closesocket(peer_socket);

    var peer_nonblocking: c_ulong = 1;
    try std.testing.expectEqual(
        @as(c_int, 0),
        windows_api.ioctlsocket(peer_socket, windows_api.FIONBIO, &peer_nonblocking),
    );

    var filler: [64 * 1024]u8 = undefined;
    @memset(&filler, 'x');
    var filled = false;
    var fill_iterations: usize = 0;
    while (fill_iterations < 4096) : (fill_iterations += 1) {
        const sent = windows_api.send(
            transport.tcp.socket,
            &filler,
            @intCast(filler.len),
            0,
        );
        if (sent > 0) continue;
        if (sent == 0) return error.ExpectedSendWouldBlock;
        if (windows_api.WSAGetLastError() == windows_api.WSAEWOULDBLOCK) {
            filled = true;
            break;
        }
        return error.SendBufferFillFailed;
    }
    try std.testing.expect(filled);

    const peer_event = windows_api.WSACreateEvent();
    try std.testing.expect(peer_event != null);
    try std.testing.expect(peer_event != c.INVALID_HANDLE_VALUE);
    defer _ = windows_api.WSACloseEvent(peer_event);
    try std.testing.expectEqual(
        @as(c_int, 0),
        windows_api.WSAEventSelect(
            peer_socket,
            peer_event,
            windows_api.FD_READ | windows_api.FD_CLOSE,
        ),
    );

    var drain_stop = std.atomic.Value(bool).init(false);
    var drain_started: std.Io.Event = .unset;
    var drain_done: std.Io.Event = .unset;
    const Drainer = struct {
        fn run(
            peer_socket_handle: usize,
            peer_event_handle: @import("windows_c").HANDLE,
            io: std.Io,
            stop_drain: *std.atomic.Value(bool),
            started_event: *std.Io.Event,
            done_event: *std.Io.Event,
        ) void {
            started_event.set(io);
            var buffer: [64 * 1024]u8 = undefined;
            while (!stop_drain.load(.acquire)) {
                const received = windows_api.recv(
                    peer_socket_handle,
                    &buffer,
                    @intCast(buffer.len),
                    0,
                );
                if (received > 0) continue;
                if (received == 0) break;
                if (windows_api.WSAGetLastError() != windows_api.WSAEWOULDBLOCK) break;

                const wait = c.WaitForSingleObject(peer_event_handle, 100);
                if (wait == c.WAIT_TIMEOUT) continue;
                if (wait != c.WAIT_OBJECT_0) break;

                var events: windows_api.WSANETWORKEVENTS = undefined;
                if (windows_api.WSAEnumNetworkEvents(
                    peer_socket_handle,
                    peer_event_handle,
                    &events,
                ) == windows_api.SOCKET_ERROR) break;
                if (events.lNetworkEvents & windows_api.FD_CLOSE != 0) break;
            }
            done_event.set(io);
        }
    };
    const drainer = try std.Thread.spawn(.{}, Drainer.run, .{
        peer_socket,
        peer_event,
        std.testing.io,
        &drain_stop,
        &drain_started,
        &drain_done,
    });
    try drain_started.wait(std.testing.io);

    var payload: [1024 * 1024]u8 = undefined;
    @memset(&payload, 'p');
    const deadline = std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds +
        5 * std.time.ns_per_s;
    try transport.sendAllDeadline(
        std.testing.io,
        &stop,
        &payload,
        deadline,
        &wake,
    );

    var read_started: std.Io.Event = .unset;
    var read_done: std.Io.Event = .unset;
    var read_len = std.atomic.Value(usize).init(0);
    const Reader = struct {
        fn run(
            transport_handle: *Transport,
            io: std.Io,
            stop_handle: *const std.atomic.Value(bool),
            wake_handle: *Wake,
            started_event: *std.Io.Event,
            done_event: *std.Io.Event,
            read_len_result: *std.atomic.Value(usize),
            read_buffer: *[64]u8,
        ) void {
            started_event.set(io);
            var buffer: [64]u8 = undefined;
            const read_deadline = std.Io.Timestamp.now(io, .awake).nanoseconds +
                2 * std.time.ns_per_s;
            const result = transport_handle.readOnceDeadline(
                io,
                stop_handle,
                &buffer,
                read_deadline,
                wake_handle,
            ) catch |err| {
                std.log.debug("windows TCP read test failed: {s}", .{@errorName(err)});
                done_event.set(io);
                return;
            };
            switch (result) {
                .data => |count| {
                    const copy_count = @min(count, read_buffer.len);
                    @memcpy(read_buffer[0..copy_count], buffer[0..copy_count]);
                    read_len_result.store(copy_count, .release);
                },
                .would_block, .eof => {},
            }
            done_event.set(io);
        }
    };
    var read_buffer: [64]u8 = undefined;
    const reader = try std.Thread.spawn(.{}, Reader.run, .{
        &transport,
        std.testing.io,
        &stop,
        &wake,
        &read_started,
        &read_done,
        &read_len,
        &read_buffer,
    });
    try read_started.wait(std.testing.io);
    try std.Io.sleep(
        std.testing.io,
        std.Io.Duration.fromMilliseconds(20),
        .awake,
    );

    const peer_payload = "peer!";
    const peer_sent = windows_api.send(
        peer_socket,
        peer_payload.ptr,
        @intCast(peer_payload.len),
        0,
    );
    try std.testing.expect(peer_sent == @as(c_int, @intCast(peer_payload.len)));
    try read_done.waitTimeout(
        std.testing.io,
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromSeconds(2),
        } },
    );
    reader.join();
    try std.testing.expectEqual(@as(usize, peer_payload.len), read_len.load(.acquire));
    try std.testing.expectEqualStrings(peer_payload, read_buffer[0..peer_payload.len]);

    drain_stop.store(true, .release);
    try drain_done.waitTimeout(
        std.testing.io,
        .{ .duration = .{
            .clock = .awake,
            .raw = std.Io.Duration.fromSeconds(1),
        } },
    );
    drainer.join();
}
