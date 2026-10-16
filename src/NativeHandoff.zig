const std = @import("std");

const emacs = @import("emacs");
const loader = @import("dyn_loader_abi");

pub const ProtocolVersion: u32 = 2;
pub const ParserContract: [*:0]const u8 = "ghostel-native-parser-v2";

pub const EffectCallback = *const fn (
    context: *anyopaque,
    data: *const u8,
    len: usize,
) callconv(.c) bool;

pub const ReplyCallback = *const fn (
    context: *anyopaque,
    data: *const u8,
    len: usize,
) callconv(.c) bool;

/// A stack-scoped callback sink passed with each borrowed raw parser slice.
/// The effect callback receives one complete `(function args...)` Lisp form
/// per call. Reply is optional so a processless parser target may accept
/// output without installing a PTY response path.
pub const CallbackSink = extern struct {
    effect_context: *anyopaque,
    effect: EffectCallback,
    reply_context: ?*anyopaque,
    reply: ?ReplyCallback,
};

pub const RawPayload = extern struct {
    data: *const u8,
    len: usize,
    callbacks: *const CallbackSink,
};

var native_api: ?*const loader.NativeApiV1 = null;

pub fn setApi(api: *const loader.NativeApiV1) void {
    native_api = api;
}

/// The reader waits without holding its terminal lock.
pub const Gate = struct {
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    paused: bool = false,

    pub fn pause(self: *Gate, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.paused = true;
    }

    pub fn release(self: *Gate, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.paused = false;
        self.condition.broadcast(io);
    }

    pub fn waitUncancelable(self: *Gate, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.paused) {
            self.condition.waitUncancelable(io, &self.mutex);
        }
    }

    pub fn isPaused(self: *Gate, io: std.Io) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.paused;
    }
};

pub fn isAvailable() bool {
    return native_api != null;
}

pub fn box(
    raw_env: ?*emacs.c.emacs_env,
    target: *const loader.NativeTarget,
) ?emacs.Value {
    const api = native_api orelse return null;
    const value = api.box(raw_env, ParserContract, target);
    return if (value == null) null else value;
}

pub fn unbox(
    raw_env: ?*emacs.c.emacs_env,
    value: emacs.Value,
    target: *loader.NativeTarget,
) bool {
    const api = native_api orelse return false;
    return api.unbox(raw_env, value, ParserContract, target);
}

pub fn invoke(target: *const loader.NativeTarget, payload: *const RawPayload) bool {
    const api = native_api orelse return false;
    return api.invoke(target, @ptrCast(payload));
}

/// Serialize one complete Lisp effect form.
pub fn writeEffect(
    writer: *std.Io.Writer,
    comptime func: []const u8,
    args: anytype,
) !void {
    try writer.writeAll("(");
    try writer.writeAll(func);

    inline for (@typeInfo(@TypeOf(args)).@"struct".field_names) |field_name| {
        try writer.writeAll(" ");
        try writeEffectValue(writer, @field(args, field_name));
    }

    try writer.writeAll(")");
}

fn writeEffectValue(writer: *std.Io.Writer, val: anytype) !void {
    const T = @TypeOf(val);
    switch (@typeInfo(T)) {
        .pointer => try writeEffectString(writer, val),
        .optional => if (val) |v| try writeEffectValue(writer, v) else try writer.writeAll("nil"),
        .int => try writeEffectNumber(writer, val),
        .bool => try writer.writeAll(if (val) "t" else "nil"),
        else => @compileError(std.fmt.comptimePrint(
            "Unsupported native effect argument type: {}",
            .{T},
        )),
    }
}

fn writeEffectNumber(writer: *std.Io.Writer, val: anytype) !void {
    var buf: [128]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}", .{val});
    try writer.writeAll(text);
}

fn writeEffectString(writer: *std.Io.Writer, str: anytype) !void {
    const T = @TypeOf(str);
    switch (@typeInfo(T)) {
        .pointer => |ptr| switch (ptr.size) {
            .slice => {},
            .one => switch (@typeInfo(ptr.child)) {
                .array => {},
                else => @compileError("Unsupported native effect string pointer"),
            },
            else => @compileError("Unsupported native effect string pointer"),
        },
        else => @compileError("Native effect strings must be pointer or slice values"),
    }

    const bytes: []const u8 = str;
    try writer.writeAll("\"");
    for (bytes) |ch| {
        switch (ch) {
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            '"' => try writer.writeAll("\\\""),
            else => try writer.writeAll(&[_]u8{ch}),
        }
    }
    try writer.writeAll("\"");
}

test "native effect serializer emits one complete Lisp form" {
    var writer = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer writer.deinit();

    const marker = [1]u8{'A'};
    try writeEffect(
        &writer.writer,
        "ghostel--osc133-marker",
        .{ &marker, @as(?i64, null) },
    );
    try std.testing.expectEqualStrings(
        "(ghostel--osc133-marker \"A\" nil)",
        writer.written(),
    );
}

test "native callback sink reply is optional" {
    const Context = struct {
        fn effect(_: *anyopaque, _: *const u8, _: usize) callconv(.c) bool {
            return true;
        }
    };
    var context: u8 = 0;
    const sink = CallbackSink{
        .effect_context = @ptrCast(&context),
        .effect = &Context.effect,
        .reply_context = null,
        .reply = null,
    };
    try std.testing.expect(sink.reply == null);
}
