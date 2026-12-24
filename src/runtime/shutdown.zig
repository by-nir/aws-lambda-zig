//! Tells the runtime that Lambda is about to remove the instance.
//!
//! Lambda sends `SIGTERM` ahead of that, but only to a function that has an
//! extension. So the runtime registers one of its own, which asks for no events.
//! https://docs.aws.amazon.com/lambda/latest/dg/runtimes-extensions-api.html

const std = @import("std");
const posix = std.posix;
const Client = @import("../utils/Http.zig");
const log = @import("../utils/log.zig").runtime;

const URL_BASE = "/2020-01-01/extension/";
const URL_REGISTER = URL_BASE ++ "register";
const URL_NEXT = URL_BASE ++ "event/next";

const HEAD_NAME = "Lambda-Extension-Name";
const HEAD_ID = "Lambda-Extension-Identifier";

/// Has to be unique among the extensions of the function.
const EXTENSION_NAME = "aws-lambda-zig-shutdown";

const is_supported = Client.can_interrupt;

/// The end of the pipe that the signal handler writes to.
///
/// Signals belong to the process, so there is one for all servers.
var signal_fd: std.atomic.Value(posix.fd_t) = .init(-1);

/// A pipe turns the signal into something the runtime can wait for together with
/// the next event.
pipe: [2]posix.fd_t,
previous_action: if (is_supported) posix.Sigaction else void,
/// The extension’s request for its next event. No event ever comes, but Lambda
/// needs the request to stay open.
request: Client.Request,

/// Registers the extension, and starts to listen to the signal.
///
/// Must be called before the runtime asks for its first event, because that ends
/// the initialization of the function.
///
/// After `error.NotAvailable`, the function still works, only without a clean
/// shutdown. After any other error, Lambda may wait for the extension forever.
pub fn init(self: *@This(), arena: std.mem.Allocator, client: *Client) anyerror!void {
    if (!is_supported) return error.NotAvailable;

    self.pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    errdefer for (self.pipe) |fd| closeFd(fd);

    signal_fd.store(self.pipe[1], .release);
    errdefer signal_fd.store(-1, .release);
    posix.sigaction(.TERM, &.{
        .handler = .{ .handler = handleSignal },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    }, &self.previous_action);
    errdefer posix.sigaction(.TERM, &self.previous_action, null);

    const id = try register(arena, client);
    // Lambda waits for this request before it sends the first event.
    self.request = try client.sendUnanswered(URL_NEXT, &.{.{ .name = HEAD_ID, .value = id }});
}

pub fn deinit(self: *@This()) void {
    if (!is_supported) return;
    Client.abandon(&self.request);
    posix.sigaction(.TERM, &self.previous_action, null);
    signal_fd.store(-1, .release);
    for (self.pipe) |fd| closeFd(fd);
}

/// Becomes readable when the signal arrives.
pub fn interruptFd(self: @This()) posix.fd_t {
    return self.pipe[0];
}

fn register(arena: std.mem.Allocator, client: *Client) ![]const u8 {
    var result = try client.send(arena, URL_REGISTER, "{\"events\":[]}", .{
        .headers = &.{.{ .name = HEAD_NAME, .value = EXTENSION_NAME }},
    });
    if (result.status != .ok) {
        log.err("Registering the shutdown extension failed: {s}", .{result.body});
        return error.NotAvailable;
    }

    while (result.headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(HEAD_ID, header.name)) return header.value;
    }
    return error.MissingExtensionId;
}

fn handleSignal(_: posix.SIG) callconv(.c) void {
    const fd = signal_fd.load(.acquire);
    // When the pipe is full, it already tells about an earlier signal.
    if (fd != -1) _ = posix.system.write(fd, "!", 1);
}

fn closeFd(fd: posix.fd_t) void {
    _ = posix.system.close(fd);
}
