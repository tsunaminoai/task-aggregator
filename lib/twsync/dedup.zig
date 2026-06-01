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
    io: std.Io,
    source_id: []const u8,
) !?[]const u8 {
    const filter = try std.fmt.allocPrint(allocator, "source_id:{s}", .{source_id});
    defer allocator.free(filter);

    var child = std.process.spawn(io, .{
        .argv = &.{ "task", "export", "rc.json.array=off", "rc.verbose=nothing", filter },
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => return FindError.TaskBinaryNotFound,
        else => return err,
    };

    // Read stdout into a buffer
    var stdout_buf: std.ArrayList(u8) = .empty;
    defer stdout_buf.deinit(allocator);

    if (child.stdout) |stdout_file| {
        var read_buf: [4096]u8 = undefined;
        var reader = stdout_file.reader(io, &read_buf);
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        _ = try reader.interface.streamRemaining(&aw.writer);
        var body_list = aw.toArrayList();
        defer body_list.deinit(allocator);
        try stdout_buf.appendSlice(allocator, body_list.items);
    }

    // Drain stderr to avoid pipe buffer deadlock
    if (child.stderr) |stderr_file| {
        var read_buf: [4096]u8 = undefined;
        var reader = stderr_file.reader(io, &read_buf);
        var discard_buf: [4096]u8 = undefined;
        var discard = std.Io.Writer.Discarding.init(&discard_buf);
        _ = reader.interface.streamRemaining(&discard.writer) catch {};
    }

    _ = try child.wait(io);

    const out = std.mem.trim(u8, stdout_buf.items, " \t\r\n");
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
