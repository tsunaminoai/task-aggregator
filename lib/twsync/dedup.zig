const std = @import("std");
const task = @import("task.zig");

pub const FindError = error{
    TaskBinaryNotFound,
    TaskExportFailed,
};

/// An existing Taskwarrior task matched by source_id. All slices live in `arena`.
pub const Existing = struct {
    arena: std.heap.ArenaAllocator,
    uuid: []const u8,
    annotations: []task.Annotation,

    pub fn deinit(self: *Existing) void {
        self.arena.deinit();
    }
};

/// Find an existing task by source_id and return its uuid and annotations.
/// Runs: task export rc.json.array=off source_id:<id>
/// Returns null if no match. Caller must call `deinit` on the result.
pub fn findExisting(
    allocator: std.mem.Allocator,
    io: std.Io,
    source_id: []const u8,
) !?Existing {
    const filter = try std.fmt.allocPrint(allocator, "source_id:{s}", .{source_id});
    defer allocator.free(filter);

    var child = std.process.spawn(io, .{
        .argv = &.{ "task", "rc.json.array=off", "rc.verbose=nothing", filter, "export" },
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
    // Parse the first object only.
    const first_line = blk: {
        if (std.mem.indexOf(u8, out, "\n")) |nl| {
            break :blk out[0..nl];
        }
        break :blk out;
    };

    var arena = std.heap.ArenaAllocator.init(allocator);
    // The JSON parser may borrow string slices from its input, and that input
    // (stdout_buf) is freed on return, so parse from an arena-owned copy.
    const owned = arena.allocator().dupe(u8, first_line) catch |err| {
        arena.deinit();
        return err;
    };
    const t = task.Task.fromJson(arena.allocator(), owned) catch {
        arena.deinit();
        return null;
    };
    const uuid = t.uuid orelse {
        arena.deinit();
        return null;
    };
    return Existing{
        .arena = arena,
        .uuid = uuid,
        .annotations = t.annotations orelse &.{},
    };
}

/// Convenience wrapper: returns only the uuid. Caller owns the returned slice.
pub fn findExistingUuid(
    allocator: std.mem.Allocator,
    io: std.Io,
    source_id: []const u8,
) !?[]const u8 {
    var ex = (try findExisting(allocator, io, source_id)) orelse return null;
    defer ex.deinit();
    return try allocator.dupe(u8, ex.uuid);
}
