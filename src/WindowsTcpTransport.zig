const std = @import("std");
const builtin = @import("builtin");
const GenericTransport = @import("GenericTransport.zig");
const c = @import("windows_c");

const windows_api = struct {
    pub const SOCKET = usize;
    pub const INVALID_SOCKET: SOCKET = std.math.maxInt(SOCKET);
    pub const SOCKET_ERROR: c_int = -1;
    pub const WSAEVENT = c.HANDLE;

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
};

const WindowsTcpConnectResult = enum {
    connected,
    retry,
    failed,
};

fn classifyWindowsTcpConnectEvents(
    l_network_events: c_long,
    i_error_code: *const [10]c_int,
) WindowsTcpConnectResult {
    if (l_network_events & windows_api.FD_CONNECT == 0) return .retry;
    if (i_error_code[windows_api.FD_CONNECT_BIT] != 0) return .failed;
    return .connected;
}

pub const Transport = struct {
    socket: windows_api.SOCKET,
    read_event: windows_api.WSAEVENT,
    write_event: windows_api.WSAEVENT,
    wsa_started: bool,

    pub fn deinit(self: *Transport, io: std.Io) void {
        _ = io;
        _ = windows_api.closesocket(self.socket);
        _ = windows_api.WSACloseEvent(self.read_event);
        _ = windows_api.WSACloseEvent(self.write_event);
        if (self.wsa_started) _ = windows_api.WSACleanup();
        self.socket = windows_api.INVALID_SOCKET;
        self.read_event = null;
        self.write_event = null;
        self.wsa_started = false;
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
            const remaining = data.len - offset;
            const sent = windows_api.send(
                self.socket,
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
                self.socket,
                self.write_event,
                windows_api.FD_WRITE | windows_api.FD_CLOSE,
            ) == windows_api.SOCKET_ERROR) {
                return error.ConnectionClosed;
            }
            errdefer restoreReadEvent(self);

            var write_ready = false;
            while (!write_ready) {
                if (stop.load(.seq_cst)) return error.Stopped;
                const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
                if (now_ns >= deadline_ns) return error.OperationTimeout;

                const timeout = GenericTransport.deadlineMillisecondsDword(now_ns, deadline_ns);
                switch (GenericTransport.waitWindowsObject(wake, self.write_event, timeout)) {
                    .wake => {
                        if (wake) |w| w.reset();
                        continue;
                    },
                    .timeout => continue,
                    .failed => return error.IoFailed,
                    .ready => {},
                }

                var network_events: windows_api.WSANETWORKEVENTS = undefined;
                if (windows_api.WSAEnumNetworkEvents(
                    self.socket,
                    self.write_event,
                    &network_events,
                ) == windows_api.SOCKET_ERROR) return error.ConnectionClosed;
                if (network_events.lNetworkEvents & windows_api.FD_CLOSE != 0) {
                    return error.ConnectionClosed;
                }
                var so_error: c_int = 0;
                var so_error_len: c_int = @sizeOf(c_int);
                if (windows_api.getsockopt(
                    self.socket,
                    windows_api.SOL_SOCKET,
                    windows_api.SO_ERROR,
                    &so_error,
                    &so_error_len,
                ) != 0 or so_error != 0) return error.ConnectionClosed;
                write_ready = true;
            }
            if (windows_api.WSAEventSelect(
                self.socket,
                self.read_event,
                windows_api.FD_READ | windows_api.FD_CLOSE,
            ) == windows_api.SOCKET_ERROR) {
                return error.ConnectionClosed;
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

        const first = try recv(self.socket, buffer);
        if (first != .would_block) return first;
        const timeout: c.DWORD = if (deadline_ns) |deadline|
            GenericTransport.deadlineMillisecondsDword(
                std.Io.Timestamp.now(io, .awake).nanoseconds,
                deadline,
            )
        else
            c.INFINITE;
        if (stop.load(.seq_cst)) return error.Stopped;

        switch (GenericTransport.waitWindowsObject(wake, self.read_event, timeout)) {
            .wake => return .would_block,
            .timeout => return .would_block,
            .failed => return error.ConnectionClosed,
            .ready => {},
        }

        var events: windows_api.WSANETWORKEVENTS = undefined;
        if (windows_api.WSAEnumNetworkEvents(
            self.socket,
            self.read_event,
            &events,
        ) == windows_api.SOCKET_ERROR) return error.ConnectionClosed;
        const next = try recv(self.socket, buffer);
        if (next != .would_block) return next;
        if (events.lNetworkEvents & windows_api.FD_CLOSE != 0) {
            if (events.iErrorCode[windows_api.FD_CLOSE_BIT] != 0) return error.ConnectionClosed;
            return .eof;
        }
        return .would_block;
    }
};

fn restoreReadEvent(stream: *Transport) void {
    if (windows_api.WSAEventSelect(
        stream.socket,
        stream.read_event,
        windows_api.FD_READ | windows_api.FD_CLOSE,
    ) == windows_api.SOCKET_ERROR) {
        std.log.warn("failed to restore Windows TCP read readiness", .{});
    }
}

fn recv(socket: windows_api.SOCKET, buffer: []u8) !GenericTransport.ReadResult {
    const received = windows_api.recv(
        socket,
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

pub fn open(
    io: std.Io,
    host: []const u8,
    port: u16,
    stop: *const std.atomic.Value(bool),
    wake: ?*GenericTransport.Wake,
) !Transport {
    if (host.len == 0 or port == 0) return error.InvalidTcpEndpoint;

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
    const deadline_ns = start_ns + GenericTransport.handshake_timeout_ns;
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

                const timeout = GenericTransport.deadlineMillisecondsDword(now_ns, deadline_ns);
                switch (GenericTransport.waitWindowsObject(wake, connect_event, timeout)) {
                    .wake => {
                        if (wake) |w| w.reset();
                        continue;
                    },
                    .timeout => continue,
                    .failed => break,
                    .ready => {},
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

test "windows tcp connect event requires FD_CONNECT and no connect error" {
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
    var wake = try GenericTransport.Wake.init();
    defer wake.deinit();
    var transport = try open(
        std.testing.io,
        "127.0.0.1",
        port,
        &stop,
        &wake,
    );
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
            transport.socket,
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
            peer_event_handle: c.HANDLE,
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
            wake_handle: *GenericTransport.Wake,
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
