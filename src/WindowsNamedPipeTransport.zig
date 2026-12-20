const std = @import("std");
const GenericTransport = @import("GenericTransport.zig");
const c = @import("windows_c");

pub const Transport = struct {
    handle: c.HANDLE,
    read_event: c.HANDLE,
    write_event: c.HANDLE,
    read_pending: bool,
    read_overlapped: c.OVERLAPPED,
    read_buffer: [64 * 1024]u8,
    read_start: usize = 0,
    read_end: usize = 0,

    pub fn deinit(self: *Transport, io: std.Io) void {
        _ = io;
        if (self.read_pending) self.cancelRead();
        if (self.read_event != c.INVALID_HANDLE_VALUE) _ = c.CloseHandle(self.read_event);
        if (self.write_event != c.INVALID_HANDLE_VALUE) _ = c.CloseHandle(self.write_event);
        if (self.handle != c.INVALID_HANDLE_VALUE) _ = c.CloseHandle(self.handle);
        self.read_event = c.INVALID_HANDLE_VALUE;
        self.write_event = c.INVALID_HANDLE_VALUE;
        self.handle = c.INVALID_HANDLE_VALUE;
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

            _ = c.ResetEvent(self.write_event);
            var overlapped = std.mem.zeroes(c.OVERLAPPED);
            overlapped.hEvent = self.write_event;

            var written: c.DWORD = 0;
            const chunk_len = @min(data.len - offset, @as(usize, 64 * 1024));
            if (c.WriteFile(
                self.handle,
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

            blk: {
                errdefer {
                    _ = c.CancelIoEx(self.handle, &overlapped);
                    _ = c.GetOverlappedResult(self.handle, &overlapped, &written, c.TRUE);
                }
                while (true) {
                    if (stop.load(.seq_cst)) return error.Stopped;
                    const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
                    if (now_ns >= deadline_ns) return error.OperationTimeout;
                    const timeout = GenericTransport.deadlineMillisecondsDword(now_ns, deadline_ns);
                    switch (GenericTransport.waitWindowsObject(wake, self.write_event, timeout)) {
                        .wake => wake.?.reset(),
                        .timeout => continue,
                        .failed => return error.IoFailed,
                        .ready => break :blk,
                    }
                }
            }

            if (c.GetOverlappedResult(self.handle, &overlapped, &written, c.TRUE) == 0) {
                switch (c.GetLastError()) {
                    c.ERROR_OPERATION_ABORTED, c.ERROR_BROKEN_PIPE, c.ERROR_NO_DATA => return error.ConnectionClosed,
                    else => return error.IoFailed,
                }
            }
            if (written == 0) return error.ConnectionClosed;
            offset += written;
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

        if (self.read_start < self.read_end) return self.takeRead(buffer);

        if (!self.read_pending) {
            _ = c.ResetEvent(self.read_event);
            self.read_overlapped = std.mem.zeroes(c.OVERLAPPED);
            self.read_overlapped.hEvent = self.read_event;

            var read: c.DWORD = 0;
            if (c.ReadFile(
                self.handle,
                self.read_buffer[0..].ptr,
                @intCast(@min(self.read_buffer.len, @as(usize, std.math.maxInt(c.DWORD)))),
                &read,
                &self.read_overlapped,
            ) != 0) return self.finishRead(buffer, read);

            switch (c.GetLastError()) {
                c.ERROR_IO_PENDING => self.read_pending = true,
                c.ERROR_OPERATION_ABORTED => return if (stop.load(.seq_cst)) error.Stopped else .eof,
                c.ERROR_BROKEN_PIPE, c.ERROR_NO_DATA, c.ERROR_INVALID_HANDLE => return .eof,
                else => return error.IoFailed,
            }
        }

        while (true) {
            if (stop.load(.seq_cst)) {
                self.cancelRead();
                return error.Stopped;
            }

            const timeout = if (deadline_ns) |deadline|
                GenericTransport.deadlineMillisecondsDword(
                    std.Io.Timestamp.now(io, .awake).nanoseconds,
                    deadline,
                )
            else
                c.INFINITE;
            switch (GenericTransport.waitWindowsObject(wake, self.read_event, timeout)) {
                .wake => {
                    if (wake) |w| w.reset();
                    return .would_block;
                },
                .timeout => {
                    if (deadline_ns) |deadline| {
                        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) {
                            return .would_block;
                        }
                    }
                    continue;
                },
                .failed => return error.IoFailed,
                .ready => {},
            }

            var read: c.DWORD = 0;
            self.read_pending = false;
            if (c.GetOverlappedResult(
                self.handle,
                &self.read_overlapped,
                &read,
                c.TRUE,
            ) == 0) {
                switch (c.GetLastError()) {
                    c.ERROR_OPERATION_ABORTED, c.ERROR_BROKEN_PIPE, c.ERROR_NO_DATA => return .eof,
                    else => return error.IoFailed,
                }
            }
            return self.finishRead(buffer, read);
        }
    }

    fn finishRead(self: *Transport, buffer: []u8, read: c.DWORD) GenericTransport.ReadResult {
        self.read_start = 0;
        self.read_end = @intCast(read);
        return if (read == 0) .eof else self.takeRead(buffer);
    }

    // A completed read stays in the overlapped buffer until callers drain it.
    fn takeRead(self: *Transport, buffer: []u8) GenericTransport.ReadResult {
        const count = @min(self.read_end - self.read_start, buffer.len);
        @memcpy(buffer[0..count], self.read_buffer[self.read_start..][0..count]);
        self.read_start += count;
        return .{ .data = count };
    }

    fn cancelRead(self: *Transport) void {
        _ = c.CancelIoEx(self.handle, &self.read_overlapped);
        var transferred: c.DWORD = 0;
        _ = c.GetOverlappedResult(self.handle, &self.read_overlapped, &transferred, c.TRUE);
        self.read_pending = false;
    }
};

pub fn open(
    io: std.Io,
    name: []const u8,
    stop: *const std.atomic.Value(bool),
    wake: ?*GenericTransport.Wake,
) !Transport {
    _ = wake;

    if (name.len == 0 or name.len > 4096) return error.InvalidNamedPipeName;
    for (name) |byte| {
        if (byte == 0) return error.NamedPipeNameContainsNul;
        if (byte == '\r' or byte == '\n') return error.InvalidNamedPipeName;
    }

    var full: [4096]u8 = undefined;
    const prefix = "\\\\.\\pipe\\";
    const full_name = if (std.mem.startsWith(u8, name, prefix)) name else std.fmt.bufPrint(&full, "{s}{s}", .{ prefix, name }) catch return error.InvalidNamedPipeName;

    var wide: [4097]u16 = undefined;
    const wide_len = std.unicode.utf8ToUtf16Le(&wide, full_name) catch
        return error.InvalidNamedPipeName;
    wide[wide_len] = 0;

    const read_event = c.CreateEventW(null, c.TRUE, c.FALSE, null);
    if (read_event == c.INVALID_HANDLE_VALUE or read_event == null) return error.NamedPipeUnavailable;
    errdefer _ = c.CloseHandle(read_event);
    const write_event = c.CreateEventW(null, c.TRUE, c.FALSE, null);
    if (write_event == c.INVALID_HANDLE_VALUE or write_event == null) return error.NamedPipeUnavailable;
    errdefer _ = c.CloseHandle(write_event);

    const start_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    const deadline_ns = start_ns + GenericTransport.handshake_timeout_ns;

    while (true) {
        if (stop.load(.seq_cst)) return error.Stopped;
        const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
        if (now_ns >= deadline_ns) return error.NamedPipeBusy;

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
            };
        }

        const error_code = c.GetLastError();
        if (error_code != c.ERROR_PIPE_BUSY) return error.NamedPipeUnavailable;
        const wait_timeout = GenericTransport.deadlineMillisecondsDword(now_ns, deadline_ns);
        if (c.WaitNamedPipeW(wide[0..wide_len :0].ptr, wait_timeout) == 0) {
            const wait_error = c.GetLastError();
            if (wait_error != c.ERROR_SEM_TIMEOUT) return error.NamedPipeUnavailable;
        }
    }
}

test "named pipe reads can return a completed burst in smaller slices" {
    var pipe: Transport = undefined;
    @memcpy(pipe.read_buffer[0..5], "abcde");
    var bytes: [3]u8 = undefined;
    const first = pipe.finishRead(&bytes, 5);
    try std.testing.expectEqualStrings("abc", bytes[0..first.data]);
    const rest = pipe.takeRead(&bytes);
    try std.testing.expectEqualStrings("de", bytes[0..rest.data]);
    try std.testing.expectEqual(pipe.read_end, pipe.read_start);
}
