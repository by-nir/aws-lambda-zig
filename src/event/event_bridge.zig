//! Events of Amazon EventBridge: the runs of a schedule, and what other AWS
//! services or your own applications put on an event bus.
const std = @import("std");
const mem = std.mem;
const testing = std.testing;
const Allocator = mem.Allocator;
const Scanner = std.json.Scanner;
const json = @import("../utils/json.zig");

// https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-events-structure.html
// https://docs.aws.amazon.com/scheduler/latest/UserGuide/managing-schedule-context-attributes.html

pub const Event = struct {
    /// The unique ID of the event.
    id: []const u8 = "",

    /// The service or application that sent the event. For a schedule it is
    /// `aws.scheduler` (EventBridge Scheduler) or `aws.events` (a rule).
    source: []const u8 = "",

    /// What kind of event it is. Together with `source`, it decides which fields
    /// are in `detail`. For a schedule it is `Scheduled Event`.
    detail_type: []const u8 = "",

    /// The JSON text of the event’s own data. See `parseDetail`.
    detail: []const u8 = "{}",

    /// When the event happened, for example `2026-12-24T20:00:00Z`. For a
    /// schedule, it is the time the run was planned for.
    time: []const u8 = "",

    /// The ARNs of the resources that the event is about. For a schedule, it is
    /// the ARN of the schedule or rule.
    resources: []const []const u8 = &.{},

    /// The AWS account that sent the event.
    account_id: []const u8 = "",

    /// The AWS region that the event comes from.
    region: []const u8 = "",

    /// Whether the event is the run of a schedule.
    pub fn isSchedule(self: Event) bool {
        return mem.eql(u8, self.detail_type, "Scheduled Event") and
            (mem.eql(u8, self.source, "aws.scheduler") or
                mem.eql(u8, self.source, "aws.events"));
    }

    /// Parses `detail` into a type of your own. Ignores fields that `T` does not
    /// have.
    ///
    /// The result may point into the payload of the event. Everything else is
    /// allocated with the arena, for example `ctx.arena`.
    pub fn parseDetail(self: Event, comptime T: type, arena: Allocator) !T {
        return std.json.parseFromSliceLeaky(T, arena, self.detail, .{
            .ignore_unknown_fields = true,
        });
    }
};

/// Parses the payload of an event.
///
/// The result may point into `event`. Everything else is allocated with the
/// arena, for example `ctx.arena`.
pub fn parseEvent(arena: Allocator, event: []const u8) !Event {
    var scanner = Scanner.initCompleteInput(arena, event);
    defer scanner.deinit();

    var result: Event = .{};
    var it = try json.ObjectIterator.init(arena, &scanner);
    while (try it.next()) |key| {
        if (mem.eql(u8, "id", key)) {
            result.id = try json.nextText(arena, &scanner) orelse "";
        } else if (mem.eql(u8, "source", key)) {
            result.source = try json.nextText(arena, &scanner) orelse "";
        } else if (mem.eql(u8, "detail-type", key)) {
            result.detail_type = try json.nextText(arena, &scanner) orelse "";
        } else if (mem.eql(u8, "detail", key)) {
            // EventBridge Scheduler sends the default detail as a string that
            // has JSON inside, unlike a rule.
            result.detail = switch (try scanner.peekNextTokenType()) {
                .string => try json.nextText(arena, &scanner) orelse unreachable,
                else => try json.nextRaw(&scanner),
            };
        } else if (mem.eql(u8, "time", key)) {
            result.time = try json.nextText(arena, &scanner) orelse "";
        } else if (mem.eql(u8, "resources", key)) {
            var resources: std.ArrayList([]const u8) = .empty;
            var items = try json.ArrayIterator.begin(&scanner);
            while (try items.next()) {
                const arn = try json.nextText(arena, &scanner) orelse "";
                try resources.append(arena, arn);
            }
            result.resources = resources.items;
        } else if (mem.eql(u8, "account", key)) {
            result.account_id = try json.nextText(arena, &scanner) orelse "";
        } else if (mem.eql(u8, "region", key)) {
            result.region = try json.nextText(arena, &scanner) orelse "";
        } else {
            try scanner.skipValue();
        }
    }

    try json.nextExpect(&scanner, .end_of_document);
    return result;
}

test parseEvent {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const event = try parseEvent(arena.allocator(),
        \\{
        \\  "version": "0",
        \\  "id": "6a7e8feb-b491-4cf7-a9f1-bf3703467718",
        \\  "detail-type": "EC2 Instance State-change Notification",
        \\  "source": "aws.ec2",
        \\  "account": "123456789012",
        \\  "time": "2026-12-24T18:10:11Z",
        \\  "region": "us-east-2",
        \\  "resources": ["arn:aws:ec2:us-east-2:123456789012:instance/i-1234567890abcdef0"],
        \\  "detail": { "instance-id": "i-1234567890abcdef0", "state": "terminated" }
        \\}
    );

    try testing.expectEqualDeep(Event{
        .id = "6a7e8feb-b491-4cf7-a9f1-bf3703467718",
        .source = "aws.ec2",
        .detail_type = "EC2 Instance State-change Notification",
        .detail =
        \\{ "instance-id": "i-1234567890abcdef0", "state": "terminated" }
        ,
        .time = "2026-12-24T18:10:11Z",
        .resources = &.{"arn:aws:ec2:us-east-2:123456789012:instance/i-1234567890abcdef0"},
        .account_id = "123456789012",
        .region = "us-east-2",
    }, event);
    try testing.expect(!event.isSchedule());

    const Detail = struct { state: enum { running, terminated } };
    const detail = try event.parseDetail(Detail, arena.allocator());
    try testing.expectEqual(.terminated, detail.state);
}

test "parseEvent: the default input of EventBridge Scheduler" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Sent by AWS, with other IDs. The detail is a string.
    const event = try parseEvent(arena.allocator(),
        \\{"version":"0","id":"f96b2d60-037a-490c-97cf-3e3f2e76feb4","detail-type":"Scheduled Event","source":"aws.scheduler","account":"123456789012","time":"2026-12-24T18:10:11Z","region":"us-east-2","resources":["arn:aws:scheduler:us-east-2:123456789012:schedule/default/nightly"],"detail":"{}"}
    );
    try testing.expect(event.isSchedule());
    try testing.expectEqualStrings("{}", event.detail);
    try testing.expectEqualStrings("2026-12-24T18:10:11Z", event.time);
    try testing.expectEqualDeep(&[_][]const u8{
        "arn:aws:scheduler:us-east-2:123456789012:schedule/default/nightly",
    }, event.resources);
}

test "parseEvent: an input of your own for a schedule" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    // Sent by AWS, which filled in the context attributes of the schedule.
    const event = try parseEvent(arena.allocator(),
        \\{"id": "cf6b2d60-03f5-4e80-a572-30e40d463336", "detail-type": "Scheduled Event", "source": "aws.scheduler", "time": "2026-12-24T18:10:11Z", "resources": ["arn:aws:scheduler:us-east-2:123456789012:schedule/default/nightly"], "detail": {"job": "cleanup", "attempt": "1"}}
    );
    try testing.expect(event.isSchedule());

    const Job = struct { job: []const u8, attempt: u32 };
    try testing.expectEqualDeep(
        Job{ .job = "cleanup", .attempt = 1 },
        try event.parseDetail(Job, arena.allocator()),
    );
}
