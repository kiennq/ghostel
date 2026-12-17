const std = @import("std");
const emacs = @import("emacs");
const WebSocket = @import("WebSocket.zig");

const Allocator = std.mem.Allocator;
const max_message = 64 * 1024 * 1024;
var module_alloc: Allocator = undefined;
var module_io: std.Io = undefined;

const Connection = struct {
    alloc: Allocator,
    client: WebSocket.Client,
    input: ?[]u8 = null,

    fn finalize(raw: ?*anyopaque) callconv(.c) void {
        const self: *Connection = @ptrCast(@alignCast(raw orelse return));
        if (self.input) |input| self.alloc.free(input);
        self.client.deinit();
        self.alloc.destroy(self);
    }
};

fn reply(env: emacs.Env, opcode: u8, payload: []const u8) !emacs.Value {
    std.debug.assert(payload.len <= 125);
    var copy: [125]u8 = undefined;
    @memcpy(copy[0..payload.len], payload);
    var wire: [131]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&wire);
    try WebSocket.encode(module_io, &writer, opcode, copy[0..payload.len]);
    return env.makeUnibyteString(writer.buffered());
}

pub fn setModuleRuntime(alloc: Allocator, io: std.Io) void {
    module_alloc = alloc;
    module_io = io;
}

pub const emacs_functions = [_]emacs.FunctionEntry{
    .{
        .name = "ghostel--websocket-new",
        .arity = .{ 3, 3 },
        .doc =
        \\Create a native WebSocket client for HOST, PATH and PROTOCOL.
        \\Return CLIENT as a generation-owned native handle.
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                var host_buf: [1025]u8 = undefined;
                var path_buf: [2049]u8 = undefined;
                var protocol_buf: [129]u8 = undefined;
                const host = try env.extractString(args[0], &host_buf);
                const path = try env.extractString(args[1], &path_buf);
                const protocol = try env.extractString(args[2], &protocol_buf);
                const connection = try module_alloc.create(Connection);
                errdefer module_alloc.destroy(connection);
                connection.* = .{
                    .alloc = module_alloc,
                    .client = try WebSocket.Client.init(module_alloc, module_io, host, path, protocol, max_message),
                };
                errdefer connection.client.deinit();
                return try env.makeUserPtr(Connection.finalize, connection);
            }
        },
    },
    .{
        .name = "ghostel--websocket-request",
        .arity = .{ 1, 1 },
        .doc = "Return the HTTP Upgrade request for native WebSocket CLIENT.",
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const connection = (try env.getUserPtrWithFinalizer(Connection, args[0], Connection.finalize)) orelse
                    return error.InvalidWebSocketHandle;
                return env.makeUnibyteString(connection.client.request);
            }
        },
    },
    .{
        .name = "ghostel-websocket-feed",
        .arity = .{ 2, 2 },
        .doc =
        \\Feed unibyte wire BYTES to CLIENT and return ordered events.
        \\Each event is (OPCODE . PAYLOAD), where PAYLOAD is unibyte.  An
        \\opcode of 0 marks a successful upgrade; -1 carries an HTTP status.
        \\Ping events (9) carry an encoded Pong to send, and Close events (8)
        \\carry (STATUS . REPLY), where REPLY is the encoded close response.
        \\
        \\(ghostel-websocket-feed CLIENT BYTES)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const connection = (try env.getUserPtrWithFinalizer(Connection, args[0], Connection.finalize)) orelse
                    return error.InvalidWebSocketHandle;
                var input: []u8 = try env.extractStringAlloc(connection.alloc, args[1], &connection.input);
                var events = env.nil();
                while (try connection.client.next(&input)) |event| {
                    const item = switch (event) {
                        .opened => env.cons(0, env.nil()),
                        .rejected => |status| env.cons(-1, status),
                        .text => |bytes| env.cons(1, env.makeUnibyteString(bytes)),
                        .binary => |bytes| env.cons(2, env.makeUnibyteString(bytes)),
                        .close => |bytes| blk: {
                            const status = if (bytes.len == 0) 1005 else std.mem.readInt(u16, bytes[0..2], .big);
                            break :blk env.cons(8, env.cons(status, try reply(env, 8, bytes)));
                        },
                        .ping => |bytes| env.cons(9, try reply(env, 10, bytes)),
                        .pong => |bytes| env.cons(10, env.makeUnibyteString(bytes)),
                    };
                    events = env.cons(item, events);
                    try env.checkNonLocalExit();
                }
                return if (env.isNil(events)) events else env.f("nreverse", .{events});
            }
        },
    },
    .{
        .name = "ghostel-websocket-encode",
        .arity = .{ 2, 2 },
        .doc =
        \\Encode unibyte BYTES as a masked client WebSocket frame with OPCODE.
        \\
        \\(ghostel-websocket-encode OPCODE BYTES)
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const opcode = std.math.cast(u8, env.cast(i64, args[0])) orelse return error.InvalidWebSocketOpcode;
                var buf: ?[]u8 = null;
                defer if (buf) |bytes| module_alloc.free(bytes);
                const payload = try env.extractStringAlloc(module_alloc, args[1], &buf);
                if (payload.len > max_message) return error.WebSocketMessageTooLarge;
                var out: std.Io.Writer.Allocating = .init(module_alloc);
                defer out.deinit();
                try WebSocket.encode(module_io, &out.writer, opcode, payload);
                return env.makeUnibyteString(out.written());
            }
        },
    },
};
