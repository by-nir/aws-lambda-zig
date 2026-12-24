//! Changes of the objects in an Amazon S3 bucket that notifies the function.
const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const Allocator = mem.Allocator;
const Scanner = std.json.Scanner;
const json = @import("../utils/json.zig");

// https://docs.aws.amazon.com/lambda/latest/dg/with-s3.html
// https://docs.aws.amazon.com/AmazonS3/latest/userguide/notification-content-structure.html

pub const Event = struct {
    records: []const Record = &.{},
};

/// Parses the payload of an event.
///
/// A bucket may also notify a queue that triggers the function. The body of the
/// queue’s message is then the payload of an S3 event. S3 sends a test message
/// when the notification is set up, and that one has no records.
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

pub const Record = struct {
    /// The type of the event without the `s3:` prefix, for example
    /// `ObjectCreated:Put` or `ObjectRemoved:Delete`.
    name: []const u8 = "",

    /// When S3 finished the request, for example `1970-01-01T00:00:00.000Z`.
    time: []const u8 = "",

    /// The bucket of the object.
    bucket: Bucket = .{},

    /// The object that changed.
    object: Object = .{},

    /// The ID of the notification in the bucket’s configuration.
    configuration_id: []const u8 = "",

    /// The IAM identity that caused the event.
    principal_id: []const u8 = "",

    /// The IP address of the request that caused the event.
    source_ip: []const u8 = "",

    /// The AWS region of the bucket.
    region: []const u8 = "",

    /// The version of the event’s format, for example `2.7`.
    version: []const u8 = "",

    fn next(arena: Allocator, scanner: *Scanner) !Record {
        var record: Record = .{};

        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "eventName", key)) {
                record.name = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "eventTime", key)) {
                record.time = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "eventVersion", key)) {
                record.version = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "eventSource", key)) {
                try json.nextStringEqualErr(scanner, "aws:s3", error.UnexpectedEventSource);
            } else if (mem.eql(u8, "awsRegion", key)) {
                record.region = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "userIdentity", key)) {
                record.principal_id = try nextField(arena, scanner, "principalId");
            } else if (mem.eql(u8, "requestParameters", key)) {
                record.source_ip = try nextField(arena, scanner, "sourceIPAddress");
            } else if (mem.eql(u8, "s3", key)) {
                try record.nextEntity(arena, scanner);
            } else {
                try scanner.skipValue();
            }
        }

        return record;
    }

    fn nextEntity(self: *Record, arena: Allocator, scanner: *Scanner) !void {
        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "configurationId", key)) {
                self.configuration_id = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "bucket", key)) {
                self.bucket = try Bucket.next(arena, scanner);
            } else if (mem.eql(u8, "object", key)) {
                self.object = try Object.next(arena, scanner);
            } else {
                try scanner.skipValue();
            }
        }
    }

    /// Reads one text of an object, and skips the rest of it.
    fn nextField(arena: Allocator, scanner: *Scanner, name: []const u8) ![]const u8 {
        var value: []const u8 = "";
        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, name, key)) {
                value = try json.nextText(arena, scanner) orelse "";
            } else {
                try scanner.skipValue();
            }
        }
        return value;
    }
};

pub const Bucket = struct {
    name: []const u8 = "",
    arn: []const u8 = "",

    fn next(arena: Allocator, scanner: *Scanner) !Bucket {
        var bucket: Bucket = .{};
        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "name", key)) {
                bucket.name = try json.nextText(arena, scanner) orelse "";
            } else if (mem.eql(u8, "arn", key)) {
                bucket.arn = try json.nextText(arena, scanner) orelse "";
            } else {
                try scanner.skipValue();
            }
        }
        return bucket;
    }
};

pub const Object = struct {
    /// The key of the object, ready to use. S3 encodes it for a URL in the
    /// event, and the parser decodes it.
    key: []const u8 = "",

    /// The size in bytes. Not known when an object was removed.
    size: ?u64 = null,

    /// The entity tag. Not known when an object was removed.
    etag: ?[]const u8 = null,

    /// The version of the object, if the bucket keeps versions.
    version_id: ?[]const u8 = null,

    /// Orders the events of the same key, see `isBefore`.
    sequencer: ?[]const u8 = null,

    /// Whether this change happened before another change of the **same** key.
    /// S3 may deliver events in a different order, or more than once.
    ///
    /// Events that don’t create or remove an object have no order. The result is
    /// then `false` both ways.
    pub fn isBefore(self: Object, other: Object) bool {
        const a = mem.trimStart(u8, self.sequencer orelse return false, "0");
        const b = mem.trimStart(u8, other.sequencer orelse return false, "0");
        if (a.len != b.len) return a.len < b.len;
        return std.ascii.orderIgnoreCase(a, b) == .lt;
    }

    fn next(arena: Allocator, scanner: *Scanner) !Object {
        var object: Object = .{};
        var it = try json.ObjectIterator.init(arena, scanner);
        while (try it.next()) |key| {
            if (mem.eql(u8, "key", key)) {
                const encoded = try json.nextText(arena, scanner) orelse "";
                object.key = try decodeKey(arena, encoded);
            } else if (mem.eql(u8, "size", key)) {
                if (try scanner.peekNextTokenType() == .null) {
                    try scanner.skipValue();
                    continue;
                }
                object.size = try json.nextNumber(scanner, u64);
            } else if (mem.eql(u8, "eTag", key)) {
                object.etag = try json.nextText(arena, scanner);
            } else if (mem.eql(u8, "versionId", key)) {
                object.version_id = try json.nextText(arena, scanner);
            } else if (mem.eql(u8, "sequencer", key)) {
                object.sequencer = try json.nextText(arena, scanner);
            } else {
                try scanner.skipValue();
            }
        }
        return object;
    }

    /// The keys are encoded as `application/x-www-form-urlencoded`.
    fn decodeKey(arena: Allocator, encoded: []const u8) ![]const u8 {
        if (mem.findAny(u8, encoded, "+%") == null) return encoded;
        const key = try arena.dupe(u8, encoded);
        mem.replaceScalar(u8, key, '+', ' ');
        return std.Uri.percentDecodeInPlace(key);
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
        \\      "eventVersion": "2.7",
        \\      "eventSource": "aws:s3",
        \\      "awsRegion": "us-east-2",
        \\      "eventTime": "2026-12-24T18:13:16.369Z",
        \\      "eventName": "ObjectCreated:Put",
        \\      "userIdentity": { "principalId": "AWS:AIDACKCEVSQ6C2EXAMPLE" },
        \\      "requestParameters": { "sourceIPAddress": "192.0.2.1" },
        \\      "responseElements": {
        \\        "x-amz-request-id": "WXJGWED7P0TM6QRC",
        \\        "x-amz-id-2": "XrZVcoxNX+q26QG8bkkGATjwsx5P+i9JHvZGEruwB/73ZFzbpt"
        \\      },
        \\      "s3": {
        \\        "s3SchemaVersion": "1.0",
        \\        "configurationId": "on-upload",
        \\        "bucket": {
        \\          "name": "my-bucket",
        \\          "ownerIdentity": { "principalId": "A3NL1KOZZKExample" },
        \\          "arn": "arn:aws:s3:::my-bucket",
        \\          "awsGeneratedTags": { "aws:cloudformation:stack-name": "my-stack" }
        \\        },
        \\        "object": {
        \\          "key": "my+files/x%281%29%26y%3D2%2B%D7%A9.txt",
        \\          "size": 3,
        \\          "eTag": "764efa883dda1e11db47671c4a3bbd9e",
        \\          "sequencer": "006B2D60BC58D52BC4"
        \\        }
        \\      }
        \\    }
        \\  ]
        \\}
    );

    try testing.expectEqualDeep(Event{ .records = &.{.{
        .name = "ObjectCreated:Put",
        .time = "2026-12-24T18:13:16.369Z",
        .bucket = .{
            .name = "my-bucket",
            .arn = "arn:aws:s3:::my-bucket",
        },
        .object = .{
            .key = "my files/x(1)&y=2+ש.txt",
            .size = 3,
            .etag = "764efa883dda1e11db47671c4a3bbd9e",
            .sequencer = "006B2D60BC58D52BC4",
        },
        .configuration_id = "on-upload",
        .principal_id = "AWS:AIDACKCEVSQ6C2EXAMPLE",
        .source_ip = "192.0.2.1",
        .region = "us-east-2",
        .version = "2.7",
    }} }, event);
}

test "parseEvent: a removed object" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const event = try parseEvent(arena.allocator(),
        \\{
        \\  "Records": [
        \\    {
        \\      "eventSource": "aws:s3",
        \\      "eventName": "ObjectRemoved:Delete",
        \\      "s3": {
        \\        "object": {
        \\          "key": "100%25.txt",
        \\          "versionId": null,
        \\          "sequencer": "006B2D60C0F0AECD41"
        \\        }
        \\      }
        \\    }
        \\  ]
        \\}
    );
    try testing.expectEqualDeep(Object{
        .key = "100%.txt",
        .sequencer = "006B2D60C0F0AECD41",
    }, event.records[0].object);
}

test "parseEvent: the test message has no records" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const event = try parseEvent(arena.allocator(),
        \\{
        \\  "Service": "Amazon S3",
        \\  "Event": "s3:TestEvent",
        \\  "Time": "2014-10-13T15:57:02.089Z",
        \\  "Bucket": "my-bucket"
        \\}
    );
    try testing.expectEqual(0, event.records.len);
}

test "Object.isBefore" {
    const early: Object = .{ .sequencer = "0055AED6DCD90281E5" };
    const late: Object = .{ .sequencer = "55aed6dcd90281e6" };
    const longer: Object = .{ .sequencer = "0155AED6DCD90281E5" };
    try testing.expect(early.isBefore(late));
    try testing.expect(!late.isBefore(early));
    try testing.expect(late.isBefore(longer));
    try testing.expect(!early.isBefore(early));

    // Without a sequencer, nobody knows the order.
    try testing.expect(!early.isBefore(.{}));
    try testing.expect(!(Object{}).isBefore(early));
}
