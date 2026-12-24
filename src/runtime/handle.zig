const std = @import("std");
const srv = @import("serve.zig");
const Server = srv.Server;
const log = @import("../utils/log.zig").runtime;

pub const Options = srv.Options;
pub const Context = @import("context.zig").Context;

const AsyncHandlerFn = fn (ctx: Context, event: []const u8) anyerror!void;
const SyncHandlerFn = fn (ctx: Context, event: []const u8) anyerror![]const u8;
const StreamingHandlerFn = fn (ctx: Context, event: []const u8, stream: Stream) anyerror!void;
const WriterHandlerFn = fn (ctx: Context, event: []const u8, response: *ResponseWriter) anyerror!void;

fn serve(proc_init: std.process.Init, options: Options, processorFn: srv.ProcessorFn) void {
    // Initialize the server.
    // If it fails we can return since the server already logged the error.
    var server: Server = undefined;
    Server.init(&server, proc_init, options) catch {
        return;
    };

    // Run the event loop until an error occurs or the process is terminated.
    defer server.deinit();
    server.listen(processorFn);
}

/// The entry point for a synchronous AWS Lambda function.
/// Accepts a handler function that processes each event separately.
pub fn handleSync(
    proc_init: std.process.Init,
    comptime handlerFn: SyncHandlerFn,
    options: Options,
) void {
    serve(proc_init, options, struct {
        fn f(server: *Server, ctx: Context, event: []const u8) srv.InvocationResult {
            if (handlerFn(ctx, event)) |output| {
                server.respondSuccess(output) catch return .abort;
            } else |e| {
                server.respondFailure(e, @errorReturnTrace()) catch return .abort;
            }

            return .success;
        }
    }.f);
}

/// The entry point for a synchronous AWS Lambda function that builds its
/// response with a writer.
/// Accepts a handler function that processes each event separately.
pub fn handleWriter(
    proc_init: std.process.Init,
    comptime handlerFn: WriterHandlerFn,
    options: Options,
) void {
    serve(proc_init, options, struct {
        fn f(server: *Server, ctx: Context, event: []const u8) srv.InvocationResult {
            var response = ResponseWriter.init(server, ctx.arena);

            if (handlerFn(ctx, event, &response)) {
                if (!response.isSent()) response.send() catch return .abort;
            } else |err| {
                if (response.isSent()) {
                    log.err(
                        "The handler returned an error after sending the response: {s}",
                        .{@errorName(err)},
                    );
                } else {
                    server.respondFailure(err, @errorReturnTrace()) catch return .abort;
                }
            }

            return .success;
        }
    }.f);
}

/// The entry point for an asynchronous AWS Lambda function.
/// Accepts a handler function that processes each event separately.
pub fn handleAsync(
    proc_init: std.process.Init,
    comptime handlerFn: AsyncHandlerFn,
    options: Options,
) void {
    serve(proc_init, options, struct {
        fn f(server: *Server, ctx: Context, event: []const u8) srv.InvocationResult {
            if (handlerFn(ctx, event)) {
                server.respondSuccess("") catch return .abort;
            } else |e| {
                server.respondFailure(e, @errorReturnTrace()) catch return .abort;
            }

            return .success;
        }
    }.f);
}

/// The entry point for a response streaming AWS Lambda function.
/// Accepts a streaming handler function that processes each event separately.
pub fn handleStreaming(
    proc_init: std.process.Init,
    comptime handlerFn: StreamingHandlerFn,
    options: Options,
) void {
    serve(proc_init, options, struct {
        fn f(server: *Server, ctx: Context, event: []const u8) srv.InvocationResult {
            var stream: Server.Stream = undefined;
            var state: Stream.State = .pending;

            handlerFn(ctx, event, .{
                .server = server,
                .stream = &stream,
                .state = &state,
            }) catch |err| switch (state) {
                .pending => {
                    server.respondFailure(err, @errorReturnTrace()) catch return .abort;
                    return .success;
                },
                .active => {
                    Stream.logFailure(err);
                    stream.close(.handlerFailed(err)) catch return .abort;
                    return .success;
                },
                .end => {
                    log.err(
                        "The handler returned an error after ending the response: {s}",
                        .{@errorName(err)},
                    );
                    return .success;
                },
            };

            switch (state) {
                .pending => {
                    server.respondFailure(error.NoResponse, @errorReturnTrace()) catch return .abort;
                    return .success;
                },
                .active => return if (stream.close(null)) .success else |_| .abort,
                .end => return .success,
            }
        }
    }.f);
}

pub const ResponseWriter = struct {
    server: *Server,
    buffer: std.Io.Writer.Allocating,
    state: State = .pending,

    const State = enum {
        pending,
        sent,
    };

    fn init(server: *Server, allocator: std.mem.Allocator) @This() {
        return .{
            .server = server,
            .buffer = .init(allocator),
        };
    }

    /// The writer that builds the response payload.
    pub fn writer(self: *@This()) *std.Io.Writer {
        return &self.buffer.writer;
    }

    /// **Optional**.
    /// Send the response to the client while the handler proceeds to do other
    /// work.
    ///
    /// The runtime sends the response on its own when the handler returns.
    pub fn send(self: *@This()) !void {
        if (self.state != .pending) return error.ResponseAlreadySent;

        try self.server.respondSuccess(self.buffer.written());
        self.state = .sent;
    }

    /// Whether the response was already sent to the client.
    pub fn isSent(self: @This()) bool {
        return self.state == .sent;
    }
};

pub const Stream = struct {
    server: *Server,
    stream: *Server.Stream,
    state: *State,

    const State = enum {
        pending,
        active,
        end,
    };

    /// Start streaming a response with the specified content type.
    ///
    /// The runtime allocates a buffer of the same length as `buffer`, because the
    /// content may outlive the handler.
    pub fn open(self: @This(), buffer: []u8, content_type: []const u8) !*std.Io.Writer {
        return self.openPrint(buffer, content_type, "", {});
    }

    /// Start streaming a response with the specified HTTP content type and a
    /// body payload.
    ///
    /// Warning: Note that `prelude_fmt` expects raw HTTP as it merely appends
    /// the bytes to the HTTP request.
    /// The user MUST format the payload with proper HTTP semantics (or use an
    /// event encoder).
    ///
    /// See `open` for the use of `buffer`.
    pub fn openPrint(
        self: @This(),
        buffer: []u8,
        content_type: []const u8,
        comptime prelude_fmt: []const u8,
        prelude_args: anytype,
    ) !*std.Io.Writer {
        if (self.state.* != .pending) return error.ReopeningStream;
        std.debug.assert(content_type.len > 0);

        self.stream.* =
            try self.server.streamSuccess(buffer, content_type, prelude_fmt, prelude_args);
        self.state.* = .active;
        return self.stream.writer();
    }

    /// Send a partial response buffer to the client.
    ///
    /// If an error occurs, the stream is closed and the handler should return
    /// as soon as possible.
    pub fn publish(self: Stream) !void {
        if (self.state.* != .active) return error.InactiveStream;
        try self.stream.flush();
    }

    /// **Optional**.
    /// End the response stream while the handler proceeds to do other work.
    pub fn close(self: @This()) !void {
        if (self.state.* != .active) return;
        try self.stream.close(null);
        self.state.* = .end;
    }

    /// End the response as failed, because the handler can’t complete it.
    /// The runtime does the same when the handler returns an error.
    ///
    /// A client that invokes the function through the Lambda API gets the error.
    /// A client of a **function URL does not**: it gets what was sent so far, and
    /// then a normal end. Mark the end of the content if the client has to know.
    pub fn fail(self: @This(), err: anyerror) !void {
        if (self.state.* != .active) return error.InactiveStream;
        logFailure(err);
        self.state.* = .end;
        try self.stream.close(.handlerFailed(err));
    }

    fn logFailure(err: anyerror) void {
        log.err("The handler failed after opening a stream: {s}", .{@errorName(err)});
    }

    /// Send a whole response instead of a stream.
    ///
    /// Lets a streaming function also process events that need no stream, such
    /// as the messages of a queue or the runs of a schedule. When there is
    /// nothing to respond, send an empty payload.
    pub fn respond(self: @This(), payload: []const u8) !void {
        if (self.state.* != .pending) return error.ResponseAlreadySent;
        try self.server.respondSuccess(payload);
        self.state.* = .end;
    }
};
