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

pub const Effect = struct {
    const Name = enum {
        @"ghostel--bell",
        @"ghostel--control-mode",
        @"ghostel--handle-notification",
        @"ghostel--osc-program-status",
        @"ghostel--osc-progress",
        @"ghostel--osc133-marker",
        @"ghostel--osc52-eval",
        @"ghostel--osc52-handle",
        @"ghostel--program-status-reset",
        @"ghostel--set-title",
        @"ghostel--update-directory",
    };

    const Argument = union(enum) { nil, truth, integer: i64, text: []const u8 };

    storage: []u8,
    name: Name,
    args: [8]Argument = undefined,
    len: usize = 0,

    // The v2 handoff ABI supplies serialized effects. Decode only the forms
    // emitted by writeEffect, on the reader thread, before queueing them.
    pub fn decode(alloc: std.mem.Allocator, form: []const u8) !Effect {
        if (form.len < 3 or form[0] != '(' or form[form.len - 1] != ')')
            return error.InvalidNativeEffect;
        const storage = try alloc.dupe(u8, form[1 .. form.len - 1]);
        errdefer alloc.free(storage);
        const name_end = std.mem.indexOfScalar(u8, storage, ' ') orelse storage.len;
        var result: Effect = .{
            .storage = storage,
            .name = std.meta.stringToEnum(Name, storage[0..name_end]) orelse
                return error.UnknownNativeEffect,
        };
        var i = name_end;
        while (i < storage.len) {
            if (storage[i] != ' ' or i + 1 == storage.len or result.len == result.args.len)
                return error.InvalidNativeEffect;
            i += 1;
            result.args[result.len] = if (storage[i] == '"') blk: {
                i += 1;
                const start = i;
                var end = start;
                while (i < storage.len and storage[i] != '"') {
                    if (storage[i] == '\\') {
                        i += 1;
                        if (i == storage.len) return error.InvalidNativeEffect;
                        storage[end] = switch (storage[i]) {
                            'n' => '\n',
                            'r' => '\r',
                            't' => '\t',
                            '\\', '"' => storage[i],
                            else => return error.InvalidNativeEffect,
                        };
                    } else {
                        storage[end] = storage[i];
                    }
                    end += 1;
                    i += 1;
                }
                if (i == storage.len) return error.InvalidNativeEffect;
                i += 1;
                break :blk .{ .text = storage[start..end] };
            } else blk: {
                const start = i;
                i = std.mem.indexOfScalarPos(u8, storage, i, ' ') orelse storage.len;
                const value = storage[start..i];
                if (std.mem.eql(u8, value, "nil")) break :blk .nil;
                if (std.mem.eql(u8, value, "t")) break :blk .truth;
                break :blk .{ .integer = std.fmt.parseInt(i64, value, 10) catch
                    return error.InvalidNativeEffect };
            };
            result.len += 1;
        }
        return result;
    }

    pub fn dispatch(self: Effect, env: emacs.Env, callback: emacs.Value) !void {
        var values: [10]emacs.Value = undefined;
        values[0] = emacs.sym.@":terminal-effect";
        values[1] = switch (self.name) {
            inline else => |name| @field(emacs.sym, @tagName(name)),
        };
        for (self.args[0..self.len], values[2..][0..self.len]) |arg, *value| {
            value.* = switch (arg) {
                .nil => env.nil(),
                .truth => env.t(),
                .integer => |n| env.makeInteger(n),
                .text => |bytes| env.makeString(bytes),
            };
        }
        _ = env.funcall(callback, values[0 .. self.len + 2]);
        try env.checkNonLocalExit();
    }
};

test "native effect decoding preserves arguments without interpreting text" {
    const alloc = std.testing.allocator;
    const form = "(ghostel--osc-program-status \"quoted \\\"\\\\\\n\" nil -3 t)";
    const effect = try Effect.decode(alloc, form);
    defer alloc.free(effect.storage);
    try std.testing.expectEqualStrings("quoted \"\\\n", effect.args[0].text);
    try std.testing.expectEqual(Effect.Argument.nil, effect.args[1]);
    try std.testing.expectEqual(@as(i64, -3), effect.args[2].integer);
    try std.testing.expectEqual(Effect.Argument.truth, effect.args[3]);
    try std.testing.expectError(error.InvalidNativeEffect, Effect.decode(alloc, "(ghostel--set-title \"unclosed)"));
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
