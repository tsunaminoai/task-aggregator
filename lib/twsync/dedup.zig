const std = @import("std");
const task = @import("task.zig");

pub const FindError = error{
    TaskBinaryNotFound,
    TaskExportFailed,
};

/// Check if a task with the given source_id already exists in Taskwarrior.
/// Runs: task export rc.json.array=off source_id:<id>
/// Returns the existing UUID string if found, else null.
/// Caller owns the returned slice (allocated with allocator).
pub fn findExistingUuid(
    allocator: std.mem.Allocator,
    source_id: []const u8,
) !?[]const u8 {
    const filter = try std.fmt.allocPrint(allocator, "source_id:{s}", .{source_id});
    defer allocator.free(filter);

    var child = std.process.Child.init(
        &.{ "task", "export", "rc.json.array=off", "rc.verbose=nothing", filter },
        allocator,
    );
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;

    child.spawn() catch |err| switch (err) {
        error.FileNotFound => return FindError.TaskBinaryNotFound,
        else => return err,
    };

    var stdout: std.ArrayList(u8) = .empty;
    var stderr: std.ArrayList(u8) = .empty;
    defer stdout.deinit(allocator);
    defer stderr.deinit(allocator);

    try child.collectOutput(allocator, &stdout, &stderr, 4 * 1024 * 1024);
    const term = try child.wait();
    _ = term;

    const out = std.mem.trim(u8, stdout.items, " \t\r\n");
    if (out.len == 0 or std.mem.eql(u8, out, "[]")) return null;

    // task export rc.json.array=off emits one JSON object per line.
    // Parse the first object and extract "uuid".
    const first_line = blk: {
        if (std.mem.indexOf(u8, out, "\n")) |nl| {
            break :blk out[0..nl];
        }
        break :blk out;
    };

    // Use an arena for the parsed task; we only need the UUID slice.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const t = task.Task.fromJson(arena.allocator(), first_line) catch return null;
    if (t.uuid) |uuid| {
        return try allocator.dupe(u8, uuid);
    }
    return null;
}
