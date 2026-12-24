//! Changes of the items in an Amazon DynamoDB table, from its stream.
const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const Allocator = mem.Allocator;
const Scanner = std.json.Scanner;
const json = @import("../utils/json.zig");
const log = @import("../utils/log.zig").runtime;
const batch = @import("batch.zig");
const Context = @import("../runtime/context.zig").Context;

// https://docs.aws.amazon.com/lambda/latest/dg/with-ddb.html
// https://docs.aws.amazon.com/lambda/latest/dg/services-ddb-batchfailurereporting.html
// https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_streams_Record.html

/// DynamoDB allows 32 levels. The margin keeps the parser from being the limit.
const MAX_DEPTH = 64;

/// Encodes a response that reports a change that failed, by its
/// `Record.sequence_number`. Lambda delivers this change and **all later ones**
/// again.
///
/// Requires the `ReportBatchItemFailures` response type in the event source
/// mapping of the stream. Without it, Lambda ignores the response and moves on.
pub const encodeResponse = batch.encodeResponse;

pub const Event = struct {
    /// The batch of changes, in the order they happened. Its size is set in the
    /// event source mapping.
    records: []const Record = &.{},
};

/// Parses the payload of an event.
///
/// The result may point into `event`. Everything else is allocated with the
/// arena, for example `ctx.arena`.
pub fn parseEvent(arena: Allocator, event: []const u8) !Event {
    var scanner = Scanner.initCompleteInput(arena, event);
    defer scanner.deinit();

    var records: std.ArrayList(Record) = .empty;
    var it = try json.ObjectIterator.init(arena, &scanner);
    while (try it.next()) |key| {
        if (mem.eql(u8, "Records", key)) {
            var items = try json.ArrayIterator.begin(&scanner);
            while (try items.next()) {
                try records.append(arena, try Record.next(arena, &scanner));
            }
        } else {
            try scanner.skipValue();
        }
    }

    try json.nextExpect(&scanner, .end_of_document);
    return .{ .records = records.items };
}

/// Calls `processFn` for each change until one returns an error, and returns the
/// response that reports it. The runtime logs the error.
///
/// `state` is passed on to `processFn`. Use `{}` when there is none.
///
/// Requires the same setting of the event source mapping as `encodeResponse`. If
/// the mapping limits the retries, also turn on `BisectBatchOnFunctionError`.
/// Otherwise, Lambda drops the later changes of the batch with the failed one.
pub fn processEvent(
    ctx: Context,
    event: Event,
    state: anytype,
    comptime processFn: fn (Context, @TypeOf(state), Record) anyerror!void,
) ![]const u8 {
    for (event.records) |record| {
        processFn(ctx, state, record) catch |err| {
            log.err("Processing the change `{s}` failed: {t}", .{ record.sequence_number, err });
            return encodeResponse(ctx.arena, &.{record.sequence_number});
        };
    }
    return encodeResponse(ctx.arena, &.{});
}

pub const Change = enum {
    insert,
    modify,
    remove,
};

pub const Record = struct {
    /// The unique ID of the change.
    id: []const u8 = "",

    /// What happened to the item.
    change: Change = .modify,

    /// The primary key of the item.
    keys: []const Attribute = &.{},

    /// The item after the change. Empty when the item was removed, or when the
    /// stream does not include it.
    new_image: []const Attribute = &.{},

    /// The item before the change. Empty when the item was inserted, or when the
    /// stream does not include it.
    old_image: []const Attribute = &.{},

    /// The position of the change in the stream.
    sequence_number: []const u8 = "",

    /// When the change happened, in seconds since the _Unix epoch_.
    created_s: i64 = 0,

    /// The size of the keys and images in bytes.
    size: u64 = 0,

    /// Whether DynamoDB removed the item because its time to live was over.
    is_expired: bool = false,

    /// The stream of the table. The ARN includes the name of the table.
    stream_arn: []const u8 = "",

    /// The AWS region of the table.
    region: []const u8 = "",

    fn next(arena: Allocator, scanner: *Scanner) !Record {
        var record: Record = .{};

        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "eventID", key)) {
                record.id = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "eventName", key)) {
                record.change = try nextChange(arena, scanner);
            } else if (mem.eql(u8, "eventSource", key)) {
                try json.nextStringEqualErr(scanner, "aws:dynamodb", error.UnexpectedEventSource);
            } else if (mem.eql(u8, "eventSourceARN", key)) {
                record.stream_arn = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "awsRegion", key)) {
                record.region = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "userIdentity", key)) {
                record.is_expired = try nextIsExpired(arena, scanner);
            } else if (mem.eql(u8, "dynamodb", key)) {
                try record.nextStreamRecord(arena, scanner);
            } else {
                try scanner.skipValue();
            }
        }

        return record;
    }

    fn nextChange(arena: Allocator, scanner: *Scanner) !Change {
        const name = try json.nextText(arena, scanner) orelse "";
        if (mem.eql(u8, "INSERT", name)) return .insert;
        if (mem.eql(u8, "MODIFY", name)) return .modify;
        if (mem.eql(u8, "REMOVE", name)) return .remove;
        return json.inputError();
    }

    /// DynamoDB signs the removal of an expired item with its own identity.
    fn nextIsExpired(arena: Allocator, scanner: *Scanner) !bool {
        if (try scanner.peekNextTokenType() == .null) {
            try scanner.skipValue();
            return false;
        }

        var is_expired = false;
        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "principalId", key)) {
                const principal = try json.nextText(arena, scanner) orelse "";
                is_expired = mem.eql(u8, "dynamodb.amazonaws.com", principal);
            } else {
                try scanner.skipValue();
            }
        }
        return is_expired;
    }

    fn nextStreamRecord(self: *Record, arena: Allocator, scanner: *Scanner) !void {
        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "Keys", key)) {
                self.keys = try Value.nextMap(arena, scanner, 0);
            } else if (mem.eql(u8, "NewImage", key)) {
                self.new_image = try Value.nextMap(arena, scanner, 0);
            } else if (mem.eql(u8, "OldImage", key)) {
                self.old_image = try Value.nextMap(arena, scanner, 0);
            } else if (mem.eql(u8, "SequenceNumber", key)) {
                self.sequence_number = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "ApproximateCreationDateTime", key)) {
                self.created_s = try nextSeconds(scanner);
            } else if (mem.eql(u8, "SizeBytes", key)) {
                self.size = try json.nextNumber(scanner, u64);
            } else {
                try scanner.skipValue();
            }
        }
    }

    /// Lambda may write the time with an exponent, for example `1.7e9`.
    fn nextSeconds(scanner: *Scanner) !i64 {
        const seconds = try json.nextNumber(scanner, f64);
        // Also false when it is not a number.
        if (!(@abs(seconds) < 1e15)) return json.inputError();
        return @trunc(seconds);
    }
};

/// A named value of an item, or of a map inside of it.
pub const Attribute = struct {
    name: []const u8,
    value: Value,
};

/// The attribute of this name, or `null` when there is none.
///
/// ```zig
/// const title = lambda.dynamodb.find(record.new_image, "title") orelse return;
/// ```
pub fn find(attributes: []const Attribute, name: []const u8) ?Value {
    for (attributes) |attribute| {
        if (mem.eql(u8, attribute.name, name)) return attribute.value;
    }
    return null;
}

pub const Value = union(enum) {
    string: []const u8,
    /// The digits, because a number in DynamoDB can be more precise than any
    /// type in Zig. See `std.fmt.parseInt` and `std.fmt.parseFloat`.
    number: []const u8,
    /// The decoded bytes.
    binary: []const u8,
    boolean: bool,
    null,
    list: []const Value,
    map: []const Attribute,
    string_set: []const []const u8,
    number_set: []const []const u8,
    binary_set: []const []const u8,

    fn next(arena: Allocator, scanner: *Scanner, depth: usize) !Value {
        if (depth > MAX_DEPTH) return json.inputError();

        const typed = try json.Union.begin(scanner);
        const value: Value = if (mem.eql(u8, "S", typed.key))
            .{ .string = try json.nextText(arena, scanner) orelse return json.inputError() }
        else if (mem.eql(u8, "N", typed.key))
            .{ .number = try json.nextText(arena, scanner) orelse return json.inputError() }
        else if (mem.eql(u8, "B", typed.key))
            .{ .binary = try json.nextBase64(arena, scanner) }
        else if (mem.eql(u8, "BOOL", typed.key))
            .{ .boolean = try json.nextBool(scanner) }
        else if (mem.eql(u8, "NULL", typed.key)) blk: {
            _ = try json.nextBool(scanner);
            break :blk .null;
        } else if (mem.eql(u8, "L", typed.key))
            .{ .list = try nextList(arena, scanner, depth + 1) }
        else if (mem.eql(u8, "M", typed.key))
            .{ .map = try nextMap(arena, scanner, depth + 1) }
        else if (mem.eql(u8, "SS", typed.key))
            .{ .string_set = try nextSet(arena, scanner, false) }
        else if (mem.eql(u8, "NS", typed.key))
            .{ .number_set = try nextSet(arena, scanner, false) }
        else if (mem.eql(u8, "BS", typed.key))
            .{ .binary_set = try nextSet(arena, scanner, true) }
        else
            return json.inputError();

        try typed.end();
        return value;
    }

    fn nextList(arena: Allocator, scanner: *Scanner, depth: usize) anyerror![]const Value {
        var list: std.ArrayList(Value) = .empty;
        var it = try json.ArrayIterator.begin(scanner);
        while (try it.next()) {
            try list.append(arena, try Value.next(arena, scanner, depth));
        }
        return list.items;
    }

    fn nextMap(arena: Allocator, scanner: *Scanner, depth: usize) anyerror![]const Attribute {
        var map: std.ArrayList(Attribute) = .empty;
        var it = try json.ObjectIterator.init(arena, scanner);
        // The name outlives the iteration, so it needs its own memory.
        while (try it.nextAlloc()) |name| {
            try map.append(arena, .{
                .name = name,
                .value = try Value.next(arena, scanner, depth),
            });
        }
        return map.items;
    }

    fn nextSet(
        arena: Allocator,
        scanner: *Scanner,
        comptime is_binary: bool,
    ) ![]const []const u8 {
        var set: std.ArrayList([]const u8) = .empty;
        var it = try json.ArrayIterator.begin(scanner);
        while (try it.next()) {
            try set.append(arena, if (is_binary)
                try json.nextBase64(arena, scanner)
            else
                try json.nextText(arena, scanner) orelse return json.inputError());
        }
        return set.items;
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
        \\      "eventID": "6d9892cce87462ee47e18e63da69c1d5",
        \\      "eventName": "INSERT",
        \\      "eventVersion": "1.1",
        \\      "eventSource": "aws:dynamodb",
        \\      "awsRegion": "us-east-2",
        \\      "dynamodb": {
        \\        "ApproximateCreationDateTime": 1.798135984E9,
        \\        "Keys": { "pk": { "S": "article#1" } },
        \\        "NewImage": {
        \\          "nil": { "NULL": true },
        \\          "ss": { "SS": ["x", "y"] },
        \\          "bs": { "BS": ["AA==", "AQ=="] },
        \\          "b": { "B": "AAEC/w==" },
        \\          "ns": { "NS": ["2.5", "1"] },
        \\          "pk": { "S": "article#1" },
        \\          "l": { "L": [{ "S": "a" }, { "N": "1" }, { "M": { "deep": { "BOOL": false } } }] },
        \\          "ok": { "BOOL": true },
        \\          "m": { "M": { "title": { "S": "say \"hi\"" } } },
        \\          "n": { "N": "12.5" },
        \\          "empty": { "S": "" }
        \\        },
        \\        "SequenceNumber": "11500001928033045743430",
        \\        "SizeBytes": 95,
        \\        "StreamViewType": "NEW_AND_OLD_IMAGES"
        \\      },
        \\      "eventSourceARN": "arn:aws:dynamodb:us-east-2:123456789012:table/my-table/stream/2026-12-24T18:09:44.815"
        \\    }
        \\  ]
        \\}
    );

    try testing.expectEqualDeep(Event{ .records = &.{.{
        .id = "6d9892cce87462ee47e18e63da69c1d5",
        .change = .insert,
        .keys = &.{.{ .name = "pk", .value = .{ .string = "article#1" } }},
        .new_image = &.{
            .{ .name = "nil", .value = .null },
            .{ .name = "ss", .value = .{ .string_set = &.{ "x", "y" } } },
            .{ .name = "bs", .value = .{ .binary_set = &.{ "\x00", "\x01" } } },
            .{ .name = "b", .value = .{ .binary = "\x00\x01\x02\xff" } },
            .{ .name = "ns", .value = .{ .number_set = &.{ "2.5", "1" } } },
            .{ .name = "pk", .value = .{ .string = "article#1" } },
            .{ .name = "l", .value = .{ .list = &.{
                .{ .string = "a" },
                .{ .number = "1" },
                .{ .map = &.{.{ .name = "deep", .value = .{ .boolean = false } }} },
            } } },
            .{ .name = "ok", .value = .{ .boolean = true } },
            .{ .name = "m", .value = .{
                .map = &.{.{ .name = "title", .value = .{ .string = "say \"hi\"" } }},
            } },
            .{ .name = "n", .value = .{ .number = "12.5" } },
            .{ .name = "empty", .value = .{ .string = "" } },
        },
        .sequence_number = "11500001928033045743430",
        .created_s = 1798135984,
        .size = 95,
        .stream_arn = "arn:aws:dynamodb:us-east-2:123456789012:table/my-table/stream/2026-12-24T18:09:44.815",
        .region = "us-east-2",
    }} }, event);

    const image = event.records[0].new_image;
    try testing.expectEqualStrings("12.5", find(image, "n").?.number);
    try testing.expectEqual(null, find(image, "missing"));
}

test "parseEvent: an expired item" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const event = try parseEvent(arena.allocator(),
        \\{
        \\  "Records": [
        \\    {
        \\      "eventName": "REMOVE",
        \\      "eventSource": "aws:dynamodb",
        \\      "userIdentity": { "type": "Service", "principalId": "dynamodb.amazonaws.com" },
        \\      "dynamodb": { "SequenceNumber": "1" }
        \\    },
        \\    {
        \\      "eventName": "REMOVE",
        \\      "eventSource": "aws:dynamodb",
        \\      "userIdentity": null,
        \\      "dynamodb": { "SequenceNumber": "2" }
        \\    }
        \\  ]
        \\}
    );
    try testing.expect(event.records[0].is_expired);
    try testing.expect(!event.records[1].is_expired);
}

test "parseEvent: rejects values that DynamoDB does not send" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const head =
        \\{"Records":[{"eventName":"INSERT","dynamodb":{"NewImage":{"v":
    ;
    const tail = "}}}]}";
    inline for (.{
        "{\"X\":\"1\"}",
        "{\"S\":null}",
        "{\"S\":\"a\",\"N\":\"1\"}",
        "{}",
        "null",
    }) |value| {
        const event = head ++ value ++ tail;
        try testing.expectError(error.InvalidInput, parseEvent(arena.allocator(), event));
    }

    // Endless nesting must not use up the stack.
    var event: std.Io.Writer.Allocating = .init(arena.allocator());
    try event.writer.writeAll(head);
    for (0..10_000) |_| try event.writer.writeAll("{\"L\":[");
    try testing.expectError(error.InvalidInput, parseEvent(arena.allocator(), event.written()));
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

        fn process(_: Context, self: *@This(), record: Record) !void {
            self.processed += 1;
            if (record.change == .remove) return error.NotSupported;
        }
    };

    var worker: Worker = .{};
    try testing.expectEqualStrings(
        \\{"batchItemFailures":[{"itemIdentifier":"2"}]}
    , try processEvent(ctx, .{ .records = &.{
        .{ .sequence_number = "1", .change = .insert },
        .{ .sequence_number = "2", .change = .remove },
        .{ .sequence_number = "3", .change = .insert },
    } }, &worker, Worker.process));
    try testing.expectEqual(2, worker.processed);

    worker = .{};
    try testing.expectEqualStrings(
        \\{"batchItemFailures":[]}
    , try processEvent(ctx, .{ .records = &.{
        .{ .sequence_number = "1", .change = .insert },
    } }, &worker, Worker.process));
}
