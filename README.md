# AWS Lambda Runtime for Zig
![Zig v0.17](https://img.shields.io/badge/Zig-v0.17-black?logo=zig&logoColor=F7A41D "Zig v0.17")
[![MIT License](https://img.shields.io/github/license/by-nir/aws-lambda-zig)](/LICENSE)

Write _AWS Lambda_ functions in Zig for blazing-fast invocations and cold starts.

[🐣 Quick Start](#quick-start) ·
[📒 Documentation](#documentation) ·
[💽 Demos](#demos)

## Benchmark
Zig makes it possible to build small, fast functions.

Minimal [Hello World](#hello-world) demo:

- ❄️ Cold invocation: `~11.5 ms`
- ⚡ Warm invocation: between `0.9 ms` and `1.5 ms`
- 💾 Max memory: `12 MB`
- 📦 Function size: `362 KB` (zip, stripped)

<details>
<summary>Testing environment and settings</summary>
<ul>
<li>Architecture: ARM64 (Graviton2)</li>
<li>OS: Amazon Linux 2023</li>
<li>Memory: 256 MB</li>
<li>Build options: single threaded, strip symbols</li>
</ul>
</details>

## Features
- [x] Runtime API
- [x] Runtime Metadata API
- [ ] Extensions API
- [ ] Telemetry API
- [x] Response streaming
- [x] CloudWatch & X-Ray integration
- [x] Lifecycle hooks ([shutdown](#shutdown))
- [x] Build system target configuration
- [x] Build system zip packaging
- [x] [Testing utilities](#testing)

### Service Events
_Feel free to open an issue for additional integrations, or better yet, open a pull request._

- [ ] Unified HTTP
- [x] Lambda URLs
- [ ] API Gateway
- [x] [S3](#s3)
- [x] [SQS](#sqs)
- [ ] SNS
- [x] [DynamoDB](#dynamodb)
- [x] [EventBridge & schedules](#eventbridge--schedules)
- [ ] Data Firehose

## Quick Start
1. Add a dependency to your project (replace `VERSION` with the desired version tag):
    ```console
    zig fetch --save git+https://github.com/by-nir/aws-lambda-zig#VERSION
    ```
2. Configure the build script.
3. Implement a handler function (either an event handler or a streaming handler).
4. Build a handler executable for the preferred target architecture:
    ```console
    zig build --release -Darch=x86
    zig build --release -Darch=arm
    ```
5. Archive the executable into a zip. Add a [package step](#packaging) to the
   build script, or archive it by hand:
    ```console
    zip -qj lambda.zip zig-out/bin/bootstrap
    ```
6. Deploy the zip archive to a Lambda function:
    - Configure it with _Amazon Linux 2023_ or other **OS-only runtime**.
    - Use your preferred deployment method: the AWS console, CLI, SAM, or CI.

### Build Script
```zig
const std = @import("std");
const lambda = @import("aws_lambda");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .fast,
    });

    // Add an architecture configuration option and resolve a target query.
    const target = lambda.resolveTargetQuery(b, lambda.archOption(b));

    // Import the runtime module
    const runtime = b.dependency("aws_lambda", .{}).module("lambda");

    // Create the handler’s module
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/main.zig"),
        .imports = &.{
            .{ .name = "aws-lambda", .module = runtime },
        },
        // .link_libc = true, // If glibc is required
        // .strip = true, // If debug symbols aren’t required
        // .single_threaded = true, // For small Lambda (RAM ≤ 1,769 MB)
    });

    // Compile an executable.
    const exe = b.addExecutable(.{
        .name = "bootstrap", // The executable name must be "bootstrap"!
        .root_module = mod
    });
}
```

### Event Handler
```zig
const std = @import("std");
const lambda = @import("aws-lambda");

// Entry point for the Lambda function.
pub fn main(init: std.process.Init) void {
    // Bind the handler to the runtime:
    lambda.handle(init, handler, .{});
}

// Each event is processed separately by the handler function.
// The function must have the following signature:
fn handler(
    ctx: lambda.Context,    // Metadata and utilities
    event: []const u8,      // Raw event payload (JSON)
) ![]const u8 {
    return "Hello, world!";
}
```

## Documentation

### Build
This library provides a runtime module that handles the Lambda lifecycle and communication with the execution environment.
To use it, follow these requirements:

- Import the Lambda Runtime module provided by this library and wrap your handler function with it.
- Build an executable named _bootstrap_ and archive it in a zip file.
- Use the _Amazon Linux 2023_ runtime.

#### Managed Target
AWS Lambda supports two architectures: _x86_64_ and _arm64_ based on _Graviton2_. To build the handler correctly and get the best performance, the build target must be configured accordingly.

The managed target resolver sets the optimal operating system, architecture, and CPU feature set. Call `lambda.resolveTargetQuery(*std.Build, arch)` to resolve the target for the given architecture (either `.x86` or `.arm`).

To add a CLI configuration option, call `lambda.archOption(*std.Build)` and pass the result to `lambda.resolveTargetQuery`.
It can then be set with `-Darch=x86` or `-Darch=arm` (it defaults to _x86_ when used manually).

#### Example Build Script
```zig
const std = @import("std");
const lambda = @import("aws_lambda");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .fast,
    });

    // Add an architecture CLI option (or hard code either `.x86` or `.arm`)
    const arch: lambda.Arch = lambda.archOption(b); 

    // Managed architecture target resolver
    const target = lambda.resolveTargetQuery(b, arch);

    // Import the runtime module
    const runtime = b.dependency("aws_lambda", .{}).module("lambda");

    // Create the handler’s module
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/main.zig"),
        .imports = &.{
            .{ .name = "aws-lambda", .module = runtime },
        },
        // .link_libc = true, // If glibc is required
        // .strip = true, // If debug symbols aren’t required
        // .single_threaded = true, // For small Lambda (RAM ≤ 1,769 MB)
    });

    // Compile an executable.
    const exe = b.addExecutable(.{
        .name = "bootstrap", // The executable name must be "bootstrap"!
        .root_module = mod
    });
    b.installArtifact(exe);

    // Pack the executable into `zig-out/lambda.zip`, ready to deploy.
    const archive = lambda.addPackageStep(b, exe);
    b.getInstallStep().dependOn(&b.addInstallFile(archive, "lambda.zip").step);
}
```

#### Packaging
AWS Lambda deploys a zip archive that has a single executable named _bootstrap_.

`lambda.addPackageStep(*std.Build, *std.Build.Step.Compile)` builds that archive. It returns the archive’s path inside the build cache, so the build script can install it or pass it to another step:

```zig
// Compile an executable.
const exe = b.addExecutable(.{
    .name = "bootstrap", // The executable name must be "bootstrap"!
    .root_module = mod,
});

// Pack it into `zig-out/lambda.zip`, ready to deploy.
const archive = lambda.addPackageStep(b, exe);
b.getInstallStep().dependOn(&b.addInstallFile(archive, "lambda.zip").step);
```

The archive has a fixed timestamp, so the same executable always produces the same bytes. The build system caches it by the executable’s content and only repacks when the executable changes.

### Event Handler
The event handler is the entry point for the Lambda function.

The library provides a runtime that handles the event lifecycle and communication with the Lambda’s execution environment. With it, you can focus on implementing only the meaningful part of processing and responding to the event.

Since the library manages the lifecycle, it expects the handler to have a specific signature. _Note that [response streaming](#response-streaming) has a dedicated lifecycle and handler signature._

The runtime provides four entry points, each with its own handler signature:

| Entry point | The handler’s response | Use it when |
| ----------- | ---------------------- | ----------- |
| `lambda.handle` | Returns the payload. | The payload is a single slice. |
| `lambda.handleWriter` | Writes the payload into a [response writer](#response-writer). | The payload is built in parts. |
| `lambda.handleAsync` | No payload. | The client does not expect a response. |
| `lambda.handleStream` | Writes the payload into a [stream](#response-streaming). | The client should get the response while it is still built. |

```zig
const std = @import("std");
const lambda = @import("aws-lambda");

// Entry point for the Lambda function.
// Each event is processed separately by the handler function.
pub fn main(init: std.process.Init) void {
    // Bind the handler to the runtime:
    lambda.handle(init, handlerSync, .{});

    // Alternatively, to build the response with a writer:
    lambda.handleWriter(init, handlerWriter, .{});

    // Alternatively, for asynchronous handlers:
    lambda.handleAsync(init, handlerAsync, .{});
}

fn handlerSync(
    ctx: lambda.Context,    // Metadata and utilities
    event: []const u8,      // Raw event payload (JSON)
) ![]const u8 {
    // Process the `event` payload and return a response payload.
    return switch (event.len) {
        0 => "Empty payload.",
        else => event,
    };
}

fn handlerWriter(
    ctx: lambda.Context,                // Metadata and utilities
    event: []const u8,                  // Raw event payload (JSON)
    response: *lambda.ResponseWriter,   // Response delegate
) !void {
    // Process the `event` payload and build a response payload in parts.
    const w = response.writer();
    try w.writeAll("Received a payload of ");
    try w.print("{d} bytes.", .{event.len});
}

fn handlerAsync(
    ctx: lambda.Context,    // Metadata and utilities
    event: []const u8,      // Raw event payload (JSON)
) !void {
    // Process the `event` payload...
}
```

#### Response Writer
Instead of returning the payload from the handler, a writer handler builds it with the _response writer_.

The runtime sends the payload to the client after the handler returns.
Sending it earlier is optional; after calling `response.send()` the handler may keep working.

| Method | Description |
| ------ | ----------- |
| `response.writer()` | The `std.Io.Writer` that builds the response payload. |
| `response.send()` | Optionally send the response to the client while continuing to process the event. |
| `response.isSent()` | Whether the response was already sent to the client. |

#### Errors & Logging
When a handler returns an error, the runtime will log it to _CloudWatch_ and return an error response to the client.

The runtime exposes a static logging function that can be used to manually log messages to _CloudWatch_. The function follows Zig’s standard logging conventions.

```zig
const lambda = @import("aws-lambda");

lambda.log.err("This error is logged to {s}.", .{"CloudWatch"});
```

> [!WARNING]
> In release mode, only the _error_ level is preserved; other levels are removed at compile time.
> This behavior may be overridden at build time.

#### Handler Context
The handler signature includes the parameter `ctx: lambda.Context`. It provides metadata and utilities to assist with processing the event.

The following sections describe the context...

#### Managed Resources
Since the runtime manages the function and invocation lifecycle, it also owns the memory. The _handler context_ provides two allocators:

| Allocator | Behavior |
| --------- | -------- |
| `ctx.gpa` | You own the memory and **must deallocate it** by the end of the invocation. |
| `ctx.arena` | The memory is tied to the invocation’s lifetime. The runtime will deallocate it on your behalf after the invocation resolves. |
| `ctx.io` | I/O interface for performing network and file operations. |

#### Environment Variables
The function's environment variables are mapped by the _handler context_. You can access them using the `env(key)` method:

```zig
const foo_value = ctx.env("FOO_KEY") orelse "some_default_value";
```

#### Invocation Metadata
Per-invocation metadata is provided by the _handler context_ `ctx.request` field. It contains the following fields:

| Field | Type | Description |
| ----- | ---- | ----------- |
| `request_id` | `[]const u8` | AWS request ID associated with the request. |
| `xray_trace` | `[]const u8` | X-Ray trace ID. |
| `invoked_arn` | `[]const u8` | The function ARN requested. It may be different in **each invoke** that executes the same version. |
| `deadline_ms` | `u64` | Function execution deadline counted in milliseconds since the _Unix epoch_. |
| `client_context` | `[]const u8` | Information about the client application and device when invoked through the AWS Mobile SDK. |
| `cognito_identity` | `[]const u8` | Information about the Amazon Cognito identity provider when invoked through the AWS Mobile SDK. |

#### X-Ray Trace
AWS libraries read the current invocation’s trace from the `_X_AMZN_TRACE_ID` environment value. The runtime refreshes it before each invocation, so it always matches `ctx.request.xray_trace`:

```zig
const trace = ctx.env("_X_AMZN_TRACE_ID");
```

> [!NOTE]
> The runtime refreshes its own copy of the environment, not the operating system’s.
> A library that calls the C `getenv` still reads the value the function started with.
> Zig has no portable way to set an environment value without linking _libc_.

#### Configuration Metadata
Static config metadata is provided by the _handler context_ `ctx.config` field. It contains the following fields:

| Field | Type | Description |
| ----- | ---- | ----------- |
| `aws_region` | `[]const u8` | AWS Region where the Lambda function is executed. |
| `aws_access_id` | `[]const u8` | Access key obtained from the function's [execution role](https://docs.aws.amazon.com/lambda/latest/dg/lambda-intro-execution-role.html). |
| `aws_access_secret` | `[]const u8` | Access key obtained from the function's [execution role](https://docs.aws.amazon.com/lambda/latest/dg/lambda-intro-execution-role.html). |
| `aws_session_token` | `[]const u8` | Access key obtained from the function's [execution role](https://docs.aws.amazon.com/lambda/latest/dg/lambda-intro-execution-role.html). |
| `func_name` | `[]const u8` | Name of the function. |
| `func_version` | `[]const u8` | Version of the function being executed. |
| `func_size` | `u16` | Amount of memory available to the function in MB. |
| `func_init` | `InitType` | Initialization type of the function. |
| `func_handler` | `[]const u8` | Handler location configured on the function. |
| `log_group` | `[]const u8` | Name of the Amazon CloudWatch Logs group for the function. |
| `log_stream` | `[]const u8` | Name of the Amazon CloudWatch Logs stream for the function. |

#### Runtime Metadata
To discover metadata about the runtime environment where the Lambda function runs, such as the Availability Zone ID, the _handler context_ provides a discovery method.

```zig
const meta = try ctx.runtimeMetadata();
```

The returned struct contains the following fields:

| Field | Type | Description |
| ----- | ---- | ----------- |
| `availability_zone_id` | `[]const u8` | Availability Zone ID where the Lambda function is executed. |

#### Force Termination
Request that the Lambda execution environment terminate the runtime **AFTER** returning the response to the client.

```zig
ctx.forceTerminateAfterResponse();
```

> [!WARNING]
> Use with caution! Only use this method when you assume the function won’t behave
> as expected in the following invocation.

### Response Streaming
The runtime supports streaming responses to the client; though implementing a streaming handler differs from the standard handler.

```zig
const std = @import("std");
const lambda = @import("aws-lambda");

// Entry point for the Lambda function.
pub fn main(init: std.process.Init) void {
    // Bind the handler to the runtime.
    lambda.handleStream(init, handler, .{});
}

// Each event is processed separately by the handler function.
// The function must have the following signature:
fn handler(
    ctx: lambda.Context,    // Metadata and utilities
    event: []const u8,      // Raw event payload (JSON)
    stream: lambda.Stream,  // Stream delegate
) !void {
    // Start streaming the response for a given content type.
    var buffer: [256]u8 = undefined;
    const writer = try stream.open(&buffer, "text/event-stream");

    // Append to the streaming buffer.
    try writer.writeAll("data: Message");
    try writer.print(" number {d}\n\n", .{1});

    // Send the buffer to the client.
    try stream.publish();

    // Wait for half a second.
    try ctx.io.sleep(.fromMilliseconds(500), .awake);

    // Send additional content to the client.
    try writer.writeAll("data: Message number 2\n\n");
    try writer.writeAll("data: Message number 3\n\n");
    try stream.publish();

    // Optionally close the stream.
    try stream.close();

    // Even after ending the stream we can still do more work in the handler...
}
```

#### Stream Delegate

Instead of returning the payload from the handler, a streaming handler uses the _stream delegate_.

Once the content type is known, the handler should call `stream.open(&buffer, content_type)` to open the response stream. After that, it can append content incrementally.
_Closing the stream is optional._ The runtime sends what is left and closes the stream after the handler returns.

| Method | Description |
| ------ | ----------- |
| `stream.open(&buffer, content_type)` | Opens the response stream for a provided HTTP content type. |
| `stream.openPrint(&buffer, content_type, fmt, args)` | Opens the response stream for a provided HTTP content type and initial body payload. The user MUST format the payload with proper HTTP semantics (or use a Event Encoder). |
| `stream.publish()` | Send the partial response buffer to the client. |
| `stream.close()` | Optionally conclude the response stream while continuing to process the event. |
| `stream.fail(err)` | Conclude the response stream as failed. The runtime does the same when the handler returns an error. |
| `stream.respond(payload)` | Send a whole response **instead** of a stream, for example to a [queue](#sqs). |

> [!WARNING]
> A client of a [function URL](#lambda-urls) can’t tell a stream that failed from a complete one: Lambda gives it the part that was sent, and then a normal end.
> When the client has to know, mark the end of the content yourself.
> A client that invokes the function through the Lambda API does get the error.

### Events of AWS Services
Every service sends an event of its own shape. The library parses the event into a struct, so the handler doesn’t have to deal with the JSON payload:

| Service | Parse the event | Setup |
| ------- | --------------- | ----- |
| [Lambda URLs](#lambda-urls) | `lambda.url.parseRequest` | Function URL |
| [SQS](#sqs) | `lambda.sqs.parseEvent` | Event source mapping |
| [EventBridge & schedules](#eventbridge--schedules) | `lambda.event_bridge.parseEvent` | Schedule, or rule |
| [S3](#s3) | `lambda.s3.parseEvent` | Event notification of the bucket |
| [DynamoDB](#dynamodb) | `lambda.dynamodb.parseEvent` | Event source mapping of the table’s stream |

Pass the arena of the context to the parser. The result may point into the payload, and is valid until the handler returns.

A single function can process events of several services:

```zig
fn handler(ctx: lambda.Context, payload: []const u8) ![]const u8 {
    switch (lambda.EventSource.detect(payload)) {
        .sqs => {
            const event = try lambda.sqs.parseEvent(ctx.arena, payload);
            return lambda.sqs.processEvent(ctx, event, {}, processMessage);
        },
        .event_bridge => {
            const event = try lambda.event_bridge.parseEvent(ctx.arena, payload);
            try processJob(ctx, event);
            return "";
        },
        else => return error.UnexpectedEvent,
    }
}
```

A [streaming function](#response-streaming) can do the same. Answer these events with `stream.respond(payload)` instead of opening a stream.

#### SQS
By default, one message that fails makes SQS deliver the **whole batch** again. `lambda.sqs.processEvent` calls a function for each message, and reports those that returned an error. SQS then only delivers these again.

```zig
fn handler(ctx: lambda.Context, payload: []const u8) ![]const u8 {
    const event = try lambda.sqs.parseEvent(ctx.arena, payload);
    return lambda.sqs.processEvent(ctx, event, {}, processMessage);
}

fn processMessage(ctx: lambda.Context, _: void, message: lambda.sqs.Message) !void {
    const Order = struct { id: u32 };
    const order = try std.json.parseFromSliceLeaky(Order, ctx.arena, message.body, .{});
    lambda.log.info("Processing the order {d}", .{order.id});
}
```

The third parameter of `processEvent` is passed on to the function, for state that it needs.

In a FIFO queue, the messages after the failed one are not processed. They are delivered again together with it, so the order stays the same.

> [!IMPORTANT]
> Add `ReportBatchItemFailures` to the `FunctionResponseTypes` of the event source mapping.
> Without it, Lambda ignores the response and **deletes the messages that failed**.

To process the messages in another way, for example all at once, report the failed ones with `lambda.sqs.encodeResponse(ctx.arena, failed_ids)`.

#### EventBridge & Schedules
EventBridge has two ways to call a function on a schedule: the newer _EventBridge Scheduler_, and the rules of an event bus. Both send the same event, and so do the other AWS services and applications that put events on a bus.

```zig
fn processJob(ctx: lambda.Context, event: lambda.event_bridge.Event) !void {
    if (!event.isSchedule()) return error.UnexpectedEvent;

    const Input = struct { job: enum { cleanup, report } };
    const input = try event.parseDetail(Input, ctx.arena);
    switch (input.job) {
        .cleanup => {}, // Clean up...
        .report => {}, // Send a report about `event.time`...
    }
}
```

A schedule has no detail of its own. To tell the function what to do, set the _input_ of the schedule’s target. EventBridge Scheduler replaces the keywords in it. With this input, the event has the same shape as the default one:

```json
{
  "id": "<aws.scheduler.execution-id>",
  "source": "aws.scheduler",
  "detail-type": "Scheduled Event",
  "time": "<aws.scheduler.scheduled-time>",
  "resources": ["<aws.scheduler.schedule-arn>"],
  "detail": { "job": "cleanup" }
}
```

EventBridge doesn’t wait for the response, so return an empty one. When the handler returns an error, Lambda calls it again, up to two times by default.

#### S3
```zig
const event = try lambda.s3.parseEvent(ctx.arena, payload);
for (event.records) |record| {
    if (!std.mem.startsWith(u8, record.name, "ObjectCreated:")) continue;
    lambda.log.info("{s} has {d} bytes", .{ record.object.key, record.object.size.? });
}
```

S3 encodes the key of the object in the event. The parser decodes it, so `object.key` is ready to use.

S3 may deliver events in a different order than they happened. `object.isBefore(other_object)` compares two events of the same key.

#### DynamoDB
```zig
fn handler(ctx: lambda.Context, payload: []const u8) ![]const u8 {
    const event = try lambda.dynamodb.parseEvent(ctx.arena, payload);
    return lambda.dynamodb.processEvent(ctx, event, {}, processChange);
}

fn processChange(_: lambda.Context, _: void, record: lambda.dynamodb.Record) !void {
    if (record.change == .remove) return;
    const title = lambda.dynamodb.find(record.new_image, "title") orelse return;
    lambda.log.info("The title is {s}", .{title.string});
}
```

The changes of an item have to be processed in order. So `processEvent` stops at the first error, and Lambda continues from that change. This requires `ReportBatchItemFailures`, the same as for [SQS](#sqs).

> [!IMPORTANT]
> Lambda repeats a change that fails until it is a day old, and later changes wait for it. Set `MaximumRetryAttempts` to give up earlier.
> Then also turn on `BisectBatchOnFunctionError`. Without it, Lambda gives up on the failed change **and all later ones in the batch**.

### Shutdown
Lambda removes an instance of the function after some minutes without events. To close what outlives an invocation, such as the connection to a database, set the `on_shutdown` option:

```zig
pub fn main(init: std.process.Init) void {
    lambda.handle(init, handler, .{
        .on_shutdown = closeConnections,
    });
}

fn closeConnections(ctx: lambda.Context) void {
    // ...
}
```

The function has 500 milliseconds to finish. Lambda doesn’t call it when the handler crashes or times out, so don’t rely on it for work that must happen.

> [!NOTE]
> Lambda only announces the shutdown to a function that has an extension.
> With this option, the runtime registers an internal one, which counts towards the limit of 10 extensions per function.

### Testing
`lambda.testing.invoke` runs a handler with the real runtime around it, but without AWS:

```zig
test "reports the messages that failed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const event = try lambda.testing.sqsEvent(arena.allocator(), &.{
        .{ .id = "1", .body = "{\"id\":108}" },
        .{ .id = "2", .body = "not an order" },
    });
    const result =
        try lambda.testing.invoke(std.testing.allocator, lambda.handle, handler, event, .{});
    defer result.deinit();

    try std.testing.expectEqualStrings(
        \\{"batchItemFailures":[{"itemIdentifier":"2"}]}
    , try result.expectSuccess());
}
```

| Function | Description |
| -------- | ----------- |
| `testing.invoke(gpa, entry, handler, event, options)` | Runs the handler for one event. The entry point is the one that `main` calls. The options set the environment variables and the metadata of the invocation. |
| `result.expectSuccess()` | The response, or a test failure when the handler returned an error. |
| `result.expectError(err)` | A test failure unless the handler returned this error. |
| `testing.urlEvent`, `sqsEvent`, `eventBridgeEvent`, `s3Event`, `dynamodbEvent` | Encode the payload that the service sends. Fields that you leave out have a default. |
| `testing.Tester` | A fake of the Lambda Runtime API, to send several events to one instance or to test `on_shutdown`. |

> [!NOTE]
> Zig’s test runner fails a test that logs an error, also through `lambda.log`.

## Demos
Each demo installs both `zig-out/bin/bootstrap` and `zig-out/lambda.zip`.

### Hello World
Writes a short message with a [response writer](#response-writer).

```console
zig build demo:hello --release -Darch=ARCH_OPTION
```

### Debug
⚠️ _Deploy with caution! May expose sensitive data to the public._

Returns the raw payload as-is:
```console
zig build demo:echo --release -Darch=ARCH_OPTION
```

Returns the function’s metadata, environment variables, and the event’s raw payload:
```console
zig build demo:debug --release -Darch=ARCH_OPTION
```

### Errors
Immediately returns an error; the runtime logs it to _CloudWatch_:
```console
zig build demo:fail --release -Darch=ARCH_OPTION
```

Returns an output larger than the Lambda limit; the runtime logs an error to _CloudWatch_:
```console
zig build demo:oversize --release -Darch=ARCH_OPTION
```

Forces the Lambda function instance to terminate after returning a response:
```console
zig build demo:terminate --release -Darch=ARCH_OPTION
```

⚠️ Use with caution!
_Only use this method when you assume the function won’t behave as expected in the following invocation._

### Response Streaming
👉 _Be sure to configure the Lambda function with URL enabled and RESPONSE_STREAM invoke mode._

Streams a response to the client and continues execution after the response completes:
```console
zig build demo:stream --release -Darch=ARCH_OPTION
```

### Events
Processes the events of [SQS, EventBridge, S3, and DynamoDB](#events-of-aws-services) in one function, and has a test:
```console
zig build demo:events --release -Darch=ARCH_OPTION
```

### Lambda URLs
⚠️ This is not a production-ready web server. Do not use it in production.

Uses Lambda URLs in buffered invoke mode to serve dynamic web pages:
```console
zig build demo:url_buffer --release -Darch=ARCH_OPTION
```

Uses Lambda URLs response streaming to serve dynamic updates:
```console
zig build demo:url_stream --release -Darch=ARCH_OPTION
```

## License
The author and contributors are not responsible for issues or damages caused by
the use of this software, any part of it, or its derivatives.
See [LICENSE](/LICENSE) for the full terms of use.

Disclaimer: **_AWS Lambda Runtime for Zig_ is not an official _Amazon Web Services_
software, nor is the author affiliated with _Amazon Web Services, Inc_.**
