const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const Allocator = mem.Allocator;
const Client = @import("../utils/Http.zig");
const log = @import("../utils/log.zig").runtime;

pub const ENV_ORIGIN = "AWS_LAMBDA_RUNTIME_API";

const URL_BASE = "/2018-06-01/runtime/";
const URL_INIT_FAIL: []const u8 = URL_BASE ++ "init/error";
const URL_INVOC_NEXT: []const u8 = URL_BASE ++ "invocation/next";
const URL_INVOC_SUCCESS: []const u8 = URL_BASE ++ "invocation/{s}/response";
const URL_INVOC_FAIL: []const u8 = URL_BASE ++ "invocation/{s}/error";
const URL_ERROR = "[{s}] Interpreting URL failed: {s}";

const HEAD_INVOCATION_ID = "Lambda-Runtime-Invocation-Id";

const ERROR_HEAD_TYPE = "Lambda-Runtime-Function-Error-Type";
const ERROR_HEAD_BODY = "Lambda-Runtime-Function-Error-Body";
const ERROR_CONTENT_TYPE = "application/vnd.aws.lambda.error+json";

const STREAM_HEAD_NAME = "Lambda-Runtime-Function-Response-Mode";
const STREAM_HEAD_VAL = "streaming";

pub const Error = error{ ParseError, ClientError, ContainerError, UnknownStatus } || Allocator.Error;

/// Identifies the invocation the runtime answers.
pub const Invocation = struct {
    /// The event’s request ID. It is part of the URL the result is posted to.
    request_id: []const u8 = "",

    /// The attempt’s invocation ID. A single request ID may be attempted more
    /// than once, and each attempt carries its own invocation ID.
    id: []const u8 = "",

    /// The header that echoes the invocation ID back to the API.
    ///
    /// Lambda accepts a request without it, for runtimes written before the
    /// header existed. It rejects a header that does not match the invocation,
    /// so an unknown ID sends nothing at all.
    fn echoHeader(self: Invocation) ?Client.Header {
        if (self.id.len == 0) return null;
        return .{ .name = HEAD_INVOCATION_ID, .value = self.id };
    }

    /// Fills `buffer` with the headers to send alongside a result.
    fn echoHeaders(self: Invocation, buffer: *[1]Client.Header) []const Client.Header {
        buffer[0] = self.echoHeader() orelse return &.{};
        return buffer;
    }
};

pub const ErrorRequest = struct {
    type: anyerror,
    message: []const u8,
    // TODO: stack_trace: ?[]const []const u8,

    /// Reports the error that the handler returned.
    pub fn handlerFailed(err: anyerror) ErrorRequest {
        return .{
            .type = err,
            .message = "The handler returned an error response.",
        };
    }
};

pub const ErrorResponse = struct {
    /// The error message.
    message: []const u8,

    /// The error type.
    type: []const u8,

    pub fn parse(arena: Allocator, json: []const u8) !ErrorResponse {
        const E = struct { errorMessage: []const u8, errorType: []const u8 };
        const parsed = std.json.parseFromSliceLeaky(E, arena, json, .{
            .allocate = .alloc_if_needed,
        }) catch return error.ParseError;

        return .{
            .message = parsed.errorMessage,
            .type = parsed.errorType,
        };
    }
};

/// Non-recoverable initialization error. The runtime should exit after
/// reporting the error. The error is served in response to the first invoke.
pub fn sendInitFail(arena: Allocator, client: *Client, err: ErrorRequest) Error!InitFailResult {
    const result = try sendError(arena, client, URL_INIT_FAIL, "Runtime", err, .{});
    return .init(arena, result);
}

/// This is an iterator-style blocking API call. Runtime makes this request when
/// it is ready to process a new invoke.
///
/// It returns `error.Interrupted` when there is something to read from the
/// `interrupt` file before the next event arrives.
pub fn sendInvocationNext(
    arena: Allocator,
    client: *Client,
    interrupt: ?std.posix.fd_t,
) (Error || error{Interrupted})!InvocationNextResult {
    var result = client.send(arena, URL_INVOC_NEXT, null, .{
        .interrupt = interrupt,
    }) catch |e| {
        if (e == error.Interrupted) return error.Interrupted;
        log.err("[Send Request] Client failed: {s}, Path: {s}", .{ @errorName(e), URL_INVOC_NEXT });
        return error.ClientError;
    };
    return .init(arena, &result);
}

/// Runtime makes this request in order to submit a response.
pub fn sendInvocationSuccess(
    arena: Allocator,
    client: *Client,
    invocation: Invocation,
    payload: []const u8,
) Error!InvocationSuccessResult {
    const path =
        try requestPath(arena, URL_INVOC_SUCCESS, invocation.request_id, "Invocation Success");

    var head_buffer: [1]Client.Header = undefined;
    var result =
        try sendRequest(arena, client, path, payload, invocation.echoHeaders(&head_buffer));
    return .init(arena, &result);
}

/// Runtime makes this request in order to stream a response.
pub fn streamInvocationOpen(
    arena: Allocator,
    client: *Client,
    buffer: []u8,
    invocation: Invocation,
    content_type: []const u8,
    comptime prelude_raw_http: []const u8,
    prelude_args: anytype,
) Error!struct { Client.Request, Client.BodyWriter } {
    const path =
        try requestPath(arena, URL_INVOC_SUCCESS, invocation.request_id, "Invocation Success");

    var headers: [3]Client.Header = .{
        .{ .name = STREAM_HEAD_NAME, .value = STREAM_HEAD_VAL },
        .{ .name = "Trailer", .value = ERROR_HEAD_TYPE ++ "," ++ ERROR_HEAD_BODY },
        undefined,
    };
    var head_count: usize = 2;
    if (invocation.echoHeader()) |head| {
        headers[2] = head;
        head_count = 3;
    }

    return client.openStream(path, .{
        .request = .{
            .authorization = .omit,
            .accept_encoding = .omit,
            .content_type = .{ .override = content_type },
        },
        .headers = headers[0..head_count],
    }, buffer, prelude_raw_http, prelude_args) catch |e| {
        log.err("[Stream Request] Client failed opening: {s}, Path: {s}", .{
            @errorName(e), path,
        });
        return error.ClientError;
    };
}

/// Close the stream.
///
/// Trailer headers are optional.
pub fn streamInvocationClose(
    arena: Allocator,
    req: *Client.Request,
    body: *Client.BodyWriter,
    err_req: ?ErrorRequest,
) Error!InvocationSuccessResult {
    var headers: [2]Client.Header = undefined;
    const trailers: []const Client.Header = if (err_req) |err| blk: {
        const err_type = arena.print("Handler.{s}", .{@errorName(err.type)}) catch |e| {
            log.err("[Send Error] Formatting error type failed: {s}", .{@errorName(e)});
            return error.ClientError;
        };

        const value = formatError(arena, "Handler", err) catch |e| {
            log.err("[Send Error] Formatting error body failed: {s}", .{@errorName(e)});
            return error.ClientError;
        };
        const value_encoded = arena.print("{b64}", .{value}) catch |e| {
            log.err("[Send Error] Encoding error body failed: {s}", .{@errorName(e)});
            return error.ClientError;
        };

        headers = .{
            .{ .name = ERROR_HEAD_TYPE, .value = err_type },
            .{ .name = ERROR_HEAD_BODY, .value = value_encoded },
        };
        break :blk &headers;
    } else &.{};

    var result = Client.closeStream(arena, req, body, trailers) catch |e| {
        log.err("[Stream Request] Client failed closing: {s}", .{@errorName(e)});
        return error.ClientError;
    };

    return .init(arena, &result);
}

/// The runtime makes this request to submit an error response. It can be
/// either a function error or a runtime error. The error is served in
/// response to the invocation.
pub fn sendInvocationFail(
    arena: Allocator,
    client: *Client,
    invocation: Invocation,
    err: ErrorRequest,
) Error!InvocationFailResult {
    const path = try requestPath(arena, URL_INVOC_FAIL, invocation.request_id, "Invocation Fail");
    const result = try sendError(arena, client, path, "Handler", err, invocation);
    return .init(arena, result);
}

fn requestPath(
    arena: Allocator,
    comptime fmt: []const u8,
    req_id: []const u8,
    err_phase: []const u8,
) ![]const u8 {
    return arena.print(fmt, .{req_id}) catch |e| {
        log.err(URL_ERROR, .{ err_phase, @errorName(e) });
        return e;
    };
}

fn sendError(
    arena: Allocator,
    client: *Client,
    path: []const u8,
    err_category: []const u8,
    err: ErrorRequest,
    invocation: Invocation,
) !Client.Result {
    // The Runtime API asks for a `<category>.<reason>` error type, the same
    // form the payload’s `errorType` uses.
    const error_type = arena.print("{s}.{s}", .{
        err_category,
        @errorName(err.type),
    }) catch |e| {
        log.err("[Send Error] Formatting error type failed: {s}", .{@errorName(e)});
        return error.ClientError;
    };

    var headers: [2]Client.Header = .{
        .{ .name = ERROR_HEAD_TYPE, .value = error_type },
        undefined,
    };
    var head_count: usize = 1;
    if (invocation.echoHeader()) |head| {
        headers[1] = head;
        head_count = 2;
    }

    const payload = formatError(arena, err_category, err) catch |e| {
        log.err("[Send Error] Formatting error failed: {s}", .{@errorName(e)});
        return error.ClientError;
    };

    return client.send(arena, path, payload, .{
        .headers = headers[0..head_count],
        .request = .{
            .authorization = .omit,
            .accept_encoding = .omit,
            .content_type = .{ .override = ERROR_CONTENT_TYPE },
        },
    }) catch |e| {
        log.err("[Send Error] Client failed: {s}, Path: {s}", .{ @errorName(e), path });
        return error.ClientError;
    };
}

fn sendRequest(
    arena: Allocator,
    client: *Client,
    path: []const u8,
    payload: ?[]const u8,
    headers: []const Client.Header,
) !Client.Result {
    return client.send(arena, path, payload, .{ .headers = headers }) catch |e| {
        log.err("[Send Request] Client failed: {s}, Path: {s}", .{ @errorName(e), path });
        return error.ClientError;
    };
}

fn formatError(arena: Allocator, err_category: []const u8, err: ErrorRequest) ![]const u8 {
    var buffer: std.Io.Writer.Allocating = .init(arena);

    try buffer.writer.print(
        \\{{"errorType":"{s}.
    , .{err_category});
    try std.json.Stringify.encodeJsonStringChars(@errorName(err.type), .{}, &buffer.writer);
    try buffer.writer.writeAll(
        \\","errorMessage":"
    );
    try std.json.Stringify.encodeJsonStringChars(err.message, .{}, &buffer.writer);
    try buffer.writer.writeAll(
        \\","stackTrace":[]}
    );

    return buffer.toOwnedSlice();
}

const Status = enum(u9) {
    success = 200,
    accepted = 202,
    bad_request = 400,
    forbidden = 403,
    payload_too_large = 413,
    /// Non-recoverable state.
    /// **runtime should exit promptly.**
    container_error = 500,
    _,

    pub fn from(http: std.http.Status) Status {
        return @fromBackingInt(@intCast(@backingInt(http)));
    }
};

const StatusResponse = struct {
    /// Status information.
    status: []const u8,

    pub fn parse(arena: Allocator, json: []const u8) !StatusResponse {
        const S = struct { status: []const u8 };
        const parsed = std.json.parseFromSliceLeaky(S, arena, json, .{
            .allocate = .alloc_if_needed,
        }) catch return error.ParseError;

        return .{ .status = parsed.status };
    }
};

pub const InvocationEvent = struct {
    /// AWS request ID associated with the request.
    request_id: []const u8,

    /// The attempt’s invocation ID, echoed back when the result is posted.
    invocation_id: []const u8 = &[_]u8{},

    /// X-Ray trace ID.
    xray_trace: []const u8,

    /// The function ARN requested.
    ///
    /// **This can be different in each invoke** that executes the same version.
    invoked_arn: []const u8,

    /// Function execution deadline counted in milliseconds since the _Unix epoch_.
    deadline_ms: u64,

    /// Information about the client application and device when invoked through the AWS Mobile SDK.
    client_context: []const u8 = &[_]u8{},

    /// Information about the Amazon Cognito identity provider when invoked through the AWS Mobile SDK.
    cognito_identity: []const u8 = &[_]u8{},

    /// JSON document specific to the invoking service’s event.
    payload: []const u8,

    pub fn parse(arena: Allocator, result: *Client.Result) !InvocationEvent {
        var event = std.mem.zeroInit(InvocationEvent, .{
            .payload = result.body,
        });

        while (result.headers.next()) |header| {
            if (mem.eql(u8, "Lambda-Runtime-Aws-Request-Id", header.name))
                event.request_id = try arena.dupe(u8, header.value)
            else if (mem.eql(u8, HEAD_INVOCATION_ID, header.name))
                event.invocation_id = try arena.dupe(u8, header.value)
            else if (mem.eql(u8, "Lambda-Runtime-Trace-Id", header.name))
                event.xray_trace = try arena.dupe(u8, header.value)
            else if (mem.eql(u8, "Lambda-Runtime-Invoked-Function-Arn", header.name))
                event.invoked_arn = try arena.dupe(u8, header.value)
            else if (mem.eql(u8, "Lambda-Runtime-Deadline-Ms", header.name))
                event.deadline_ms = std.fmt.parseInt(u64, header.value, 10) catch 0
            else if (mem.eql(u8, "Lambda-Runtime-Client-Context", header.name))
                event.client_context = try arena.dupe(u8, header.value)
            else if (mem.eql(u8, "Lambda-Runtime-Cognito-Identity", header.name))
                event.cognito_identity = try arena.dupe(u8, header.value);
        }

        return event;
    }

    /// Remaining time in **milliseconds** before the function execution aborts.
    /// Returns 0 once the deadline has passed.
    pub fn remaining(self: InvocationEvent, io: std.Io) u64 {
        const now_ms: u64 = @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
        return self.deadline_ms -| now_ms;
    }
};

test "InvocationEvent.remaining" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const now_ms: u64 = @intCast(std.Io.Clock.real.now(io).toMilliseconds());
    var event: InvocationEvent = .{
        .request_id = "",
        .xray_trace = "",
        .invoked_arn = "",
        .deadline_ms = now_ms + std.time.ms_per_min,
        .payload = "",
    };

    const left = event.remaining(io);
    try testing.expect(left > 0);
    try testing.expect(left <= std.time.ms_per_min);

    // A deadline that already passed returns 0 instead of underflowing.
    event.deadline_ms = now_ms - std.time.ms_per_min;
    try testing.expectEqual(0, event.remaining(io));
}

const InitFailResult = union(enum) {
    accepted: StatusResponse,
    forbidden: ErrorResponse,

    pub fn init(arena: Allocator, result: Client.Result) Error!InitFailResult {
        return switch (Status.from(result.status)) {
            .accepted => .{ .accepted = try StatusResponse.parse(arena, result.body) },
            .forbidden => .{ .forbidden = try ErrorResponse.parse(arena, result.body) },
            .container_error => error.ContainerError,
            else => error.UnknownStatus,
        };
    }
};

const InvocationNextResult = union(enum) {
    success: InvocationEvent,
    forbidden: ErrorResponse,

    pub fn init(arena: Allocator, result: *Client.Result) Error!InvocationNextResult {
        return switch (Status.from(result.status)) {
            .success => .{ .success = try InvocationEvent.parse(arena, result) },
            .forbidden => .{ .forbidden = try ErrorResponse.parse(arena, result.body) },
            .container_error => error.ContainerError,
            else => error.UnknownStatus,
        };
    }
};

const InvocationSuccessResult = union(enum) {
    accepted: StatusResponse,
    bad_request: ErrorResponse,
    forbidden: ErrorResponse,
    payload_too_large: ErrorResponse,

    pub fn init(arena: Allocator, result: *Client.Result) Error!InvocationSuccessResult {
        return switch (Status.from(result.status)) {
            .accepted => .{ .accepted = try StatusResponse.parse(arena, result.body) },
            .bad_request => .{ .bad_request = try ErrorResponse.parse(arena, result.body) },
            .forbidden => .{ .forbidden = try ErrorResponse.parse(arena, result.body) },
            .payload_too_large => .{ .payload_too_large = try ErrorResponse.parse(arena, result.body) },
            .container_error => error.ContainerError,
            else => error.UnknownStatus,
        };
    }
};

const InvocationFailResult = union(enum) {
    accepted: StatusResponse,
    bad_request: ErrorResponse,
    forbidden: ErrorResponse,

    pub fn init(arena: Allocator, result: Client.Result) Error!InvocationFailResult {
        return switch (Status.from(result.status)) {
            .accepted => .{ .accepted = try StatusResponse.parse(arena, result.body) },
            .bad_request => .{ .bad_request = try ErrorResponse.parse(arena, result.body) },
            .forbidden => .{ .forbidden = try ErrorResponse.parse(arena, result.body) },
            .container_error => error.ContainerError,
            else => error.UnknownStatus,
        };
    }
};
