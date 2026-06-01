const std = @import("std");
const task = @import("task.zig");

/// Write a Task as a single line of JSON to writer.
/// Does NOT invoke `task import` — the caller pipes stdout to it.
pub fn emit(allocator: std.mem.Allocator, writer: *std.Io.Writer, t: task.Task) !void {
    const json = try t.toJson(allocator);
    defer allocator.free(json);
    try writer.writeAll(json);
    try writer.writeByte('\n');
}
