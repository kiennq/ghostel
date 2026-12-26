const std = @import("std");
const emacs = @import("emacs");
const GenericFraming = @import("GenericFraming.zig");
const MessageConnection = @import("MessageConnection.zig");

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
        errdefer module_alloc.free(host_header);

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
        errdefer module_alloc.free(host_header);

        return .{
            .endpoint = .{ .named_pipe = try module_alloc.dupe(u8, name) },
            .host = host_header,
        };
    }

    if (env.eq(kind, emacs.sym.@":emacs-stream") or env.eq(kind, emacs.sym.@":fed")) {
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
    if (env.isNil(value)) return .raw;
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
    }
    if (max_length > MessageConnection.max_message) {
        return error.InvalidLineLengthLimit;
    }

    return .{ .lines = .{
        .separator = separator,
        .max_length = max_length,
    } };
}

pub const OpenConfig = struct {
    pub const Strings = struct {
        path: [2049]u8,
        protocol: [129]u8,
    };

    framing: GenericFraming.Config,
    host: emacs.Value,
    path: []const u8 = "/",
    protocol: []const u8 = "",
    hello: ?[:0]u8 = null,
    no_reply: bool = false,

    pub fn deinit(self: OpenConfig) void {
        switch (self.framing) {
            .lines => |lines| module_alloc.free(lines.separator),
            .raw, .websocket => {},
        }
        if (self.hello) |hello| module_alloc.free(hello);
    }
};

pub fn openConfigFromValue(env: emacs.Env, value: emacs.Value, strings: *OpenConfig.Strings) !OpenConfig {
    var config: OpenConfig = .{
        .framing = try framingFromValue(env, value),
        .host = env.nil(),
    };
    errdefer config.deinit();
    const s = emacs.sym;
    if (config.framing != .websocket or env.eq(value, s.@":websocket")) return config;

    const options = env.f("cdr", .{value});
    try env.checkNonLocalExit();
    config.host = env.f("plist-get", .{ options, s.@":host" });
    try env.checkNonLocalExit();
    const path = env.f("plist-get", .{ options, s.@":path" });
    try env.checkNonLocalExit();
    if (env.isNotNil(path)) {
        config.path = try env.extractString(path, &strings.path);
        try env.checkNonLocalExit();
    }
    const protocol = env.f("plist-get", .{ options, s.@":protocol" });
    try env.checkNonLocalExit();
    if (env.isNotNil(protocol)) {
        config.protocol = try env.extractString(protocol, &strings.protocol);
        try env.checkNonLocalExit();
    }
    const hello = env.f("plist-get", .{ options, s.@":hello" });
    try env.checkNonLocalExit();
    if (env.isNotNil(hello)) {
        var buffer: ?[]u8 = null;
        errdefer if (buffer) |bytes| module_alloc.free(bytes);
        const bytes = try env.extractStringAlloc(module_alloc, hello, &buffer);
        try env.checkNonLocalExit();
        config.hello = bytes;
    }
    config.no_reply = env.isNotNil(env.f("plist-get", .{ options, s.@":no-reply" }));
    try env.checkNonLocalExit();
    return config;
}
