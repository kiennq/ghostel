const std = @import("std");
const GenericTransport = @import("GenericTransport.zig");
const c = @import("windows_c");

const WindowsTcpConnectResult = enum {
    connected,
    retry,
    failed,
};

fn classifyWindowsTcpConnectEvents(
    l_network_events: c_long,
    i_error_code: *const [10]c_int,
) WindowsTcpConnectResult {
    if (l_network_events & c.FD_CONNECT == 0) return .retry;
    if (i_error_code[@as(usize, @intCast(c.FD_CONNECT_BIT))] != 0) return .failed;
    return .connected;
}

pub const Transport = struct {
    socket: c.SOCKET,
    read_event: c.WSAEVENT,
    write_event: c.WSAEVENT,
    wsa_started: bool,

    pub fn deinit(self: *Transport, io: std.Io) void {
        _ = io;
        if (self.socket != c.INVALID_SOCKET) _ = c.closesocket(self.socket);
        if (self.read_event != null) _ = c.WSACloseEvent(self.read_event);
        if (self.write_event != null) _ = c.WSACloseEvent(self.write_event);
        if (self.wsa_started) _ = c.WSACleanup();
        self.socket = c.INVALID_SOCKET;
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
            const sent = c.send(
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
            const send_error = c.WSAGetLastError();
            if (send_error != c.WSAEWOULDBLOCK) return error.ConnectionClosed;
            if (c.WSAEventSelect(
                self.socket,
                self.write_event,
                c.FD_WRITE | c.FD_CLOSE,
            ) == c.SOCKET_ERROR) {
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

                var network_events: c.WSANETWORKEVENTS = undefined;
                if (c.WSAEnumNetworkEvents(
                    self.socket,
                    self.write_event,
                    &network_events,
                ) == c.SOCKET_ERROR) return error.ConnectionClosed;
                if (network_events.lNetworkEvents & c.FD_CLOSE != 0) {
                    return error.ConnectionClosed;
                }
                var so_error: c_int = 0;
                var so_error_len: c_int = @sizeOf(c_int);
                if (c.getsockopt(
                    self.socket,
                    c.SOL_SOCKET,
                    c.SO_ERROR,
                    @ptrCast(&so_error),
                    &so_error_len,
                ) == c.SOCKET_ERROR or so_error != 0) return error.ConnectionClosed;
                write_ready = true;
            }
            if (c.WSAEventSelect(
                self.socket,
                self.read_event,
                c.FD_READ | c.FD_CLOSE,
            ) == c.SOCKET_ERROR) {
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

        var events: c.WSANETWORKEVENTS = undefined;
        if (c.WSAEnumNetworkEvents(
            self.socket,
            self.read_event,
            &events,
        ) == c.SOCKET_ERROR) return error.ConnectionClosed;
        const next = try recv(self.socket, buffer);
        if (next != .would_block) return next;
        if (events.lNetworkEvents & c.FD_CLOSE != 0) {
            if (events.iErrorCode[@as(usize, @intCast(c.FD_CLOSE_BIT))] != 0) return error.ConnectionClosed;
            return .eof;
        }
        return .would_block;
    }
};

fn restoreReadEvent(stream: *Transport) void {
    if (c.WSAEventSelect(
        stream.socket,
        stream.read_event,
        c.FD_READ | c.FD_CLOSE,
    ) == c.SOCKET_ERROR) {
        std.log.warn("failed to restore Windows TCP read readiness", .{});
    }
}

fn recv(socket: c.SOCKET, buffer: []u8) !GenericTransport.ReadResult {
    const received = c.recv(
        socket,
        buffer.ptr,
        @intCast(@min(buffer.len, @as(usize, std.math.maxInt(c_int)))),
        0,
    );
    if (received == 0) return .eof;
    if (received > 0) return .{ .data = @intCast(received) };

    const receive_error = c.WSAGetLastError();
    if (receive_error == c.WSAEWOULDBLOCK) return .would_block;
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

    var wsa_data: c.WSAData = undefined;
    if (c.WSAStartup(0x0202, &wsa_data) != 0) {
        return error.NetworkUnavailable;
    }
    errdefer _ = c.WSACleanup();

    var host_z: [2049]u8 = undefined;
    if (host.len >= host_z.len) return error.InvalidTcpEndpoint;
    @memcpy(host_z[0..host.len], host);
    host_z[host.len] = 0;
    const host_ptr: [*:0]const u8 = @ptrCast(host_z[0..host.len :0].ptr);

    var service_z: [16]u8 = undefined;
    const service_ptr = std.mem.printSentinel(&service_z, "{d}", .{port}, 0) catch
        return error.InvalidTcpPort;

    var hints: c.addrinfo = .{
        .ai_flags = 0,
        .ai_family = c.AF_UNSPEC,
        .ai_socktype = c.SOCK_STREAM,
        .ai_protocol = c.IPPROTO_TCP,
        .ai_addrlen = 0,
        .ai_canonname = null,
        .ai_addr = null,
        .ai_next = null,
    };
    var result: c.LPADDRINFO = null;
    if (c.getaddrinfo(host_ptr, service_ptr, &hints, &result) != 0) {
        return error.UnknownHostName;
    }
    defer c.freeaddrinfo(result);

    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + GenericTransport.handshake_timeout_ns;
    var addr: ?*c.addrinfo = @ptrCast(result);
    while (addr) |entry| : (addr = @ptrCast(entry.ai_next)) {
        if (stop.load(.seq_cst)) return error.Stopped;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return error.HandshakeTimeout;
        }

        const sock = c.socket(
            entry.ai_family,
            entry.ai_socktype,
            entry.ai_protocol,
        );
        if (sock == c.INVALID_SOCKET) continue;
        var socket_owned = true;
        defer {
            if (socket_owned) _ = c.closesocket(sock);
        }

        const connect_event = c.WSACreateEvent();
        if (connect_event == null) {
            return error.NetworkUnavailable;
        }
        var connect_event_owned = true;
        defer {
            if (connect_event_owned) _ = c.WSACloseEvent(connect_event);
        }
        if (c.WSAEventSelect(sock, connect_event, c.FD_CONNECT) == c.SOCKET_ERROR) {
            continue;
        }

        var connected = false;
        const address = entry.ai_addr orelse continue;
        if (c.connect(sock, address, @intCast(entry.ai_addrlen)) == c.SOCKET_ERROR) {
            const connect_error = c.WSAGetLastError();
            switch (connect_error) {
                c.WSAEWOULDBLOCK,
                c.WSAEINPROGRESS,
                c.WSAEALREADY,
                c.WSAEINVAL,
                => {},
                else => continue,
            }

            while (!connected) {
                if (stop.load(.seq_cst)) {
                    return error.Stopped;
                }
                const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
                if (now_ns >= deadline_ns) {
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

                var network_events: c.WSANETWORKEVENTS = undefined;
                if (c.WSAEnumNetworkEvents(
                    sock,
                    connect_event,
                    &network_events,
                ) == c.SOCKET_ERROR) {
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
                if (c.getsockopt(
                    sock,
                    c.SOL_SOCKET,
                    c.SO_ERROR,
                    @ptrCast(&so_error),
                    &so_error_len,
                ) == c.SOCKET_ERROR or so_error != 0) {
                    break;
                }
                connected = true;
            }
            if (!connected) continue;
        } else {
            connected = true;
        }

        _ = c.WSACloseEvent(connect_event);
        connect_event_owned = false;

        const read_event = c.WSACreateEvent();
        if (read_event == null) {
            return error.NetworkUnavailable;
        }
        var read_event_owned = true;
        defer {
            if (read_event_owned) _ = c.WSACloseEvent(read_event);
        }

        const write_event = c.WSACreateEvent();
        if (write_event == null) {
            return error.NetworkUnavailable;
        }
        var write_event_owned = true;
        defer {
            if (write_event_owned) _ = c.WSACloseEvent(write_event);
        }

        if (c.WSAEventSelect(sock, read_event, c.FD_READ | c.FD_CLOSE) == c.SOCKET_ERROR) {
            return error.NetworkUnavailable;
        }

        socket_owned = false;
        read_event_owned = false;
        write_event_owned = false;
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
        classifyWindowsTcpConnectEvents(c.FD_CONNECT, &i_error_code),
    );
    i_error_code[@as(usize, @intCast(c.FD_CONNECT_BIT))] = 10061;
    try std.testing.expectEqual(
        WindowsTcpConnectResult.failed,
        classifyWindowsTcpConnectEvents(c.FD_CONNECT, &i_error_code),
    );
}

test "windows tcp send backpressure restores read readiness" {
    var wsa_data: c.WSAData = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c.WSAStartup(0x0202, &wsa_data));
    defer _ = c.WSACleanup();

    const listener = c.socket(
        c.AF_INET,
        c.SOCK_STREAM,
        c.IPPROTO_TCP,
    );
    try std.testing.expect(listener != c.INVALID_SOCKET);
    defer _ = c.closesocket(listener);

    var listener_addr: c.sockaddr_in = std.mem.zeroes(c.sockaddr_in);
    listener_addr.sin_family = @intCast(c.AF_INET);
    listener_addr.sin_port = std.mem.nativeToBig(u16, 0);
    listener_addr.sin_addr.S_un.S_addr = std.mem.nativeToBig(u32, 0x7f000001);
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.bind(
            listener,
            @ptrCast(&listener_addr),
            @intCast(@sizeOf(c.sockaddr_in)),
        ),
    );
    try std.testing.expectEqual(@as(c_int, 0), c.listen(listener, 1));

    var actual_addr: c.sockaddr_in = undefined;
    var actual_addr_len: c_int = @intCast(@sizeOf(c.sockaddr_in));
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.getsockname(
            listener,
            @ptrCast(&actual_addr),
            &actual_addr_len,
        ),
    );
    const port = std.mem.bigToNative(u16, actual_addr.sin_port);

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

    var peer_addr: c.sockaddr_in = undefined;
    var peer_addr_len: c_int = @intCast(@sizeOf(c.sockaddr_in));
    const peer_socket = c.accept(
        listener,
        @ptrCast(&peer_addr),
        &peer_addr_len,
    );
    try std.testing.expect(peer_socket != c.INVALID_SOCKET);
    defer _ = c.closesocket(peer_socket);

    const peer_event = c.WSACreateEvent();
    try std.testing.expect(peer_event != null);
    try std.testing.expect(peer_event != c.INVALID_HANDLE_VALUE);
    defer _ = c.WSACloseEvent(peer_event);
    try std.testing.expectEqual(
        @as(c_int, 0),
        c.WSAEventSelect(
            peer_socket,
            peer_event,
            c.FD_READ | c.FD_CLOSE,
        ),
    );

    var filler: [64 * 1024]u8 = undefined;
    @memset(&filler, 'x');
    var filled = false;
    var fill_iterations: usize = 0;
    while (fill_iterations < 4096) : (fill_iterations += 1) {
        const sent = c.send(
            transport.socket,
            &filler,
            @intCast(filler.len),
            0,
        );
        if (sent > 0) continue;
        if (sent == 0) return error.ExpectedSendWouldBlock;
        if (c.WSAGetLastError() == c.WSAEWOULDBLOCK) {
            filled = true;
            break;
        }
        return error.SendBufferFillFailed;
    }
    try std.testing.expect(filled);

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
                const received = c.recv(
                    peer_socket_handle,
                    &buffer,
                    @intCast(buffer.len),
                    0,
                );
                if (received > 0) continue;
                if (received == 0) break;
                if (c.WSAGetLastError() != c.WSAEWOULDBLOCK) break;

                const wait = c.WaitForSingleObject(peer_event_handle, 100);
                if (wait == c.WAIT_TIMEOUT) continue;
                if (wait != c.WAIT_OBJECT_0) break;

                var events: c.WSANETWORKEVENTS = undefined;
                if (c.WSAEnumNetworkEvents(
                    peer_socket_handle,
                    peer_event_handle,
                    &events,
                ) == c.SOCKET_ERROR) break;
                if (events.lNetworkEvents & c.FD_CLOSE != 0) break;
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
    const peer_sent = c.send(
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
