//! Messages of an Amazon SQS queue that triggers the function.
const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const Allocator = mem.Allocator;
const Scanner = std.json.Scanner;
const json = @import("../utils/json.zig");
const log = @import("../utils/log.zig").runtime;
const batch = @import("batch.zig");
const Context = @import("../runtime/context.zig").Context;

// https://docs.aws.amazon.com/lambda/latest/dg/with-sqs.html
// https://docs.aws.amazon.com/lambda/latest/dg/services-sqs-errorhandling.html

/// Encodes a response that reports the messages that failed, by their
/// `Message.id`. SQS delivers only these messages again.
///
/// Requires the `ReportBatchItemFailures` response type in the event source
/// mapping of the queue. Without it, Lambda ignores the response and deletes
/// **all** messages of the batch.
pub const encodeResponse = batch.encodeResponse;

pub const Event = struct {
    /// The batch of messages. Its size is set in the event source mapping.
    records: []const Message = &.{},
};

/// Parses the payload of an event.
///
/// The result may point into `event`. Everything else is allocated with the
/// arena, for example `ctx.arena`.
pub fn parseEvent(arena: Allocator, event: []const u8) !Event {
    var scanner = Scanner.initCompleteInput(arena, event);
    defer scanner.deinit();

    var records: std.ArrayList(Message) = .empty;
    var it = try json.ObjectIterator.init(arena, &scanner);
    while (try it.next()) |key| {
        if (mem.eql(u8, "Records", key)) {
            var items = try json.ArrayIterator.begin(&scanner);
            while (try items.next()) {
                try records.append(arena, try Message.next(arena, &scanner));
            }
        } else {
            try scanner.skipValue();
        }
    }

    try json.nextExpect(&scanner, .end_of_document);
    return .{ .records = records.items };
}

/// Calls `processFn` for each message, and returns the response that reports the
/// messages for which it returned an error. The runtime logs these errors.
///
/// After a failure in a FIFO queue, the rest of the batch is reported without
/// being processed. Otherwise, a message could overtake the one that failed.
///
/// `state` is passed on to `processFn`. Use `{}` when there is none.
///
/// ```zig
/// fn handler(ctx: lambda.Context, payload: []const u8) ![]const u8 {
///     const event = try lambda.sqs.parseEvent(ctx.arena, payload);
///     return lambda.sqs.processEvent(ctx, event, {}, sendEmail);
/// }
///
/// fn sendEmail(ctx: lambda.Context, _: void, message: lambda.sqs.Message) !void {
///     // ...
/// }
/// ```
///
/// Requires the same setting of the event source mapping as `encodeResponse`.
pub fn processEvent(
    ctx: Context,
    event: Event,
    state: anytype,
    comptime processFn: fn (Context, @TypeOf(state), Message) anyerror!void,
) ![]const u8 {
    var failed_ids: std.ArrayList([]const u8) = .empty;
    for (event.records, 0..) |message, i| {
        processFn(ctx, state, message) catch |err| {
            log.err("Processing the message `{s}` failed: {t}", .{ message.id, err });
            if (message.isFifo()) {
                for (event.records[i..]) |rest| try failed_ids.append(ctx.arena, rest.id);
                break;
            }
            try failed_ids.append(ctx.arena, message.id);
        };
    }
    return encodeResponse(ctx.arena, failed_ids.items);
}

pub const Message = struct {
    /// The ID that SQS gave the message.
    id: []const u8 = "",

    /// The content of the message.
    body: []const u8 = "",

    /// The metadata that the sender added to the message.
    attributes: []const Attribute = &.{},

    /// How often SQS delivered the message, including this time.
    receive_count: u32 = 0,

    /// When the message was sent, in milliseconds since the _Unix epoch_.
    sent_ms: i64 = 0,

    /// When the message was first delivered, in milliseconds since the _Unix
    /// epoch_.
    first_received_ms: i64 = 0,

    /// The IAM identity or the AWS service that sent the message.
    sender_id: []const u8 = "",

    /// The group of the message. Always present in a FIFO queue.
    group_id: ?[]const u8 = null,

    /// The token that prevents duplicates. Only present in a FIFO queue.
    deduplication_id: ?[]const u8 = null,

    /// The position in its group. Only present in a FIFO queue.
    sequence_number: ?[]const u8 = null,

    /// The X-Ray trace of the sender.
    xray_trace: ?[]const u8 = null,

    /// The queue that this message failed in, when it was moved back from a
    /// dead-letter queue.
    dead_letter_source_arn: ?[]const u8 = null,

    /// The handle of this delivery, for calls to SQS. Lambda deletes the
    /// messages by itself.
    receipt_handle: []const u8 = "",

    /// The MD5 digest of the body.
    body_md5: []const u8 = "",

    /// The queue.
    queue_arn: []const u8 = "",

    /// The AWS region of the queue.
    region: []const u8 = "",

    /// Whether the message comes from a FIFO queue.
    pub fn isFifo(self: Message) bool {
        return mem.endsWith(u8, self.queue_arn, ".fifo");
    }

    /// The metadata of this name that the sender added.
    pub fn attribute(self: Message, name: []const u8) ?Attribute.Value {
        for (self.attributes) |item| {
            if (mem.eql(u8, item.name, name)) return item.value;
        }
        return null;
    }

    fn next(arena: Allocator, scanner: *Scanner) !Message {
        var message: Message = .{};

        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "messageId", key)) {
                message.id = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "receiptHandle", key)) {
                message.receipt_handle = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "body", key)) {
                message.body = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "attributes", key)) {
                try message.nextSystemAttributes(arena, scanner);
            } else if (mem.eql(u8, "messageAttributes", key)) {
                message.attributes = try nextAttributes(arena, scanner);
            } else if (mem.eql(u8, "md5OfBody", key)) {
                message.body_md5 = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "eventSource", key)) {
                try json.nextStringEqualErr(scanner, "aws:sqs", error.UnexpectedEventSource);
            } else if (mem.eql(u8, "eventSourceARN", key)) {
                message.queue_arn = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "awsRegion", key)) {
                message.region = try json.nextText(arena, scanner) orelse "";
            } else {
                try scanner.skipValue();
            }
        }

        return message;
    }

    fn nextSystemAttributes(self: *Message, arena: Allocator, scanner: *Scanner) !void {
        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "ApproximateReceiveCount", key)) {
                self.receive_count = try json.nextNumberText(arena, scanner, u32);
            } else if (mem.eql(u8, "SentTimestamp", key)) {
                self.sent_ms = try json.nextNumberText(arena, scanner, i64);
            } else if (mem.eql(u8, "ApproximateFirstReceiveTimestamp", key)) {
                self.first_received_ms = try json.nextNumberText(arena, scanner, i64);
            } else if (mem.eql(u8, "SenderId", key)) {
                self.sender_id = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "MessageGroupId", key)) {
                self.group_id = try json.nextText(arena, scanner);
            } else if (mem.eql(u8, "MessageDeduplicationId", key)) {
                self.deduplication_id = try json.nextText(arena, scanner);
            } else if (mem.eql(u8, "SequenceNumber", key)) {
                self.sequence_number = try json.nextText(arena, scanner);
            } else if (mem.eql(u8, "AWSTraceHeader", key)) {
                self.xray_trace = try json.nextText(arena, scanner);
            } else if (mem.eql(u8, "DeadLetterQueueSourceArn", key)) {
                self.dead_letter_source_arn = try json.nextText(arena, scanner);
            } else {
                try scanner.skipValue();
            }
        }
    }

    fn nextAttributes(arena: Allocator, scanner: *Scanner) ![]const Attribute {
        var attributes: std.ArrayList(Attribute) = .empty;
        var it = try json.ObjectIterator.init(arena, scanner);
        // The name outlives the iteration, so it needs its own memory.
        while (try it.nextAlloc()) |name| {
            try attributes.append(arena, try Attribute.next(arena, scanner, name));
        }
        return attributes.items;
    }
};

pub const Attribute = struct {
    name: []const u8,

    /// `String`, `Number`, or `Binary`. The sender may add a label of its own,
    /// for example `Number.float`.
    data_type: []const u8 = "",

    value: Value = .{ .string = "" },

    pub const Value = union(enum) {
        /// The text of a string or of a number.
        string: []const u8,
        /// The decoded bytes of a binary value.
        binary: []const u8,
    };

    fn next(arena: Allocator, scanner: *Scanner, name: []const u8) !Attribute {
        var attribute: Attribute = .{ .name = name };

        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "dataType", key)) {
                attribute.data_type = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "stringValue", key)) {
                const text = try json.nextText(arena, scanner) orelse continue;
                attribute.value = .{ .string = text };
            } else if (mem.eql(u8, "binaryValue", key)) {
                if (try scanner.peekNextTokenType() == .null) {
                    try scanner.skipValue();
                    continue;
                }
                attribute.value = .{ .binary = try json.nextBase64(arena, scanner) };
            } else {
                try scanner.skipValue();
            }
        }

        return attribute;
    }
};

test parseEvent {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Sent by AWS, with other IDs.
    const event = try parseEvent(arena.allocator(),
        \\{
        \\  "Records": [
        \\    {
        \\      "messageId": "0d158886-4bb6-4b39-8ef8-95f72591dc7f",
        \\      "receiptHandle": "AQEBg+qnN1bi6tbw9Gm6478s9To70wWYdOX7",
        \\      "body": "{\"text\":\"hello \\u05e9\\u05dc\\u05d5\\u05dd \\\"quoted\\\"\"}",
        \\      "attributes": {
        \\        "ApproximateReceiveCount": "1",
        \\        "SentTimestamp": "1798135984728",
        \\        "SenderId": "AIDACKCEVSQ6C2EXAMPLE",
        \\        "ApproximateFirstReceiveTimestamp": "1798135984738"
        \\      },
        \\      "messageAttributes": {
        \\        "Kind": {
        \\          "stringValue": "greeting",
        \\          "stringListValues": [],
        \\          "binaryListValues": [],
        \\          "dataType": "String"
        \\        },
        \\        "Raw": {
        \\          "binaryValue": "AAEC/w==",
        \\          "stringListValues": [],
        \\          "binaryListValues": [],
        \\          "dataType": "Binary"
        \\        },
        \\        "Count": {
        \\          "stringValue": "42",
        \\          "stringListValues": [],
        \\          "binaryListValues": [],
        \\          "dataType": "Number.int"
        \\        }
        \\      },
        \\      "md5OfBody": "c0a6beff84c274cfd23d0856732b359b",
        \\      "md5OfMessageAttributes": "6922335559569fc18619ea83849b8410",
        \\      "eventSource": "aws:sqs",
        \\      "eventSourceARN": "arn:aws:sqs:us-east-2:123456789012:my-queue",
        \\      "awsRegion": "us-east-2"
        \\    }
        \\  ]
        \\}
    );

    try testing.expectEqualDeep(Event{ .records = &.{.{
        .id = "0d158886-4bb6-4b39-8ef8-95f72591dc7f",
        .body = "{\"text\":\"hello \\u05e9\\u05dc\\u05d5\\u05dd \\\"quoted\\\"\"}",
        .attributes = &.{
            .{ .name = "Kind", .data_type = "String", .value = .{ .string = "greeting" } },
            .{ .name = "Raw", .data_type = "Binary", .value = .{ .binary = "\x00\x01\x02\xff" } },
            .{ .name = "Count", .data_type = "Number.int", .value = .{ .string = "42" } },
        },
        .receive_count = 1,
        .sent_ms = 1798135984728,
        .first_received_ms = 1798135984738,
        .sender_id = "AIDACKCEVSQ6C2EXAMPLE",
        .receipt_handle = "AQEBg+qnN1bi6tbw9Gm6478s9To70wWYdOX7",
        .body_md5 = "c0a6beff84c274cfd23d0856732b359b",
        .queue_arn = "arn:aws:sqs:us-east-2:123456789012:my-queue",
        .region = "us-east-2",
    }} }, event);

    const message = event.records[0];
    try testing.expect(!message.isFifo());
    try testing.expectEqualStrings("42", message.attribute("Count").?.string);
    try testing.expectEqual(null, message.attribute("count"));
}

test "parseEvent: a message of a FIFO queue" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Sent by AWS, with other IDs.
    const event = try parseEvent(arena.allocator(),
        \\{
        \\  "Records": [
        \\    {
        \\      "messageId": "4a756c3f-5369-4953-ae8c-320fa09f7848",
        \\      "receiptHandle": "AQEB+AAa3j6aoaSa4upzZuoj8fhlqpgXZQsnv",
        \\      "body": "one",
        \\      "attributes": {
        \\        "ApproximateReceiveCount": "3",
        \\        "SentTimestamp": "1798135984860",
        \\        "SequenceNumber": "18907066885833711616",
        \\        "MessageGroupId": "g1",
        \\        "SenderId": "AIDACKCEVSQ6C2EXAMPLE",
        \\        "MessageDeduplicationId": "7692c3ad3540bb803c020b3aee66cd88",
        \\        "ApproximateFirstReceiveTimestamp": "1798135984860"
        \\      },
        \\      "messageAttributes": {},
        \\      "md5OfBody": "f97c5d29941bfb1b2fdab0874906ab82",
        \\      "eventSource": "aws:sqs",
        \\      "eventSourceARN": "arn:aws:sqs:us-east-2:123456789012:my-queue.fifo",
        \\      "awsRegion": "us-east-2"
        \\    }
        \\  ]
        \\}
    );

    const message = event.records[0];
    try testing.expect(message.isFifo());
    try testing.expectEqual(3, message.receive_count);
    try testing.expectEqualStrings("g1", message.group_id.?);
    try testing.expectEqualStrings("18907066885833711616", message.sequence_number.?);
    try testing.expectEqualStrings("7692c3ad3540bb803c020b3aee66cd88", message.deduplication_id.?);
}

test "parseEvent: rejects the events of other services" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    try testing.expectError(error.UnexpectedEventSource, parseEvent(arena.allocator(),
        \\{"Records":[{"eventSource":"aws:s3"}]}
    ));
}

test processEvent {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ctx: Context = .{
        .io = undefined,
        .gpa = testing.allocator,
        .arena = arena.allocator(),
        ._ = undefined,
    };

    const Worker = struct {
        processed: usize = 0,

        fn process(_: Context, self: *@This(), message: Message) !void {
            self.processed += 1;
            if (mem.eql(u8, message.body, "bad")) return error.BadMessage;
        }
    };

    const standard: Event = .{ .records = &.{
        .{ .id = "1", .body = "good" },
        .{ .id = "2", .body = "bad" },
        .{ .id = "3", .body = "good" },
    } };
    var worker: Worker = .{};
    try testing.expectEqualStrings(
        \\{"batchItemFailures":[{"itemIdentifier":"2"}]}
    , try processEvent(ctx, standard, &worker, Worker.process));
    try testing.expectEqual(3, worker.processed);

    // In a FIFO queue, the messages after the failed one have to wait for it.
    const fifo: Event = .{ .records = &.{
        .{ .id = "1", .body = "good", .queue_arn = "arn:aws:sqs:us-east-2:1:q.fifo" },
        .{ .id = "2", .body = "bad", .queue_arn = "arn:aws:sqs:us-east-2:1:q.fifo" },
        .{ .id = "3", .body = "good", .queue_arn = "arn:aws:sqs:us-east-2:1:q.fifo" },
    } };
    worker = .{};
    try testing.expectEqualStrings(
        \\{"batchItemFailures":[{"itemIdentifier":"2"},{"itemIdentifier":"3"}]}
    , try processEvent(ctx, fifo, &worker, Worker.process));
    try testing.expectEqual(2, worker.processed);
}
