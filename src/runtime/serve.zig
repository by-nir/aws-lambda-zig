const std = @import("std");
const api = @import("api.zig");
const ctx = @import("context.zig");
const Shutdown = @import("shutdown.zig");
const HttpClient = @import("../utils/Http.zig");
const log = @import("../utils/log.zig").runtime;

pub const ProcessorFn =
    *const fn (
        server: *Server,
        ctx: ctx.Context,
        event: []const u8,
    ) InvocationResult;

pub const InvocationResult = enum {
    /// The runtime may process another event.
    success,
    /// The runtime should terminate the Lambda instance.
    abort,
};

pub const Options = struct {
    /// Called once, when Lambda is about to remove the instance. Use it to close
    /// what outlives an invocation, such as the connection to a database.
    ///
    /// It has 500 milliseconds to finish. The environment, the allocators, and
    /// the I/O of the context are ready to use, but there is no request.
    ///
    /// Don’t rely on it for work that must happen: Lambda does not call it when
    /// the function crashes or times out.
    ///
    /// Lambda only announces the end to a function that has an extension. So the
    /// runtime registers one, which counts towards the limit of 10 extensions.
    on_shutdown: ?*const fn (ctx: ctx.Context) void = null,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    io: std.Io,
    http: HttpClient,
    env: *std.process.Environ.Map,
    invocation: api.Invocation = .{},
    options: Options,
    shutdown: ?Shutdown,

    pub fn init(self: *@This(), proc_init: std.process.Init, options: Options) !void {
        errdefer self.* = undefined;

        self.gpa = proc_init.gpa;
        self.env = proc_init.environ_map;
        self.options = options;
        self.shutdown = null;

        self.arena = blk: {
            const child_alloc =
                if (@import("builtin").is_test)
                    std.testing.allocator
                else
                    std.heap.page_allocator;

            break :blk .init(child_alloc);
        };
        errdefer self.arena.deinit();

        const api_origin = blk: {
            const origin = self.env.get(api.ENV_ORIGIN);
            if (origin) |o| if (o.len > 0) break :blk o;

            return initFailed(
                self.arena.allocator(),
                null,
                error.MissingRuntimeOrigin,
                "Missing the runtime’s API origin URL",
            );
        };

        // Initialize threaded I/O. Owned by `Server`.
        self.threaded = std.Io.Threaded.init(self.gpa, .{
            .environ = proc_init.minimal.environ,
        });
        errdefer self.threaded.deinit();

        self.io = self.threaded.io();

        HttpClient.init(&self.http, self.gpa, api_origin, self.io) catch |err| {
            const msg = "Creating a HTTP client failed";
            return initFailed(self.arena.allocator(), null, err, msg);
        };
        errdefer self.http.deinit();

        if (options.on_shutdown != null) {
            self.shutdown = @as(Shutdown, undefined);
            self.shutdown.?.init(self.arena.allocator(), &self.http) catch |err| switch (err) {
                error.NotAvailable => {
                    log.err("Lambda will not call `on_shutdown`.", .{});
                    self.shutdown = null;
                },
                else => {
                    const msg = "Preparing the shutdown failed";
                    return initFailed(self.arena.allocator(), &self.http, err, msg);
                },
            };
        }
    }

    pub fn deinit(self: *@This()) void {
        if (self.shutdown) |*shutdown| shutdown.deinit();
        self.http.deinit();
        self.arena.deinit();
        self.threaded.deinit();
    }

    fn initFailed(
        arena: std.mem.Allocator,
        http: ?*HttpClient,
        err: anyerror,
        message: []const u8,
    ) anyerror {
        log.err("[Init] {s}: {s}", .{ message, @errorName(err) });
        const h2p = http orelse return err;

        const request = api.ErrorRequest{
            .type = err,
            .message = message,
        };

        const result = api.sendInitFail(arena, h2p, request) catch |e| {
            log.err(
                "Sending the initialization’s error report failed: {s}",
                .{@errorName(e)},
            );

            // Intentional return `err` instead of `e`.
            return err;
        };

        switch (result) {
            .accepted => {},
            .forbidden => |e| {
                log.err(
                    "Sending the initialization’s error report failed: {s}.\n{s}",
                    .{ e.type, e.message },
                );
            },
        }

        return err;
    }

    /// Event loop: request and invoke events sequentially.
    pub fn listen(self: *@This(), processorFn: ProcessorFn) void {
        var force_terminate = false;
        var context: ctx.Context = .{
            .io = self.io,
            .gpa = self.gpa,
            .arena = self.arena.allocator(),
            ._ = ctx.Internal{
                .client = &self.http,
                .force_destroy = &force_terminate,
            },
        };
        ctx.loadMeta(&context, self.env);

        const interrupt = if (self.shutdown) |s| s.interruptFd() else null;

        // Request the next event
        while (api.sendInvocationNext(
            self.arena.allocator(),
            &self.http,
            interrupt,
        )) |next| {
            // Handle the event
            switch (next) {
                // Failed retrieving the event
                .forbidden => |err| {
                    log.err(
                        "Requesting the next invocation failed: {s}.\n{s}",
                        .{ err.type, err.message },
                    );
                },

                // Update event-specific metadata
                .success => |event| {
                    self.invocation = .{
                        .request_id = event.request_id,
                        .id = event.invocation_id,
                    };
                    ctx.updateMeta(&context, event);

                    // Process the event
                    const status = processorFn(self, context, event.payload);
                    if (status == .abort) {
                        // The handler failed while processing the event.
                        return;
                    } else if (force_terminate) {
                        @panic("The handler requested to terminate the instance");
                    }
                },
            }

            // Clean-up ahead of the next invocation
            _ = self.arena.reset(.retain_capacity);
        } else |err| switch (err) {
            error.Interrupted => {
                context.request = .{};
                self.options.on_shutdown.?(context);
            },
            else => log.err("Requesting the next invocation failed: {s}", .{@errorName(err)}),
        }
    }

    pub fn respondFailure(
        self: *@This(),
        err: anyerror,
        trace: ?*std.lang.StackTrace,
    ) !void {
        log.err("The handler returned an error `{s}`.", .{@errorName(err)});

        // The test build drives the error paths on purpose, so it skips the
        // trace dump; it would only garble the test output.
        if (!@import("builtin").is_test) {
            if (trace) |st| {
                var buffer: [64]u8 = undefined;
                const stderr = std.debug.lockStderr(&buffer).terminal();
                defer std.debug.unlockStderr();

                try std.debug.writeErrorReturnTrace(st, stderr);
            }
        }

        const request: api.ErrorRequest = .handlerFailed(err);

        const alloc = self.arena.allocator();
        const result =
            api.sendInvocationFail(
                alloc,
                &self.http,
                self.invocation,
                request,
            ) catch |e| {
                log.err("Sending the invocation’s error report failed: {t}", .{e});
                return e;
            };

        switch (result) {
            .accepted => {},
            .bad_request, .forbidden => |e| {
                log.err(
                    "Sending the invocation’s error report failed: {s}.\n{s}",
                    .{ e.type, e.message },
                );
            },
        }
    }

    pub fn respondSuccess(self: *@This(), output: []const u8) !void {
        const arena = self.arena.allocator();
        const result =
            api.sendInvocationSuccess(
                arena,
                &self.http,
                self.invocation,
                output,
            ) catch |err| {
                log.err("Sending the invocation’s output failed: {t}", .{err});
                return err;
            };

        switch (result) {
            .accepted => {},
            .bad_request, .forbidden, .payload_too_large => |err| {
                log.err(
                    "Sending the invocation response failed: {s}.\n{s}",
                    .{ err.type, err.message },
                );
            },
        }
    }

    pub fn streamSuccess(
        self: *@This(),
        buffer: []u8,
        content_type: []const u8,
        comptime prelude_raw_http: []const u8,
        prelude_args: anytype,
    ) !Stream {
        const arena = self.arena.allocator();

        // The runtime closes the stream after the handler returned, and has to
        // send what is still in the buffer. The handler’s buffer is often on its
        // stack, so by then it is gone.
        const owned_buffer = try arena.alloc(u8, buffer.len);

        const request, const body =
            api.streamInvocationOpen(
                arena,
                &self.http,
                owned_buffer,
                self.invocation,
                content_type,
                prelude_raw_http,
                prelude_args,
            ) catch |err| {
                log.err("Opening a stream failed: {t}", .{err});
                return err;
            };

        return .{
            .arena = arena,
            .req = request,
            .body = body,
        };
    }

    pub const Stream = struct {
        req: HttpClient.Request,
        body: std.http.BodyWriter,
        arena: std.mem.Allocator,

        pub fn writer(self: *@This()) *std.Io.Writer {
            return &self.body.writer;
        }

        pub fn flush(self: *@This()) !void {
            self.flushWriter() catch |err| {
                log.err("Flushing the stream’s buffer failed: {t}", .{err});
                return err;
            };
        }

        pub fn close(self: *@This(), err: ?api.ErrorRequest) !void {
            self.body.writer.flush() catch |e| {
                log.err("Flushing the stream’s buffer failed: {t}", .{e});
                return e;
            };

            const result =
                api.streamInvocationClose(self.arena, &self.req, &self.body, err) catch |e| {
                    log.err("Closing the stream failed: {t}", .{e});
                    return e;
                };

            switch (result) {
                .accepted => {},
                .bad_request, .forbidden, .payload_too_large => |e| {
                    log.err(
                        \\Closing the stream failed: {s}.
                        \\{s}
                    , .{ e.type, e.message });
                },
            }
        }

        fn flushWriter(self: *@This()) !void {
            try self.body.writer.flush();
            try self.body.flush();
        }
    };
};
