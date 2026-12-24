//! A simple HTTP client shared between the APIs.
const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const Client = std.http.Client;
const Threaded = std.Io.Threaded;
const Allocator = std.mem.Allocator;
const builtin = @import("builtin");
const package_version = @import("meta.zig").package_version;

pub const Header = std.http.Header;
pub const Request = Client.Request;
pub const BodyWriter = std.http.BodyWriter;
pub const HeaderIterator = std.http.HeaderIterator;

const USER_AGENT = std.fmt.comptimePrint(
    "aws-lambda-zig/{s} (Zig/{s})",
    .{ package_version, builtin.zig_version_string },
);

/// Whether `Options.interrupt` works on this system. Lambda runs on Linux, but
/// tests also run on the developer’s machine.
pub const can_interrupt = switch (builtin.os.tag) {
    .windows, .wasi => false,
    else => true,
};

uri: std.Uri,
client: Client,

pub fn init(self: *@This(), gpa: Allocator, origin: []const u8, io: Io) !void {
    const idx = std.mem.findScalar(u8, origin, ':');
    self.uri = std.Uri{
        .path = .{ .percent_encoded = "" },
        .scheme = "http",
        .host = .{ .raw = if (idx) |i| origin[0..i] else origin },
        .port = if (idx) |i|
            try std.fmt.parseUnsigned(u16, origin[i + 1 .. origin.len], 10)
        else
            null,
    };

    self.client = .{
        .allocator = gpa,
        .io = io,
    };
}

pub fn deinit(self: *@This()) void {
    self.client.deinit();
    self.* = undefined;
}

pub const Options = struct {
    request: Request.Headers = .{},
    headers: ?[]const Header = null,

    /// Gives up on the response with `error.Interrupted` as soon as there is
    /// something to read from this file. Requires `can_interrupt`.
    interrupt: ?std.posix.fd_t = null,
};

pub const Result = struct {
    status: std.http.Status,
    headers: HeaderIterator,
    body: []const u8,
};

pub fn send(
    self: *@This(),
    arena: Allocator,
    path: []const u8,
    payload: ?[]const u8,
    options: Options,
) !Result {
    const uri = self.uriFor(path);
    return self.sendUri(arena, uri, payload, options);
}

pub fn sendUri(
    self: *@This(),
    arena: Allocator,
    uri: std.Uri,
    payload: ?[]const u8,
    options: Options,
) !Result {
    const method: std.http.Method = if (payload == null) .GET else .POST;
    var req = try self.client.request(method, uri, .{
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
        .headers = prepareHeaders(options.request),
        .extra_headers = options.headers orelse &.{},
    });
    defer req.deinit();

    if (payload) |p| {
        req.transfer_encoding = .{ .content_length = p.len };
        var body = try req.sendBody(&.{});
        try body.writer.writeAll(p);
        try body.end();
    } else {
        try req.sendBodiless();
    }

    if (can_interrupt) if (options.interrupt) |fd| try waitForResponse(&req, fd);

    // The runtime does not follow redirects, so no buffer is needed.
    var res = try req.receiveHead(&.{});
    return parseResponse(arena, &res);
}

/// Blocks until the response starts, unless the other file is readable first.
fn waitForResponse(req: *Request, interrupt: std.posix.fd_t) !void {
    const socket = req.connection.?.stream_reader.stream.socket.handle;
    var fds = [_]std.posix.pollfd{
        .{ .fd = interrupt, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = socket, .events = std.posix.POLL.IN, .revents = 0 },
    };
    _ = try std.posix.poll(&fds, -1);
    if (fds[0].revents != 0) return error.Interrupted;
}

/// Sends a request without waiting for its response.
/// Pass the result to `abandon` once the response has no more use.
pub fn sendUnanswered(self: *@This(), path: []const u8, headers: []const Header) !Request {
    var req = try self.client.request(.GET, self.uriFor(path), .{
        .headers = prepareHeaders(.{}),
        .extra_headers = headers,
    });
    errdefer abandon(&req);
    try req.sendBodiless();
    return req;
}

/// Closes the connection of a request that is still waiting for its response.
pub fn abandon(req: *Request) void {
    // Otherwise the client would use the connection for another request.
    req.connection.?.closing = true;
    req.deinit();
}

pub fn openStream(
    self: *@This(),
    path: []const u8,
    options: Options,
    buffer: []u8,
    comptime prelude_raw: []const u8,
    prelude_args: anytype,
) !struct { Request, BodyWriter } {
    const uri = self.uriFor(path);
    var req = try self.client.request(.POST, uri, .{
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
        .headers = prepareHeaders(options.request),
        .extra_headers = options.headers orelse &.{},
    });
    errdefer req.deinit();

    req.transfer_encoding = .chunked;

    if (prelude_raw.len == 0) {
        const body = try req.sendBody(buffer);
        return .{ req, body };
    } else {
        var body = try req.sendBodyUnflushed(buffer);
        try body.writer.print(prelude_raw, prelude_args);
        try body.flush();
        return .{ req, body };
    }
}

pub fn closeStream(
    arena: Allocator,
    req: *Request,
    body: *BodyWriter,
    trailers: []const Header,
) !Result {
    defer req.deinit();

    try body.endChunked(.{
        .trailers = trailers,
    });

    var res = try req.receiveHead(&.{});
    return parseResponse(arena, &res);
}

fn uriFor(self: *@This(), path: []const u8) std.Uri {
    var uri = self.uri;
    uri.path = .{ .raw = path };
    return uri;
}

fn prepareHeaders(request: Request.Headers) Request.Headers {
    var headers = request;
    if (headers.user_agent == .default) {
        headers.user_agent = .{ .override = USER_AGENT };
    }
    return headers;
}

fn parseResponse(arena: Allocator, res: *Client.Response) !Result {
    // The header’s bytes MUST be consumed prior to initializing the body reader,
    // otherwise the pointer will be invalidated.
    const headers = try arena.dupe(u8, res.head.bytes);

    var transfer_buffer: [64]u8 = undefined;
    const reader = res.reader(&transfer_buffer);

    var buffer: std.Io.Writer.Allocating = .init(arena);
    _ = reader.streamRemaining(&buffer.writer) catch |err| switch (err) {
        error.ReadFailed => return res.bodyErr().?,
        else => |e| return e,
    };

    return .{
        .status = res.head.status,
        .headers = .init(headers),
        .body = buffer.written(),
    };
}
