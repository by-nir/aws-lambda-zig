const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const Scanner = std.json.Scanner;

/// The AWS service that an event comes from.
///
/// It lets one function serve events of different kinds:
///
/// ```zig
/// fn handler(ctx: lambda.Context, event: []const u8) ![]const u8 {
///     switch (lambda.EventSource.detect(event)) {
///         .url => return respond(ctx, try lambda.url.parseRequest(ctx.arena, event)),
///         .sqs => return consume(ctx, try lambda.sqs.parseEvent(ctx.arena, event)),
///         .event_bridge => return run(ctx, try lambda.event_bridge.parseEvent(ctx.arena, event)),
///         else => return error.UnexpectedEvent,
///     }
/// }
/// ```
///
/// Later versions may add more sources, so a `switch` should have an `else`.
pub const EventSource = enum {
    /// A Lambda function URL, see `url.parseRequest`.
    url,
    /// An Amazon SQS queue, see `sqs.parseEvent`.
    sqs,
    /// An Amazon S3 bucket, see `s3.parseEvent`.
    s3,
    /// The stream of an Amazon DynamoDB table, see `dynamodb.parseEvent`.
    dynamodb,
    /// Amazon EventBridge: a schedule, or an event bus.
    /// See `event_bridge.parseEvent`.
    event_bridge,
    /// Any other service, or a direct invocation with a payload of its own.
    unknown,

    /// Looks at the start of the payload, without parsing all of it.
    ///
    /// AWS builds the fields that decide the result. A client of a function URL
    /// can’t change them, but whoever may invoke the function directly can.
    pub fn detect(event: []const u8) EventSource {
        // The scanner needs one bit for each level of nesting.
        var buffer: [1024]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
        var scanner = Scanner.initCompleteInput(fixed.allocator(), event);
        return scan(&scanner) catch .unknown;
    }

    fn scan(scanner: *Scanner) !EventSource {
        if (try scanner.next() != .object_begin) return .unknown;
        while (try nextKey(scanner)) |key| {
            if (mem.eql(u8, "rawPath", key)) return .url;
            if (mem.eql(u8, "detail-type", key)) return .event_bridge;
            if (mem.eql(u8, "Records", key)) return scanRecords(scanner);
            try scanner.skipValue();
        }
        return .unknown;
    }

    fn scanRecords(scanner: *Scanner) !EventSource {
        // All records of an event come from the same source.
        if (try scanner.next() != .array_begin) return .unknown;
        if (try scanner.next() != .object_begin) return .unknown;
        while (try nextKey(scanner)) |key| {
            if (!mem.eql(u8, "eventSource", key)) {
                try scanner.skipValue();
                continue;
            }

            const name = try nextPlain(scanner) orelse return .unknown;
            if (mem.eql(u8, "aws:sqs", name)) return .sqs;
            if (mem.eql(u8, "aws:s3", name)) return .s3;
            if (mem.eql(u8, "aws:dynamodb", name)) return .dynamodb;
            return .unknown;
        }
        return .unknown;
    }

    /// The next key, or `null` at the end of the object.
    fn nextKey(scanner: *Scanner) !?[]const u8 {
        if (try scanner.peekNextTokenType() == .object_end) return null;
        // No key of interest has escapes, so an empty one stands for the others.
        return try nextPlain(scanner) orelse "";
    }

    /// The next string, or `null` when it is something else or has escapes.
    fn nextPlain(scanner: *Scanner) !?[]const u8 {
        var is_plain = true;
        while (true) switch (try scanner.next()) {
            .string => |text| return if (is_plain) text else null,
            .partial_string,
            .partial_string_escaped_1,
            .partial_string_escaped_2,
            .partial_string_escaped_3,
            .partial_string_escaped_4,
            => is_plain = false,
            else => return null,
        };
    }
};

test EventSource {
    const cases = [_]struct { EventSource, []const u8 }{
        .{
            .url,
            \\{"version":"2.0","routeKey":"$default","rawPath":"/","headers":{}}
        },
        .{
            .sqs,
            \\{"Records":[{"messageId":"1","body":"{\"eventSource\":\"aws:s3\"}","attributes":{"eventSource":"aws:s3"},"eventSource":"aws:sqs"}]}
        },
        .{
            .s3,
            \\{"Records":[{"eventVersion":"2.7","eventSource":"aws:s3"}]}
        },
        .{
            .dynamodb,
            \\{"Records":[{"eventID":"1","eventSource":"aws:dynamodb"}]}
        },
        .{
            .event_bridge,
            \\{"version":"0","id":"1","detail-type":"Scheduled Event","source":"aws.scheduler"}
        },
        // The keys have to be at the top.
        .{
            .unknown,
            \\{"nested":{"rawPath":"/"},"k\"ey":["detail-type"]}
        },
        .{
            .unknown,
            \\{"Records":[{"EventSource":"aws:sns"}]}
        },
        .{
            .unknown,
            \\{"Records":[{"eventSource":"aws:kinesis"}]}
        },
        .{
            .unknown,
            \\{"Records":[]}
        },
        .{
            .unknown,
            \\{"Records":null}
        },
        .{ .unknown, "{}" },
        .{ .unknown, "[]" },
        .{ .unknown, "null" },
        .{ .unknown, "\"rawPath\"" },
        .{ .unknown, "{\"rawPa" },
        .{ .unknown, "" },
        // Deeper than the memory of the scanner.
        .{ .unknown, "{\"deep\":" ++ @as([20_000]u8, @splat('[')) },
    };

    for (cases) |case| {
        const source, const event = case;
        try testing.expectEqual(source, EventSource.detect(event));
    }
}
