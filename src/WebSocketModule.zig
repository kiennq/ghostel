const std = @import("std");
const emacs = @import("emacs");
const GenericFraming = @import("GenericFraming.zig");
const MessageConnection = @import("MessageConnection.zig");
const NativeProcess = @import("NativeProcess.zig");

const Allocator = std.mem.Allocator;
var module_alloc: Allocator = undefined;
var module_io: std.Io = undefined;

pub fn setModuleRuntime(alloc: Allocator, io: std.Io) void {
    module_alloc = alloc;
    module_io = io;
}

pub fn endpointFromValue(
    env: emacs.Env,
    value: emacs.Value,
    top_host: emacs.Value,
) !struct {
    endpoint: MessageConnection.Endpoint,
    host: []u8,
} {
    const consp = env.funcall(env.intern("consp"), &[_]emacs.Value{value});
    try env.checkNonLocalExit();
    if (env.isNil(consp)) return error.InvalidTransportEndpoint;

    const kind = env.f("car", .{value});
    try env.checkNonLocalExit();
    var host_buf: [2049]u8 = undefined;

    if (env.eq(kind, emacs.sym.@":tcp")) {
        const host_value = env.f("nth", .{ 1, value });
        try env.checkNonLocalExit();
        const host = try env.extractString(host_value, &host_buf);
        try env.checkNonLocalExit();
        const port_value = env.f("nth", .{ 2, value });
        try env.checkNonLocalExit();
        const raw_port = env.cast(i64, port_value);
        try env.checkNonLocalExit();
        const port = std.math.cast(u16, raw_port) orelse
            return error.InvalidTcpPort;
        if (port == 0) return error.InvalidTcpPort;

        const host_header = if (env.isNotNil(top_host))
            try extractAllocString(env, top_host)
        else
            try defaultTcpHostHeader(module_alloc, host, port);

        return .{
            .endpoint = .{ .tcp = .{
                .host = try module_alloc.dupe(u8, host),
                .port = port,
            } },
            .host = host_header,
        };
    }

    if (env.eq(kind, emacs.sym.@":named-pipe")) {
        const name_value = env.f("nth", .{ 1, value });
        try env.checkNonLocalExit();
        var name_buf: [4097]u8 = undefined;
        const name = try env.extractString(name_value, &name_buf);
        try env.checkNonLocalExit();
        const host_header = if (env.isNotNil(top_host))
            try extractAllocString(env, top_host)
        else
            try module_alloc.dupe(u8, "rex");

        return .{
            .endpoint = .{ .named_pipe = try module_alloc.dupe(u8, name) },
            .host = host_header,
        };
    }

    if (env.eq(kind, emacs.sym.@":emacs-stream")) {
        const host_header = if (env.isNotNil(top_host))
            try extractAllocString(env, top_host)
        else
            try module_alloc.dupe(u8, "rex");
        return .{
            .endpoint = .fed,
            .host = host_header,
        };
    }

    if (env.eq(kind, emacs.sym.@":fed")) {
        const host_header = if (env.isNotNil(top_host))
            try extractAllocString(env, top_host)
        else
            try module_alloc.dupe(u8, "rex");
        return .{
            .endpoint = .fed,
            .host = host_header,
        };
    }

    return error.InvalidTransportEndpoint;
}

fn defaultTcpHostHeader(
    alloc: Allocator,
    host: []const u8,
    port: u16,
) ![]u8 {
    var buf: [2054]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    if (std.mem.findScalar(u8, host, ':') != null and
        !(host.len >= 2 and host[0] == '['))
    {
        try writer.print("[{s}]:{d}", .{ host, port });
    } else {
        try writer.print("{s}:{d}", .{ host, port });
    }
    return alloc.dupe(u8, writer.buffered());
}

fn extractAllocString(env: emacs.Env, value: emacs.Value) ![]u8 {
    var buf: [2049]u8 = undefined;
    const extracted = try env.extractString(value, &buf);
    try env.checkNonLocalExit();
    return module_alloc.dupe(u8, extracted);
}

pub fn framingFromValue(env: emacs.Env, value: emacs.Value) !GenericFraming.Config {
    if (env.isNil(value)) return .websocket;
    if (env.eq(value, emacs.sym.@":raw")) return .raw;
    if (env.eq(value, emacs.sym.@":websocket")) return .websocket;
    if (env.eq(value, emacs.sym.@":lines")) {
        const separator = try module_alloc.dupe(
            u8,
            GenericFraming.default_line_separator,
        );
        return .{ .lines = .{
            .separator = separator,
            .max_length = GenericFraming.default_line_max_length,
        } };
    }

    const kind = env.f("car", .{value});
    try env.checkNonLocalExit();
    if (env.eq(kind, emacs.sym.@":raw")) return .raw;
    if (env.eq(kind, emacs.sym.@":websocket")) return .websocket;
    if (!env.eq(kind, emacs.sym.@":lines")) {
        return error.InvalidFrameFraming;
    }

    var separator = try module_alloc.dupe(
        u8,
        GenericFraming.default_line_separator,
    );
    errdefer module_alloc.free(separator);
    const options = env.f("cdr", .{value});
    try env.checkNonLocalExit();
    const separator_value = env.f("plist-get", .{ options, emacs.sym.@":separator" });
    try env.checkNonLocalExit();
    if (env.isNotNil(separator_value)) {
        var separator_buf: [2049]u8 = undefined;
        const extracted = try env.extractString(separator_value, &separator_buf);
        try env.checkNonLocalExit();
        const replacement = try module_alloc.dupe(u8, extracted);
        module_alloc.free(separator);
        separator = replacement;
    }
    if (separator.len == 0) return error.EmptyLineSeparator;

    var max_length: usize = GenericFraming.default_line_max_length;
    const max_length_value = env.f("plist-get", .{
        options,
        emacs.sym.@":max-line-length",
    });
    try env.checkNonLocalExit();
    if (env.isNotNil(max_length_value)) {
        const parsed = env.cast(i64, max_length_value);
        try env.checkNonLocalExit();
        if (parsed <= 0) return error.InvalidLineLengthLimit;
        max_length = std.math.cast(usize, parsed) orelse
            return error.InvalidLineLengthLimit;
    } else {
        const legacy_max_value = env.f("plist-get", .{
            options,
            emacs.sym.@":max-length",
        });
        try env.checkNonLocalExit();
        if (env.isNotNil(legacy_max_value)) {
            const parsed = env.cast(i64, legacy_max_value);
            try env.checkNonLocalExit();
            if (parsed <= 0) return error.InvalidLineLengthLimit;
            max_length = std.math.cast(usize, parsed) orelse
                return error.InvalidLineLengthLimit;
        }
    }
    if (max_length > MessageConnection.max_message) {
        return error.InvalidLineLengthLimit;
    }

    return .{ .lines = .{
        .separator = separator,
        .max_length = max_length,
    } };
}

pub const emacs_functions = [_]emacs.FunctionEntry{
    .{
        .name = "ghostel--connection-open",
        .arity = .{ 5, 6 },
        .doc =
        \\Open an endpoint-generic raw, line, or WebSocket connection.
        \\Return a generation-owned native connection handle.
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, nargs: isize, args: [*c]emacs.Value) !emacs.Value {
                var path_buf: [2049]u8 = undefined;
                var protocol_buf: [129]u8 = undefined;
                const path = try env.extractString(args[2], &path_buf);
                const protocol = try env.extractString(args[3], &protocol_buf);
                const framing = if (nargs > 5)
                    try framingFromValue(env, args[5])
                else
                    GenericFraming.Config.websocket;
                defer switch (framing) {
                    .lines => |lines| module_alloc.free(lines.separator),
                    .raw, .websocket => {},
                };

                const parsed = try endpointFromValue(env, args[1], args[0]);
                defer {
                    module_alloc.free(parsed.host);
                    switch (parsed.endpoint) {
                        .tcp => |tcp| module_alloc.free(tcp.host),
                        .named_pipe => |name| module_alloc.free(name),
                        .fed => {},
                    }
                }

                var writer = try NativeProcess.EventWriter.init(-1);
                writer.fd = @intCast(env.openChannel(args[4]));
                if (writer.fd < 0) return error.OpenChannelFailed;
                errdefer writer.close();

                const connection = try MessageConnection.start(
                    module_alloc,
                    module_io,
                    parsed.endpoint,
                    parsed.host,
                    path,
                    protocol,
                    framing,
                    writer,
                );
                errdefer connection.stop();
                connection.refcount.retain();
                errdefer connection.refcount.release();

                return try env.makeUserPtr(MessageConnection.finalize, connection);
            }
        },
    },
    .{
        .name = "ghostel--connection-send",
        .arity = .{ 3, 3 },
        .doc = "Send an opcode and unibyte payload on a raw connection handle.",
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const connection = (try env.getUserPtrWithFinalizer(
                    MessageConnection,
                    args[0],
                    MessageConnection.finalize,
                )) orelse return error.InvalidConnectionHandle;
                const opcode = std.math.cast(u8, env.cast(i64, args[1])) orelse
                    return error.InvalidWebSocketOpcode;
                var payload_buf: ?[]u8 = null;
                defer if (payload_buf) |payload| module_alloc.free(payload);
                const payload = try env.extractStringAlloc(module_alloc, args[2], &payload_buf);
                return env.makeValue(try connection.send(opcode, payload));
            }
        },
    },
    .{
        .name = "ghostel--connection-close",
        .arity = .{ 2, 3 },
        .doc =
        \\Explicitly close a raw connection handle.
        \\STATUS nil aborts; an integer status sends and flushes a Close frame.
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, nargs: isize, args: [*c]emacs.Value) !emacs.Value {
                const connection = (try env.getUserPtrWithFinalizer(
                    MessageConnection,
                    args[0],
                    MessageConnection.finalize,
                )) orelse return error.InvalidConnectionHandle;
                if (env.isNil(args[1])) {
                    connection.stop();
                    return env.nil();
                }
                const status = std.math.cast(u16, env.cast(i64, args[1])) orelse
                    return error.InvalidCloseStatus;
                var reason: []const u8 = "";
                var reason_buf: [512]u8 = undefined;
                if (nargs > 2 and env.isNotNil(args[2])) {
                    reason = try env.extractString(args[2], &reason_buf);
                }
                try connection.closeWithStatus(status, reason);
                return env.nil();
            }
        },
    },
    .{
        .name = "ghostel--connection-feed",
        .arity = .{ 2, 3 },
        .doc =
        \\Feed bytes or EOF to an Emacs-stream raw connection.
        \\Pass t on open, nil on EOF, or unibyte bytes.
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, nargs: isize, args: [*c]emacs.Value) !emacs.Value {
                const connection = (try env.getUserPtrWithFinalizer(
                    MessageConnection,
                    args[0],
                    MessageConnection.finalize,
                )) orelse return error.InvalidConnectionHandle;
                if (env.eq(args[1], env.t())) {
                    connection.feedReady();
                    return env.t();
                }
                if (env.isNil(args[1])) {
                    var reason_buf: [513]u8 = undefined;
                    const reason = if (nargs > 2 and env.isNotNil(args[2]))
                        try env.extractString(args[2], &reason_buf)
                    else
                        "";
                    connection.feedEOF(reason);
                    return env.nil();
                }
                var buf: ?[]u8 = null;
                defer if (buf) |bytes| module_alloc.free(bytes);
                const bytes = try env.extractStringAlloc(module_alloc, args[1], &buf);
                return env.makeValue(connection.feed(bytes));
            }
        },
    },
    .{
        .name = "ghostel--drain-connection-events",
        .arity = .{ 3, 3 },
        .doc =
        \\Drain typed native raw-connection events in order.
        ,
        .impl = struct {
            pub fn call(env: emacs.Env, _: isize, args: [*c]emacs.Value) !emacs.Value {
                const connection = (try env.getUserPtrWithFinalizer(
                    MessageConnection,
                    args[0],
                    MessageConnection.finalize,
                )) orelse return error.InvalidConnectionHandle;
                try connection.drain(env, args[1], env.isNotNil(args[2]));
                return env.nil();
            }
        },
    },
};
