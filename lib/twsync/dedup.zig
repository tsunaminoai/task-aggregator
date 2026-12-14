const std = @import("std");
const task = @import("task.zig");

pub const FindError = error{
    TaskBinaryNotFound,
    TaskExportFailed,
    /// An exported line did not parse as a task. Treating that as "no match"
    /// would create a duplicate, so it is an error.
    TaskExportParseFailed,
};

fn isClosedStatus(s: task.Status) bool {
    return s == .completed or s == .deleted;
}

/// An existing Taskwarrior task matched by source_id. All slices live in `arena`.
pub const Existing = struct {
    arena: std.heap.ArenaAllocator,
    uuid: []const u8,
    status: task.Status,
    annotations: []task.Annotation,
    /// The task's exported JSON line. Pass it to `importer.emitOver` so the
    /// user's fields survive the import.
    raw: []const u8,

    /// Completed or deleted in Taskwarrior. Adapters must not re-emit such a
    /// task: import with its uuid and status:pending would reopen it.
    pub fn isClosed(self: Existing) bool {
        return isClosedStatus(self.status);
    }

    pub fn deinit(self: *Existing) void {
        self.arena.deinit();
    }
};

pub const Match = struct {
    task: task.Task,
    /// The exported JSON line the task was parsed from.
    line: []const u8,
};

/// Pick the task a source_id maps to from `task export rc.json.array=off`
/// output (one object per line). An open task wins over a closed one, so an
/// old completed duplicate cannot hide a live task. Returns null when no line
/// has a uuid. Slices borrow from `out`, which must outlive the result.
pub fn pickMatch(arena: std.mem.Allocator, out: []const u8) FindError!?Match {
    var closed: ?Match = null;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.eql(u8, line, "[]")) continue;
        const t = task.Task.fromJson(arena, line) catch return FindError.TaskExportParseFailed;
        if (t.uuid == null) continue;
        if (!isClosedStatus(t.status)) return .{ .task = t, .line = line };
        if (closed == null) closed = .{ .task = t, .line = line };
    }
    return closed;
}

/// Find an existing task by source_id and return its uuid, status and annotations.
/// Runs: task export rc.json.array=off source_id:<id>
/// Matches every status, so check `isClosed` before emitting.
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

    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return FindError.TaskExportFailed;

    const out = std.mem.trim(u8, stdout_buf.items, " \t\r\n");
    if (out.len == 0 or std.mem.eql(u8, out, "[]")) return null;

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    // The JSON parser may borrow string slices from its input, and that input
    // (stdout_buf) is freed on return, so parse from an arena-owned copy.
    const owned = try arena.allocator().dupe(u8, out);
    const m = (try pickMatch(arena.allocator(), owned)) orelse {
        arena.deinit();
        return null;
    };
    return Existing{
        .arena = arena,
        .uuid = m.task.uuid.?,
        .status = m.task.status,
        .annotations = m.task.annotations orelse &.{},
        .raw = m.line,
    };
}
