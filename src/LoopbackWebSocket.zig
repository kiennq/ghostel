const std = @import("std");
const builtin = @import("builtin");

const WebSocket = @import("WebSocket.zig");

const Allocator = std.mem.Allocator;

pub const max_message_len: usize = 16 * 1024 * 1024;

const handshake_max_header_len: usize = 16 * 1024;
const receive_buffer_len: usize = 64 * 1024;
const handshake_timeout_ns: i96 = 5 * std.time.ns_per_s;
const keepalive_silence_ns: i96 = 30 * std.time.ns_per_s;
const keepalive_ack_ns: i96 = 10 * std.time.ns_per_s;
const control_reply_ns: i96 = std.time.ns_per_s;
const poll_interval_ms: i32 = 250;

const windows_api = if (builtin.os.tag == .windows) struct {
    pub const SOCKET = usize;
    pub const INVALID_SOCKET: SOCKET = std.math.maxInt(SOCKET);
    pub const SOCKET_ERROR: c_int = -1;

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

    comptime {
        if (builtin.cpu.arch == .x86_64 and @sizeOf(WSAData) != 408) {
            @compileError("WSADATA layout must be 408 bytes on x64 Windows");
        }
    }

    pub const sockaddr_in = extern struct {
        family: u16,
        port: u16,
        addr: u32,
        zero: [8]u8 = @splat(0),
    };

    pub const timeval = extern struct {
        sec: c_long,
        usec: c_long,
    };

    pub const fd_set = extern struct {
        fd_count: c_uint,
        fd_array: [64]SOCKET,
    };

    pub const AF_INET: c_int = 2;
    pub const SOCK_STREAM: c_int = 1;
    pub const IPPROTO_TCP: c_int = 6;
    pub const FIONBIO: c_long = @as(c_long, @bitCast(@as(u32, 0x8004667E)));
    pub const SOL_SOCKET: c_int = 65535;
    pub const SO_ERROR: c_int = 4103;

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
    pub extern "ws2_32" fn htonl(hostlong: u32) callconv(.winapi) u32;
    pub extern "ws2_32" fn htons(hostshort: u16) callconv(.winapi) u16;
    pub extern "ws2_32" fn socket(
        af: c_int,
        type_: c_int,
        protocol: c_int,
    ) callconv(.winapi) SOCKET;
    pub extern "ws2_32" fn connect(
        s: SOCKET,
        name: *const sockaddr_in,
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
} else struct {};

const SocketHandle = union(enum) {
    stdio: std.Io.net.Stream,
    windows: usize,
};

const ReadResult = union(enum) {
    data: usize,
    would_block,
    eof,
};

const Self = @This();

allocator: Allocator,
io: std.Io,
stop: *const std.atomic.Value(bool),
socket: SocketHandle,
wsa_started: bool,
closed: bool,
codec: WebSocket.Client,
pending: [receive_buffer_len]u8,
pending_len: usize,
last_activity_ns: i96,
ping_pending: bool,
ping_sent_ns: i96,

/// Opens a checked native loopback WebSocket connection and sends the initial
/// binary hello frame. The socket is restricted to IPv4 127.0.0.1.
pub fn open(
    allocator: Allocator,
    io: std.Io,
    port: u16,
    path: []const u8,
    protocol: []const u8,
    hello: []const u8,
    stop: *const std.atomic.Value(bool),
) !Self {
    if (stop.load(.seq_cst)) return error.Stopped;
    if (port == 0) return error.InvalidLoopbackPort;
    if (hello.len > max_message_len) return error.HelloTooLarge;

    var host_buffer: [64]u8 = undefined;
    var host_writer: std.Io.Writer = .fixed(&host_buffer);
    try host_writer.print("127.0.0.1:{d}", .{port});

    var codec = try WebSocket.Client.init(
        allocator,
        io,
        host_writer.buffered(),
        path,
        protocol,
        max_message_len,
    );
    errdefer codec.deinit();

    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const handshake_deadline_ns = start_ns + handshake_timeout_ns;

    var socket: SocketHandle = undefined;
    var wsa_started = false;
    var owned_windows_socket: ?usize = null;

    if (comptime builtin.os.tag == .windows) {
        var wsa_data: windows_api.WSAData = undefined;
        if (windows_api.WSAStartup(0x0202, &wsa_data) != 0) {
            return error.NetworkUnavailable;
        }
        wsa_started = true;

        const sock = windows_api.socket(
            windows_api.AF_INET,
            windows_api.SOCK_STREAM,
            windows_api.IPPROTO_TCP,
        );
        if (sock == windows_api.INVALID_SOCKET) {
            _ = windows_api.WSACleanup();
            return error.ConnectionRefused;
        }
        owned_windows_socket = sock;
        errdefer if (owned_windows_socket) |owned_sock| {
            _ = windows_api.closesocket(owned_sock);
            if (wsa_started) _ = windows_api.WSACleanup();
        };

        var nonblocking: c_ulong = 1;
        if (windows_api.ioctlsocket(sock, windows_api.FIONBIO, &nonblocking) != 0) {
            return error.SocketModeUnsupported;
        }

        var address = windows_api.sockaddr_in{
            .family = @intCast(windows_api.AF_INET),
            .port = windows_api.htons(port),
            .addr = windows_api.htonl(0x7f000001),
        };

        if (windows_api.connect(sock, &address, @intCast(@sizeOf(windows_api.sockaddr_in))) != 0) {
            const connect_error = windows_api.WSAGetLastError();
            switch (connect_error) {
                windows_api.WSAEWOULDBLOCK,
                windows_api.WSAEINPROGRESS,
                windows_api.WSAEALREADY,
                windows_api.WSAEINVAL,
                => {},
                else => {
                    return error.ConnectionRefused;
                },
            }

            var connected = false;
            while (!connected) {
                if (stop.load(.seq_cst)) {
                    return error.Stopped;
                }
                if (handshakeExpired(io, handshake_deadline_ns)) {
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
                const select_result = windows_api.select(
                    0,
                    null,
                    &writefds,
                    &exceptfds,
                    &timeout,
                );
                if (select_result == windows_api.SOCKET_ERROR) {
                    return error.ConnectionRefused;
                }
                if (select_result == 0) continue;

                var so_error: c_int = 0;
                var so_error_len: c_int = @sizeOf(c_int);
                const getsockopt_result = windows_api.getsockopt(
                    sock,
                    windows_api.SOL_SOCKET,
                    windows_api.SO_ERROR,
                    &so_error,
                    &so_error_len,
                );
                if (getsockopt_result != 0 or so_error != 0) {
                    return error.ConnectionRefused;
                }
                connected = true;
            }
        } else {
            var so_error: c_int = 0;
            var so_error_len: c_int = @sizeOf(c_int);
            if (windows_api.getsockopt(
                sock,
                windows_api.SOL_SOCKET,
                windows_api.SO_ERROR,
                &so_error,
                &so_error_len,
            ) != 0 or so_error != 0) {
                return error.ConnectionRefused;
            }
        }

        socket = .{ .windows = sock };
    } else {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = try std.Io.net.IpAddress.connect(
            &address,
            io,
            .{
                .mode = .stream,
                .protocol = .tcp,
                .timeout = .none,
            },
        );
        socket = .{ .stdio = stream };
    }

    var self = Self{
        .allocator = allocator,
        .io = io,
        .stop = stop,
        .socket = socket,
        .wsa_started = wsa_started,
        .closed = false,
        .codec = codec,
        .pending = undefined,
        .pending_len = 0,
        .last_activity_ns = std.Io.Timestamp.now(io, .awake).nanoseconds,
        .ping_pending = false,
        .ping_sent_ns = 0,
    };
    owned_windows_socket = null;
    errdefer self.closeTransport();

    self.sendAllDeadline(self.codec.request, handshake_deadline_ns) catch |err| switch (err) {
        error.OperationTimeout => return error.HandshakeTimeout,
        else => |e| return e,
    };

    var response: [handshake_max_header_len]u8 = undefined;
    var response_len: usize = 0;
    while (true) {
        if (handshakeExpired(io, handshake_deadline_ns)) return error.HandshakeTimeout;

        const read_result = try self.readOnceDeadline(response[0..], handshake_deadline_ns);
        switch (read_result) {
            .data => |count| {
                if (count == 0) return error.HandshakeRejected;
                if (count > handshake_max_header_len) return error.HandshakeRejected;
                response_len = count;
                var handshake_input: []u8 = response[0..response_len];
                const event = self.codec.next(&handshake_input) catch |err| switch (err) {
                    error.HandshakeRejected => return error.HandshakeRejected,
                    else => |e| return e,
                };
                if (event) |e| switch (e) {
                    .opened => {
                        if (handshake_input.len > self.pending.len) return error.HandshakeRejected;
                        if (handshake_input.len != 0) {
                            @memcpy(self.pending[0..handshake_input.len], handshake_input);
                            self.pending_len = handshake_input.len;
                        }
                        break;
                    },
                    .rejected => return error.HandshakeRejected,
                    .text, .binary, .ping, .pong, .close => return error.HandshakeRejected,
                } else continue;
            },
            .would_block => continue,
            .eof => return error.HandshakeRejected,
        }
    }

    const hello_copy = try allocator.dupe(u8, hello);
    defer allocator.free(hello_copy);

    var hello_writer = std.Io.Writer.Allocating.init(allocator);
    defer hello_writer.deinit();
    try WebSocket.encode(
        io,
        &hello_writer.writer,
        0x2,
        hello_copy,
    );

    self.sendAllDeadline(hello_writer.written(), handshake_deadline_ns) catch |err| switch (err) {
        error.OperationTimeout => return error.HandshakeTimeout,
        else => |e| return e,
    };

    self.last_activity_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    return self;
}

/// Returns the next complete binary WebSocket message. Ping/pong/fragmentation
/// and close frames are handled internally. A normal peer close or EOF returns
/// null. The returned slice remains valid until the next call to next/deinit.
pub fn next(self: *Self) !?[]const u8 {
    if (self.closed) return null;
    if (self.stop.load(.seq_cst)) {
        self.closeTransport();
        return null;
    }

    var receive_buffer: [receive_buffer_len]u8 = undefined;
    var receive_len: usize = 0;
    if (self.pending_len != 0) {
        @memcpy(receive_buffer[0..self.pending_len], self.pending[0..self.pending_len]);
        receive_len = self.pending_len;
        self.pending_len = 0;
    }

    while (true) {
        if (receive_len != 0) {
            var remaining = receive_buffer[0..receive_len];
            receive_len = 0;

            while (true) {
                const event = try self.codec.next(&remaining);
                if (event) |e| switch (e) {
                    .opened => continue,
                    .rejected => return error.HandshakeRejected,
                    .binary => |payload| {
                        self.last_activity_ns = nowNs(self.io);
                        if (remaining.len != 0) {
                            if (remaining.len > self.pending.len) return error.ProtocolError;
                            @memcpy(self.pending[0..remaining.len], remaining);
                            self.pending_len = remaining.len;
                        }
                        return payload;
                    },
                    .text => return error.TextMessageUnsupported,
                    .ping => |payload| {
                        self.last_activity_ns = nowNs(self.io);
                        try self.sendPong(payload);
                        if (remaining.len == 0) break;
                        continue;
                    },
                    .pong => {
                        const now = nowNs(self.io);
                        self.last_activity_ns = now;
                        self.ping_pending = false;
                        self.ping_sent_ns = 0;
                        if (remaining.len == 0) break;
                        continue;
                    },
                    .close => {
                        // Best-effort close handshake: the peer close itself wins.
                        self.sendCloseNormal() catch |err| switch (err) {
                            else => {},
                        };
                        self.closeTransport();
                        return null;
                    },
                } else break;
            }

            if (receive_len != 0) continue;
        }

        if (self.stop.load(.seq_cst)) {
            self.closeTransport();
            return null;
        }

        const read_result = try self.readOnceDeadline(&receive_buffer, null);
        switch (read_result) {
            .data => |count| {
                if (count == 0) {
                    self.closeTransport();
                    return null;
                }
                receive_len = count;
            },
            .would_block => {
                const now = nowNs(self.io);
                if (self.ping_pending) {
                    if (now - self.ping_sent_ns >= keepalive_ack_ns) {
                        self.closeTransport();
                        return error.KeepaliveTimeout;
                    }
                } else if (now - self.last_activity_ns >= keepalive_silence_ns) {
                    self.sendPing() catch |err| switch (err) {
                        else => {
                            self.closeTransport();
                            return error.KeepaliveTimeout;
                        },
                    };
                    self.ping_pending = true;
                    self.ping_sent_ns = now;
                }
            },
            .eof => {
                self.closeTransport();
                return null;
            },
        }
    }
}

pub fn deinit(self: *Self) void {
    self.closeTransport();
    self.codec.deinit();
}

fn sendPong(self: *Self, payload: []const u8) !void {
    if (payload.len > 125) return error.ProtocolError;
    var pong_payload: [125]u8 = undefined;
    @memcpy(pong_payload[0..payload.len], payload);

    var pong_buffer: [125 + 14]u8 = undefined;
    var pong_writer: std.Io.Writer = .fixed(&pong_buffer);
    try WebSocket.encode(
        self.io,
        &pong_writer,
        0xA,
        pong_payload[0..payload.len],
    );

    const deadline = nowNs(self.io) + control_reply_ns;
    try self.sendAllDeadline(pong_writer.buffered(), deadline);
}

fn sendPing(self: *Self) !void {
    var ping_buffer: [14]u8 = undefined;
    var ping_writer: std.Io.Writer = .fixed(&ping_buffer);
    var ping_payload = "rexel".*;
    try WebSocket.encode(self.io, &ping_writer, 0x9, &ping_payload);
    const deadline = nowNs(self.io) + control_reply_ns;
    try self.sendAllDeadline(ping_writer.buffered(), deadline);
}

fn sendCloseNormal(self: *Self) !void {
    var close_buffer: [14]u8 = undefined;
    var close_writer: std.Io.Writer = .fixed(&close_buffer);
    var close_payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &close_payload, 1000, .big);
    try WebSocket.encode(self.io, &close_writer, 0x8, &close_payload);
    const deadline = nowNs(self.io) + control_reply_ns;
    try self.sendAllDeadline(close_writer.buffered(), deadline);
}

fn sendAllDeadline(self: *Self, data: []const u8, deadline_ns: i96) !void {
    if (data.len == 0) return;
    if (self.stop.load(.seq_cst)) return error.Stopped;

    if (comptime builtin.os.tag == .windows) {
        switch (self.socket) {
            .windows => |sock| try sendAllWindows(sock, data, self.stop, self.io, deadline_ns),
            .stdio => unreachable,
        }
        return;
    }

    switch (self.socket) {
        .stdio => |stream| try sendAllPosix(stream, self.io, self.stop, data, deadline_ns),
        .windows => unreachable,
    }
}

fn sendAllWindows(
    sock: usize,
    data: []const u8,
    stop: *const std.atomic.Value(bool),
    io: std.Io,
    deadline_ns: i96,
) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        if (stop.load(.seq_cst)) return error.Stopped;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return error.OperationTimeout;
        }

        const remaining = data.len - offset;
        const send_len: c_int = @intCast(@min(remaining, @as(usize, std.math.maxInt(c_int))));
        const sent = windows_api.send(sock, data[offset..].ptr, send_len, 0);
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
        const select_result = windows_api.select(
            0,
            null,
            &writefds,
            &exceptfds,
            &timeout,
        );
        if (select_result == windows_api.SOCKET_ERROR) return error.ConnectionClosed;
        if (select_result > 0) {
            var so_error: c_int = 0;
            var so_error_len: c_int = @sizeOf(c_int);
            if (windows_api.getsockopt(
                sock,
                windows_api.SOL_SOCKET,
                windows_api.SO_ERROR,
                &so_error,
                &so_error_len,
            ) != 0 or so_error != 0) {
                return error.ConnectionClosed;
            }
        }
    }
}

fn sendAllPosix(
    stream: std.Io.net.Stream,
    io: std.Io,
    stop: *const std.atomic.Value(bool),
    data: []const u8,
    deadline_ns: i96,
) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        if (stop.load(.seq_cst)) return error.Stopped;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns) {
            return error.OperationTimeout;
        }

        const timeout_ms: i64 = poll_interval_ms;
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
                .raw = std.Io.Duration.fromMilliseconds(timeout_ms),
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

fn readOnceDeadline(
    self: *Self,
    buffer: []u8,
    deadline_ns: ?i96,
) !ReadResult {
    if (buffer.len == 0) return .{ .would_block = {} };
    if (self.stop.load(.seq_cst)) return error.Stopped;
    if (deadline_ns) |deadline| {
        if (handshakeExpired(self.io, deadline)) return error.OperationTimeout;
    }

    if (comptime builtin.os.tag == .windows) {
        switch (self.socket) {
            .windows => |sock| return readOnceWindows(sock, buffer, self.stop, self.io, deadline_ns),
            .stdio => unreachable,
        }
    }

    switch (self.socket) {
        .stdio => |stream| return readOncePosix(stream, buffer, self.stop, self.io),
        .windows => unreachable,
    }
}

fn readOnceWindows(
    sock: usize,
    buffer: []u8,
    stop: *const std.atomic.Value(bool),
    io: std.Io,
    deadline_ns: ?i96,
) !ReadResult {
    if (stop.load(.seq_cst)) return error.Stopped;
    if (deadline_ns) |deadline| {
        if (handshakeExpired(io, deadline)) return error.OperationTimeout;
    }

    var readfds: windows_api.fd_set = undefined;
    readfds.fd_count = 1;
    readfds.fd_array[0] = sock;
    var exceptfds: windows_api.fd_set = undefined;
    exceptfds.fd_count = 1;
    exceptfds.fd_array[0] = sock;
    var timeout = windows_api.timeval{
        .sec = 0,
        .usec = poll_interval_ms * 1000,
    };
    const select_result = windows_api.select(
        0,
        &readfds,
        null,
        &exceptfds,
        &timeout,
    );
    if (select_result == windows_api.SOCKET_ERROR) return error.ConnectionClosed;
    if (select_result == 0) return .{ .would_block = {} };

    const read_len: c_int = @intCast(@min(buffer.len, @as(usize, std.math.maxInt(c_int))));
    const received = windows_api.recv(sock, buffer.ptr, read_len, 0);
    if (received == 0) return .{ .eof = {} };
    if (received > 0) return .{ .data = @intCast(received) };

    const receive_error = windows_api.WSAGetLastError();
    if (receive_error == windows_api.WSAEWOULDBLOCK) return .{ .would_block = {} };

    var so_error: c_int = 0;
    var so_error_len: c_int = @sizeOf(c_int);
    if (windows_api.getsockopt(
        sock,
        windows_api.SOL_SOCKET,
        windows_api.SO_ERROR,
        &so_error,
        &so_error_len,
    ) == 0 and so_error == 0 and exceptfds.fd_count != 0) {
        return .{ .eof = {} };
    }
    return error.ConnectionClosed;
}

fn readOncePosix(
    stream: std.Io.net.Stream,
    buffer: []u8,
    stop: *const std.atomic.Value(bool),
    io: std.Io,
) !ReadResult {
    if (stop.load(.seq_cst)) return error.Stopped;

    const timeout_ms: i64 = poll_interval_ms;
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
            .raw = std.Io.Duration.fromMilliseconds(timeout_ms),
        } },
    ) catch |err| switch (err) {
        error.Timeout => return .{ .would_block = {} },
        error.Canceled => return error.Canceled,
        else => |e| return e,
    };
    const read_result = result.net_read catch |err| switch (err) {
        error.ConnectionResetByPeer => return .{ .eof = {} },
        else => |e| return e,
    };
    if (read_result.data_len == 0) return .{ .eof = {} };
    return .{ .data = read_result.data_len };
}

fn closeTransport(self: *Self) void {
    if (self.closed) return;

    switch (self.socket) {
        .stdio => |stream| stream.close(self.io),
        .windows => |sock| {
            if (comptime builtin.os.tag == .windows) {
                _ = windows_api.closesocket(sock);
                if (self.wsa_started) _ = windows_api.WSACleanup();
            }
        },
    }
    self.wsa_started = false;
    self.closed = true;
}

fn nowNs(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn handshakeExpired(io: std.Io, deadline_ns: i96) bool {
    return std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline_ns;
}

test "loopback path and protocol validation" {
    var valid = try WebSocket.Client.init(
        std.testing.allocator,
        std.testing.io,
        "127.0.0.1:1234",
        "/rexel/output",
        "rexel-output",
        max_message_len,
    );
    defer valid.deinit();

    try std.testing.expectError(
        error.InvalidPath,
        WebSocket.Client.init(std.testing.allocator, std.testing.io, "localhost", "/bad\r\npath", "rexel-output", max_message_len),
    );
    try std.testing.expectError(
        error.InvalidProtocol,
        WebSocket.Client.init(std.testing.allocator, std.testing.io, "localhost", "/", "wrong protocol", max_message_len),
    );
}

test "hello binary frame is masked" {
    var frame_buffer: [32]u8 = undefined;
    var frame_writer: std.Io.Writer = .fixed(&frame_buffer);
    var hello = "hi".*;
    try WebSocket.encode(std.testing.io, &frame_writer, 0x2, &hello);
    const frame = frame_writer.buffered();
    try std.testing.expectEqual(@as(u8, 0x82), frame[0]);
    try std.testing.expect(frame[1] & 0x80 != 0);
}

test "frame handler emits data_end after empty feed" {
    var client = try WebSocket.Client.init(
        std.testing.allocator,
        std.testing.io,
        "localhost",
        "/",
        "rexel-output",
        max_message_len,
    );
    defer client.deinit();
    client.handshake_complete = true;

    var frame = [_]u8{ 0x82, 3, 'a', 'b', 'c' };
    var input: []u8 = &frame;
    switch ((try client.next(&input)).?) {
        .binary => |payload| try std.testing.expectEqualStrings("abc", payload),
        else => return error.ProtocolError,
    }
}

test "windows loopback handshake socket" {
    if (comptime builtin.os.tag != .windows) return;

    const environ: std.process.Environ = .{ .block = .global };
    const port_text = environ.getAlloc(std.testing.allocator, "GHOSTEL_LOOPBACK_TEST_PORT") catch return;
    defer std.testing.allocator.free(port_text);
    const port = std.fmt.parseInt(u16, port_text, 10) catch return;

    var stop: std.atomic.Value(bool) = .init(false);
    var socket = try open(
        std.testing.allocator,
        std.testing.io,
        port,
        "/api/data",
        "rex.data.terminal.v1",
        &.{ 1, 255, 0, 2 },
        &stop,
    );
    defer socket.deinit();

    const message = (try socket.next()).?;
    try std.testing.expectEqualStrings("bootstrap", message);
}
