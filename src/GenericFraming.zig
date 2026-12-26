const std = @import("std");

const Allocator = std.mem.Allocator;

pub const default_line_max_length = 64 * 1024;
pub const default_line_separator = "\n";

pub const Kind = enum {
    raw,
    lines,
    websocket,
};

pub const Lines = struct {
    separator: []const u8,
    max_length: usize,
};

pub const Config = union(Kind) {
    raw,
    lines: Lines,
    websocket,
};

pub const LineFramer = struct {
    alloc: Allocator,
    separator: []u8,
    max_length: usize,
    pending: std.ArrayList(u8) = .empty,
    start: usize = 0,

    pub fn init(
        alloc: Allocator,
        separator: []const u8,
        max_length: usize,
    ) !LineFramer {
        if (separator.len == 0) return error.EmptyLineSeparator;
        if (max_length == 0) return error.InvalidLineLengthLimit;
        return .{
            .alloc = alloc,
            .separator = try alloc.dupe(u8, separator),
            .max_length = max_length,
        };
    }

    pub fn deinit(self: *LineFramer) void {
        self.pending.deinit(self.alloc);
        self.alloc.free(self.separator);
    }

    pub fn feed(self: *LineFramer, chunk: []const u8) !void {
        if (chunk.len == 0) return;
        if (self.start != 0) self.compact();
        try self.pending.appendSlice(self.alloc, chunk);
    }

    fn compact(self: *LineFramer) void {
        if (self.start == 0) return;
        const remaining = self.pending.items.len - self.start;
        if (remaining != 0) {
            std.mem.copyForwards(
                u8,
                self.pending.items[0..remaining],
                self.pending.items[self.start..],
            );
        }
        self.pending.items.len = remaining;
        self.start = 0;
    }

    fn allowedPartialLength(self: *const LineFramer) usize {
        const tail = self.pending.items[self.start..];
        var allowed = self.max_length;

        if (self.separator.len == 1 and self.separator[0] == '\n') {
            if (tail.len != 0 and tail[tail.len - 1] == '\r') {
                allowed += 1;
            }
            return allowed;
        }

        var prefix_len = self.separator.len -| 1;
        while (prefix_len != 0) : (prefix_len -= 1) {
            if (tail.len >= prefix_len and
                std.mem.eql(
                    u8,
                    tail[tail.len - prefix_len ..],
                    self.separator[0..prefix_len],
                ))
            {
                allowed += prefix_len;
                break;
            }
        }
        return allowed;
    }

    pub fn takeLine(self: *LineFramer) !?[]u8 {
        if (self.start == self.pending.items.len) {
            self.pending.items.len = 0;
            self.start = 0;
        }
        const tail = self.pending.items[self.start..];
        const relative_separator = std.mem.indexOf(
            u8,
            tail,
            self.separator,
        );
        if (relative_separator) |separator_offset| {
            const separator_index = self.start + separator_offset;
            var line_length = separator_index - self.start;
            if (self.separator.len == 1 and
                self.separator[0] == '\n' and
                line_length != 0 and
                self.pending.items[separator_index - 1] == '\r')
            {
                line_length -= 1;
            }
            if (line_length > self.max_length) return error.LineTooLong;

            const line = try self.alloc.dupe(
                u8,
                self.pending.items[self.start .. self.start + line_length],
            );
            errdefer self.alloc.free(line);
            self.start = separator_index + self.separator.len;
            if (self.start == self.pending.items.len) {
                self.pending.items.len = 0;
                self.start = 0;
            } else if (self.start >= 4096 and
                self.start * 2 >= self.pending.items.len)
            {
                self.compact();
            }
            return line;
        } else {
            if (tail.len > self.allowedPartialLength()) {
                return error.LineTooLong;
            }
            return null;
        }
    }

    pub fn finish(self: *LineFramer) !?[]u8 {
        if (self.start == self.pending.items.len) return null;
        const tail_len = self.pending.items.len - self.start;
        if (tail_len > self.max_length) return error.LineTooLong;
        const line = try self.alloc.dupe(
            u8,
            self.pending.items[self.start..],
        );
        self.pending.items.len = 0;
        self.start = 0;
        return line;
    }
};

test "line framer splits CRLF chunks and LF" {
    var framer = try LineFramer.init(
        std.testing.allocator,
        default_line_separator,
        16,
    );
    defer framer.deinit();

    try framer.feed("one\r");
    try std.testing.expect((try framer.takeLine()) == null);
    try framer.feed("\ntwo\nthree");

    if (try framer.takeLine()) |line| {
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("one", line);
    } else return error.ExpectedLine;

    if (try framer.takeLine()) |line| {
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("two", line);
    } else return error.ExpectedLine;

    try std.testing.expect((try framer.takeLine()) == null);
    if (try framer.finish()) |line| {
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("three", line);
    } else return error.ExpectedFinalPartialLine;
    try std.testing.expect((try framer.finish()) == null);
}

test "line framer supports custom separators and length limits" {
    var framer = try LineFramer.init(
        std.testing.allocator,
        "||",
        4,
    );
    defer framer.deinit();

    try framer.feed("ab||cd||");
    if (try framer.takeLine()) |line| {
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("ab", line);
    } else return error.ExpectedLine;
    if (try framer.takeLine()) |line| {
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("cd", line);
    } else return error.ExpectedFinalPartialLine;

    try framer.feed("12345");
    try std.testing.expectError(error.LineTooLong, framer.takeLine());
}

test "line framer waits across split CRLF and custom separator prefixes" {
    var crlf_framer = try LineFramer.init(
        std.testing.allocator,
        default_line_separator,
        4,
    );
    defer crlf_framer.deinit();
    try crlf_framer.feed("1234\r");
    try std.testing.expect((try crlf_framer.takeLine()) == null);
    try crlf_framer.feed("\n");
    if (try crlf_framer.takeLine()) |line| {
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("1234", line);
    } else return error.ExpectedCRLFLine;

    var custom_framer = try LineFramer.init(
        std.testing.allocator,
        "||",
        4,
    );
    defer custom_framer.deinit();
    try custom_framer.feed("1234|");
    try std.testing.expect((try custom_framer.takeLine()) == null);
    try custom_framer.feed("|tail");
    if (try custom_framer.takeLine()) |line| {
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("1234", line);
    } else return error.ExpectedCustomLine;
    if (try custom_framer.finish()) |line| {
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings("tail", line);
    } else return error.ExpectedCustomPartialLine;
}
