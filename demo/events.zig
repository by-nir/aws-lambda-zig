//! Processes the events of several AWS services in one function.
//!
//! 👉 Connect the function to one or more of these:
//! - An SQS queue, with an event source mapping that has the
//!   `ReportBatchItemFailures` response type.
//! - A DynamoDB stream, with the same setting.
//! - An S3 bucket, with an event notification.
//! - A schedule of EventBridge Scheduler, or a rule of EventBridge.
const std = @import("std");
const lambda = @import("aws-lambda");

/// A release build only logs errors, unless we ask for more.
pub const std_options: std.Options = .{ .log_level = .info };

pub fn main(init: std.process.Init) void {
    lambda.handle(init, handler, .{
        .on_shutdown = closeConnections,
    });
}

fn handler(ctx: lambda.Context, payload: []const u8) ![]const u8 {
    switch (lambda.EventSource.detect(payload)) {
        .sqs => {
            // Only the messages that fail come back to the queue.
            const event = try lambda.sqs.parseEvent(ctx.arena, payload);
            return lambda.sqs.processEvent(ctx, event, {}, processMessage);
        },
        .dynamodb => {
            // The stream continues from the first change that fails.
            const event = try lambda.dynamodb.parseEvent(ctx.arena, payload);
            return lambda.dynamodb.processEvent(ctx, event, {}, processChange);
        },
        .s3 => {
            const event = try lambda.s3.parseEvent(ctx.arena, payload);
            for (event.records) |record| processObject(record);
            return "";
        },
        .event_bridge => {
            const event = try lambda.event_bridge.parseEvent(ctx.arena, payload);
            try processJob(ctx, event);
            return "";
        },
        else => return error.UnexpectedEvent,
    }
}

const log = lambda.log.info;

fn processMessage(_: lambda.Context, _: void, message: lambda.sqs.Message) !void {
    log("Message {s}, delivery {d}: {s}", .{ message.id, message.receive_count, message.body });

    // Send this text to see how SQS delivers the message again.
    if (std.mem.eql(u8, message.body, "fail")) return error.UnwantedMessage;
}

fn processChange(_: lambda.Context, _: void, record: lambda.dynamodb.Record) !void {
    log("Change {s}: {t} an item with {d} attributes", .{
        record.sequence_number,
        record.change,
        @max(record.new_image.len, record.old_image.len),
    });

    // Add an attribute of this name to see how Lambda sends the change again.
    if (lambda.dynamodb.find(record.new_image, "fail") != null) return error.UnwantedItem;
}

fn processObject(record: lambda.s3.Record) void {
    log("{s} in the bucket {s}: {s}", .{ record.name, record.bucket.name, record.object.key });
}

/// The input of a schedule decides what the function does. See the section
/// “EventBridge & Schedules” in the README.
fn processJob(ctx: lambda.Context, event: lambda.event_bridge.Event) !void {
    if (!event.isSchedule()) {
        return log("{s} from {s}: {s}", .{ event.detail_type, event.source, event.detail });
    }

    const Input = struct { job: enum { none, cleanup } = .none };
    const input = try event.parseDetail(Input, ctx.arena);
    switch (input.job) {
        .cleanup => log("Cleaning up, planned for {s}", .{event.time}),
        .none => log("The schedule {s} has no job", .{event.resources[0]}),
    }
}

/// Lambda removes an instance that has nothing to do for some minutes.
fn closeConnections(_: lambda.Context) void {
    log("Goodbye", .{});
}

test "reports the messages that failed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();

    const event = try lambda.testing.sqsEvent(arena.allocator(), &.{
        .{ .id = "1", .body = "hello" },
        .{ .id = "2", .body = "fail" },
    });
    const result =
        try lambda.testing.invoke(std.testing.allocator, lambda.handle, handler, event, .{});
    defer result.deinit();

    try std.testing.expectEqualStrings(
        \\{"batchItemFailures":[{"itemIdentifier":"2"}]}
    , try result.expectSuccess());
}
