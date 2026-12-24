//! Helpers for the tests of your own function. They need no AWS account and no
//! network.
//!
//! ```zig
//! test "greets by name" {
//!     const result = try lambda.testing.invoke(
//!         std.testing.allocator,
//!         lambda.handle,
//!         handler,
//!         "{\"name\":\"Zig\"}",
//!         .{},
//!     );
//!     defer result.deinit();
//!
//!     try std.testing.expectEqualStrings("Hello, Zig!", try result.expectSuccess());
//! }
//! ```
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const KeyVal = @import("utils/KeyVal.zig");
const hdl = @import("runtime/handle.zig");
const dynamodb = @import("event/dynamodb.zig");
const event_bridge = @import("event/event_bridge.zig");
const s3 = @import("event/s3.zig");
const sqs = @import("event/sqs.zig");
const url = @import("event/url.zig");

/// A fake of the Lambda Runtime API. Use it instead of `invoke` to send several
/// events to one instance of the function, or to test its `on_shutdown`.
pub const Tester = @import("debug/Tester.zig");

pub const InvokeOptions = struct {
    /// The options of the function’s entry point.
    runtime: hdl.Options = .{},

    /// The environment variables of the function.
    env: []const KeyVal = &.{},

    /// The function’s ARN, X-Ray trace, and other metadata of the invocation.
    /// The payload comes from the `event` parameter.
    metadata: Tester.Event = .{},
};

/// What the function sent back for an event.
pub const Result = struct {
    gpa: Allocator,

    /// The response, or the part of a stream that was sent before it failed.
    /// The runtime’s report when the function failed without a response.
    payload: []const u8,

    /// The error that the handler returned, for example `Handler.FileNotFound`.
    error_type: ?[]const u8,

    pub fn deinit(self: Result) void {
        self.gpa.free(self.payload);
        if (self.error_type) |s| self.gpa.free(s);
    }

    /// Returns the payload, or a test failure when the handler failed.
    pub fn expectSuccess(self: Result) ![]const u8 {
        if (self.error_type) |name| {
            std.debug.print("The handler failed: {s}\n", .{name});
            return error.TestUnexpectedResult;
        }
        return self.payload;
    }

    /// A test failure unless the handler returned this error.
    pub fn expectError(self: Result, expected: anyerror) !void {
        const name = self.error_type orelse {
            std.debug.print("The handler did not fail, but responded: {s}\n", .{self.payload});
            return error.TestUnexpectedResult;
        };
        const start = if (std.mem.findScalar(u8, name, '.')) |i| i + 1 else 0;
        try testing.expectEqualStrings(@errorName(expected), name[start..]);
    }
};

/// Runs a function for one event, with the real runtime around it.
///
/// `entry` is the entry point that `main` calls, for example `lambda.handle` or
/// `lambda.handleStream`.
pub fn invoke(
    gpa: Allocator,
    comptime entry: anytype,
    comptime handler: anytype,
    event: []const u8,
    options: InvokeOptions,
) !Result {
    var metadata = options.metadata;
    metadata.payload = event;

    var tester: Tester = undefined;
    try tester.init(gpa, &.{metadata});
    defer tester.deinit();
    for (options.env) |variable| {
        try tester.env_map.put(variable.key, variable.value);
    }

    entry(tester.processInit(), handler, options.runtime);

    try tester.expectPostCount(1);
    const post = try tester.post(0);

    const payload = try gpa.dupe(u8, post.body);
    errdefer gpa.free(payload);

    const error_name = "Lambda-Runtime-Function-Error-Type";
    const error_type = post.header(error_name) orelse post.trailer(error_name);
    return .{
        .gpa = gpa,
        .payload = payload,
        .error_type = if (error_type) |s| try gpa.dupe(u8, s) else null,
    };
}

test invoke {
    const Function = struct {
        fn greet(ctx: hdl.Context, event: []const u8) ![]const u8 {
            if (event.len == 0) return error.MissingName;
            return ctx.arena.print("{s}, {s}!", .{ ctx.env("GREETING") orelse "Hi", event });
        }

        fn stream(_: hdl.Context, event: []const u8, s: hdl.Stream) !void {
            var buffer: [16]u8 = undefined;
            const writer = try s.open(&buffer, "text/plain");
            try writer.writeAll("Hello");
            if (event.len == 0) return error.MissingName;
            try writer.print(", {s}!", .{event});
        }
    };

    const success = try invoke(testing.allocator, hdl.handleSync, Function.greet, "Zig", .{
        .env = &.{.{ .key = "GREETING", .value = "Hello" }},
    });
    defer success.deinit();
    try testing.expectEqualStrings("Hello, Zig!", try success.expectSuccess());

    const failure = try invoke(testing.allocator, hdl.handleSync, Function.greet, "", .{});
    defer failure.deinit();
    try failure.expectError(error.MissingName);

    const streamed = try invoke(testing.allocator, hdl.handleStreaming, Function.stream, "Zig", .{});
    defer streamed.deinit();
    try testing.expectEqualStrings("Hello, Zig!", try streamed.expectSuccess());

    const cut = try invoke(testing.allocator, hdl.handleStreaming, Function.stream, "", .{});
    defer cut.deinit();
    try cut.expectError(error.MissingName);
    try testing.expectEqualStrings("Hello", cut.payload);
}

/// The payload that a function URL sends for a request.
pub fn urlEvent(arena: Allocator, request: url.Request) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    const context = request.request_context;
    const http = context.http;

    try json.beginObject();
    try writeField(&json, "version", "2.0");
    try writeField(&json, "routeKey", "$default");
    try writeField(&json, "rawPath", request.raw_path orelse http.path orelse "/");
    try writeField(&json, "rawQueryString", request.raw_query orelse "");
    if (request.cookies.len > 0) {
        try json.objectField("cookies");
        try json.beginArray();
        for (request.cookies) |cookie| try json.write(try cookie.join(arena, "="));
        try json.endArray();
    }
    try json.objectField("headers");
    try writeKeyValues(&json, request.headers);
    if (request.query_parameters.len > 0) {
        try json.objectField("queryStringParameters");
        try writeKeyValues(&json, request.query_parameters);
    }

    try json.objectField("requestContext");
    try json.beginObject();
    try writeField(&json, "accountId", context.account_id orelse "anonymous");
    try writeField(&json, "apiId", context.api_id);
    if (context.authorizer == .iam) {
        const iam = context.authorizer.iam;
        try writeField(&json, "authorizer", .{ .iam = .{
            .accessKey = iam.access_key,
            .accountId = iam.account_id,
            .callerId = iam.caller_id,
            .principalOrgId = iam.principal_org_id,
            .userArn = iam.user_arn,
            .userId = iam.user_id,
        } });
    }
    try writeField(&json, "domainName", context.domain_name);
    try writeField(&json, "domainPrefix", context.domain_prefix);
    try writeField(&json, "http", .{
        .method = @tagName(http.method orelse .GET),
        .path = http.path orelse request.raw_path orelse "/",
        .protocol = http.protocol orelse "HTTP/1.1",
        .sourceIp = http.source_ip,
        .userAgent = http.user_agent,
    });
    try writeField(&json, "requestId", context.request_id);
    try writeField(&json, "routeKey", "$default");
    try writeField(&json, "stage", "$default");
    try writeField(&json, "time", context.time);
    try writeField(&json, "timeEpoch", context.time_epoch);
    try json.endObject();

    if (request.body) |body| try writeField(&json, "body", body);
    try writeField(&json, "isBase64Encoded", request.body_is_base64);
    try json.endObject();
    return out.written();
}

test urlEvent {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const request: url.Request = .{
        .raw_path = "/say%20%22hi%22",
        .raw_query = "a=1",
        .cookies = &.{.{ .key = "session", .value = "abc" }},
        .headers = &.{.{ .key = "host", .value = "example.com" }},
        .query_parameters = &.{.{ .key = "a", .value = "1" }},
        .body = "{\"b\":2}",
        .request_context = .{
            .account_id = "123456789012",
            .time_epoch = 1583348638390,
            .http = .{
                .method = .POST,
                .path = "/say \"hi\"",
                .protocol = "HTTP/2.0",
                .source_ip = "192.0.2.1",
                .user_agent = "test",
            },
            .authorizer = .{ .iam = .{ .user_id = "AIDACOSFODNN7EXAMPLE2" } },
        },
    };
    const event = try urlEvent(arena.allocator(), request);
    try testing.expectEqualDeep(request, try url.parseRequest(arena.allocator(), event));

    // Everything has a default.
    const minimal = try urlEvent(arena.allocator(), .{});
    const parsed = try url.parseRequest(arena.allocator(), minimal);
    try testing.expectEqualStrings("/", parsed.raw_path.?);
    try testing.expectEqual(.GET, parsed.request_context.http.method.?);
}

/// The payload that an SQS queue sends for a batch of messages.
pub fn sqsEvent(arena: Allocator, messages: []const sqs.Message) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try beginRecords(&json);
    for (messages) |message| {
        try json.beginObject();
        try writeField(&json, "messageId", message.id);
        try writeField(&json, "receiptHandle", message.receipt_handle);
        try writeField(&json, "body", message.body);

        try json.objectField("attributes");
        try json.beginObject();
        try writeNumberText(&json, "ApproximateReceiveCount", message.receive_count);
        try writeNumberText(&json, "SentTimestamp", message.sent_ms);
        try writeNumberText(&json, "ApproximateFirstReceiveTimestamp", message.first_received_ms);
        try writeField(&json, "SenderId", message.sender_id);
        try writeField(&json, "MessageGroupId", message.group_id);
        try writeField(&json, "MessageDeduplicationId", message.deduplication_id);
        try writeField(&json, "SequenceNumber", message.sequence_number);
        try writeField(&json, "AWSTraceHeader", message.xray_trace);
        try writeField(&json, "DeadLetterQueueSourceArn", message.dead_letter_source_arn);
        try json.endObject();

        try json.objectField("messageAttributes");
        try json.beginObject();
        for (message.attributes) |attribute| {
            try json.objectField(attribute.name);
            try json.beginObject();
            switch (attribute.value) {
                .string => |s| try writeField(&json, "stringValue", s),
                .binary => |s| {
                    try json.objectField("binaryValue");
                    try json.print("\"{b64}\"", .{s});
                },
            }
            try writeField(&json, "dataType", attribute.data_type);
            try json.endObject();
        }
        try json.endObject();

        try writeField(&json, "md5OfBody", message.body_md5);
        try writeField(&json, "eventSource", "aws:sqs");
        try writeField(&json, "eventSourceARN", message.queue_arn);
        try writeField(&json, "awsRegion", message.region);
        try json.endObject();
    }
    try endRecords(&json);
    return out.written();
}

test sqsEvent {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const messages: []const sqs.Message = &.{
        .{
            .id = "1",
            .body = "{\"to\":\"me\"}",
            .attributes = &.{
                .{ .name = "Kind", .data_type = "String", .value = .{ .string = "mail" } },
                .{ .name = "Raw", .data_type = "Binary", .value = .{ .binary = "\x00\xff" } },
            },
            .receive_count = 2,
            .sent_ms = 1798135984728,
            .group_id = "g1",
            .queue_arn = "arn:aws:sqs:us-east-2:123456789012:my-queue.fifo",
        },
        .{ .id = "2", .body = "second" },
    };
    const event = try sqsEvent(arena.allocator(), messages);
    try testing.expectEqualDeep(
        sqs.Event{ .records = messages },
        try sqs.parseEvent(arena.allocator(), event),
    );
}

/// The payload that an S3 bucket sends when its objects change.
pub fn s3Event(arena: Allocator, records: []const s3.Record) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .emit_null_optional_fields = false },
    };

    try beginRecords(&json);
    for (records) |record| {
        var key: std.Io.Writer.Allocating = .init(arena);
        try std.Uri.Component.percentEncode(&key.writer, record.object.key, isPlainKeyChar);

        try json.write(.{
            .eventVersion = record.version,
            .eventSource = "aws:s3",
            .awsRegion = record.region,
            .eventTime = record.time,
            .eventName = record.name,
            .userIdentity = .{ .principalId = record.principal_id },
            .requestParameters = .{ .sourceIPAddress = record.source_ip },
            .s3 = .{
                .s3SchemaVersion = "1.0",
                .configurationId = record.configuration_id,
                .bucket = .{ .name = record.bucket.name, .arn = record.bucket.arn },
                .object = .{
                    .key = key.written(),
                    .size = record.object.size,
                    .eTag = record.object.etag,
                    .versionId = record.object.version_id,
                    .sequencer = record.object.sequencer,
                },
            },
        });
    }
    try endRecords(&json);
    return out.written();
}

fn isPlainKeyChar(char: u8) bool {
    return switch (char) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '.', '_', '-', '*' => true,
        else => false,
    };
}

test s3Event {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const records: []const s3.Record = &.{
        .{
            .name = "ObjectCreated:Put",
            .bucket = .{ .name = "my-bucket", .arn = "arn:aws:s3:::my-bucket" },
            .object = .{ .key = "a folder/1+1=2 100%.txt", .size = 3, .etag = "764efa88" },
        },
        .{ .name = "ObjectRemoved:Delete", .object = .{ .key = "old", .sequencer = "0A" } },
    };
    const event = try s3Event(arena.allocator(), records);
    try testing.expectEqualDeep(
        s3.Event{ .records = records },
        try s3.parseEvent(arena.allocator(), event),
    );
}

/// The payload that the stream of a DynamoDB table sends for a batch of changes.
pub fn dynamodbEvent(arena: Allocator, records: []const dynamodb.Record) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try beginRecords(&json);
    for (records) |record| {
        try json.beginObject();
        try writeField(&json, "eventID", record.id);
        try writeField(&json, "eventName", switch (record.change) {
            .insert => "INSERT",
            .modify => "MODIFY",
            .remove => "REMOVE",
        });
        try writeField(&json, "eventSource", "aws:dynamodb");
        try writeField(&json, "awsRegion", record.region);
        if (record.is_expired) {
            try writeField(&json, "userIdentity", .{
                .type = "Service",
                .principalId = "dynamodb.amazonaws.com",
            });
        }

        try json.objectField("dynamodb");
        try json.beginObject();
        try writeField(&json, "ApproximateCreationDateTime", record.created_s);
        inline for (.{
            .{ "Keys", record.keys },
            .{ "NewImage", record.new_image },
            .{ "OldImage", record.old_image },
        }) |image| {
            const name, const attributes = image;
            if (attributes.len > 0) {
                try json.objectField(name);
                try writeAttributes(&json, attributes);
            }
        }
        try writeField(&json, "SequenceNumber", record.sequence_number);
        try writeField(&json, "SizeBytes", record.size);
        try json.endObject();

        try writeField(&json, "eventSourceARN", record.stream_arn);
        try json.endObject();
    }
    try endRecords(&json);
    return out.written();
}

fn writeAttributes(
    json: *std.json.Stringify,
    attributes: []const dynamodb.Attribute,
) std.Io.Writer.Error!void {
    try json.beginObject();
    for (attributes) |attribute| {
        try json.objectField(attribute.name);
        try writeValue(json, attribute.value);
    }
    try json.endObject();
}

fn writeValue(json: *std.json.Stringify, value: dynamodb.Value) std.Io.Writer.Error!void {
    try json.beginObject();
    switch (value) {
        .string => |s| try writeField(json, "S", s),
        .number => |s| try writeField(json, "N", s),
        .boolean => |b| try writeField(json, "BOOL", b),
        .null => try writeField(json, "NULL", true),
        .string_set => |set| try writeField(json, "SS", set),
        .number_set => |set| try writeField(json, "NS", set),
        .binary => |s| {
            try json.objectField("B");
            try json.print("\"{b64}\"", .{s});
        },
        .binary_set => |set| {
            try json.objectField("BS");
            try json.beginArray();
            for (set) |s| try json.print("\"{b64}\"", .{s});
            try json.endArray();
        },
        .list => |list| {
            try json.objectField("L");
            try json.beginArray();
            for (list) |item| try writeValue(json, item);
            try json.endArray();
        },
        .map => |map| {
            try json.objectField("M");
            try writeAttributes(json, map);
        },
    }
    try json.endObject();
}

test dynamodbEvent {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const records: []const dynamodb.Record = &.{
        .{
            .id = "1",
            .change = .insert,
            .keys = &.{.{ .name = "pk", .value = .{ .string = "a" } }},
            .new_image = &.{
                .{ .name = "pk", .value = .{ .string = "a" } },
                .{ .name = "n", .value = .{ .number = "12.5" } },
                .{ .name = "b", .value = .{ .binary = "\x00\xff" } },
                .{ .name = "yes", .value = .{ .boolean = true } },
                .{ .name = "nil", .value = .null },
                .{ .name = "ss", .value = .{ .string_set = &.{ "x", "y" } } },
                .{ .name = "ns", .value = .{ .number_set = &.{ "1", "2" } } },
                .{ .name = "bs", .value = .{ .binary_set = &.{ "\x00", "\x01" } } },
                .{ .name = "l", .value = .{ .list = &.{ .{ .string = "" }, .null } } },
                .{ .name = "m", .value = .{ .map = &.{.{
                    .name = "deep",
                    .value = .{ .boolean = false },
                }} } },
            },
            .sequence_number = "100",
            .created_s = 1798135984,
            .size = 95,
        },
        .{ .id = "2", .change = .remove, .is_expired = true, .sequence_number = "101" },
    };
    const event = try dynamodbEvent(arena.allocator(), records);
    try testing.expectEqualDeep(
        dynamodb.Event{ .records = records },
        try dynamodb.parseEvent(arena.allocator(), event),
    );
}

/// The payload that EventBridge sends for an event, or for the run of a schedule.
/// The `detail` must be valid JSON.
pub fn eventBridgeEvent(arena: Allocator, event: event_bridge.Event) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    try writeField(&json, "version", "0");
    try writeField(&json, "id", event.id);
    try writeField(&json, "detail-type", event.detail_type);
    try writeField(&json, "source", event.source);
    try writeField(&json, "account", event.account_id);
    try writeField(&json, "time", event.time);
    try writeField(&json, "region", event.region);
    try writeField(&json, "resources", event.resources);
    try json.objectField("detail");
    try json.print("{s}", .{event.detail});
    try json.endObject();
    return out.written();
}

test eventBridgeEvent {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const event: event_bridge.Event = .{
        .id = "1",
        .source = "aws.scheduler",
        .detail_type = "Scheduled Event",
        .detail = "{\"job\":\"cleanup\"}",
        .time = "2026-12-24T18:10:11Z",
        .resources = &.{"arn:aws:scheduler:us-east-2:123456789012:schedule/default/nightly"},
    };
    const payload = try eventBridgeEvent(arena.allocator(), event);
    try testing.expectEqualDeep(event, try event_bridge.parseEvent(arena.allocator(), payload));
}

fn beginRecords(json: *std.json.Stringify) !void {
    try json.beginObject();
    try json.objectField("Records");
    try json.beginArray();
}

fn endRecords(json: *std.json.Stringify) !void {
    try json.endArray();
    try json.endObject();
}

/// Leaves out the field when the value is `null`.
fn writeField(json: *std.json.Stringify, name: []const u8, value: anytype) !void {
    if (@typeInfo(@TypeOf(value)) == .optional and value == null) return;
    try json.objectField(name);
    try json.write(value);
}

fn writeNumberText(json: *std.json.Stringify, name: []const u8, value: anytype) !void {
    try json.objectField(name);
    try json.print("\"{d}\"", .{value});
}

fn writeKeyValues(json: *std.json.Stringify, list: []const KeyVal) !void {
    try json.beginObject();
    for (list) |item| try writeField(json, item.key, item.value);
    try json.endObject();
}
