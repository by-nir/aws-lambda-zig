//! The response of a function that processes a batch of records.
//!
//! By default, one failed record makes Lambda deliver the whole batch again. An
//! event source mapping with the `ReportBatchItemFailures` response type reads
//! this response instead, and only delivers the records that it lists.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

/// Encodes a response that reports the failed records by their identifiers.
/// Without identifiers, it tells that the whole batch succeeded.
pub fn encodeResponse(gpa: Allocator, failed_ids: []const []const u8) ![]const u8 {
    var buffer: std.Io.Writer.Allocating = .init(gpa);
    errdefer buffer.deinit();

    try buffer.writer.writeAll("{\"batchItemFailures\":[");
    for (failed_ids, 0..) |id, i| {
        // Lambda takes an empty identifier for a failure of the whole batch.
        std.debug.assert(id.len > 0);
        if (i != 0) try buffer.writer.writeByte(',');
        try buffer.writer.writeAll("{\"itemIdentifier\":");
        try std.json.Stringify.encodeJsonString(id, .{}, &buffer.writer);
        try buffer.writer.writeByte('}');
    }
    try buffer.writer.writeAll("]}");

    return buffer.toOwnedSlice();
}

test encodeResponse {
    const none = try encodeResponse(testing.allocator, &.{});
    defer testing.allocator.free(none);
    try testing.expectEqualStrings("{\"batchItemFailures\":[]}", none);

    const some = try encodeResponse(testing.allocator, &.{ "id2", "id4" });
    defer testing.allocator.free(some);
    try testing.expectEqualStrings(
        \\{"batchItemFailures":[{"itemIdentifier":"id2"},{"itemIdentifier":"id4"}]}
    , some);
}
