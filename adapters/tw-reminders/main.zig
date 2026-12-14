const std = @import("std");
const tw = @import("twsync");
const builtin = @import("builtin");
const Io = std.Io;

const VERSION = "0.1.0";

fn printHelp(prog: []const u8, writer: *std.Io.Writer) !void {
    try writer.print(
        \\Usage: {s} [flags]
        \\
        \\  --lists <name,...>  Comma-separated list names (default: all)
        \\  --complete <id>     Mark reminder complete (for hook writeback)
        \\  --help              Show this help
        \\  --version           Show version
        \\
        \\macOS only. Uses remctl (with osascript fallback).
        \\
    , .{prog});
}

fn printVersion(writer: *std.Io.Writer) !void {
    try writer.print("{s}\n", .{VERSION});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var bw: [65536]u8 = undefined;
    var stdout_fw = Io.File.stdout().writer(io, &bw);
    const stdout = &stdout_fw.interface;

    var ebw: [4096]u8 = undefined;
    var stderr_fw = Io.File.stderr().writer(io, &ebw);
    const stderr = &stderr_fw.interface;

    // --help/--version always work, even on non-Darwin
    if (args.len >= 2) {
        if (std.mem.eql(u8, args[1], "--help")) {
            try printHelp(args[0], stdout);
            try stdout.flush();
            return;
        }
        if (std.mem.eql(u8, args[1], "--version")) {
            try printVersion(stdout);
            try stdout.flush();
            return;
        }
    }

    // macOS gate: compile everywhere but exit cleanly on non-Darwin
    if (comptime builtin.os.tag != .macos) {
        try stderr.print(
            "tw-reminders: not supported on {s}\n",
            .{@tagName(builtin.os.tag)},
        );
        try stderr.flush();
        return;
    }

    run(gpa, init.io, init.environ_map, args, stdout, stderr) catch |err| {
        stderr.print("tw-reminders: error: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        std.process.exit(1);
    };
    try stdout.flush();
    try stderr.flush();
}

fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    _ = env; // tw-reminders has no env var dependencies
    var list_filter: ?[]const u8 = null;
    var complete_id: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--lists") and i + 1 < args.len) {
            i += 1;
            list_filter = args[i];
        } else if (std.mem.eql(u8, arg, "--complete") and i + 1 < args.len) {
            i += 1;
            complete_id = args[i];
        }
    }

    if (complete_id) |id| {
        try markCompleteRemctl(allocator, io, id, stderr);
        return;
    }

    // Try remctl first, fall back to osascript
    fetchReminders(allocator, io, list_filter, stdout, stderr) catch |err| {
        try stderr.print("tw-reminders: remctl failed ({s}), trying osascript fallback\n", .{@errorName(err)});
        try fetchRemindersAppleScript(allocator, io, list_filter, stdout, stderr);
    };
}

const RemctlReminder = struct {
    id: []const u8,
    title: []const u8,
    dueDate: ?[]const u8 = null,
    notes: ?[]const u8 = null,
    tags: ?[][]const u8 = null,
};

const RemctlList = struct {
    name: []const u8,
    id: ?[]const u8 = null,
};

fn fetchReminders(
    allocator: std.mem.Allocator,
    io: std.Io,
    list_filter: ?[]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    // Get list of reminder lists via remctl
    var lists_out = try runRemctl(allocator, io, &.{ "remctl", "list", "--format", "json" });
    defer {
        lists_out.stdout.deinit(allocator);
        lists_out.stderr.deinit(allocator);
    }

    if (lists_out.term != .exited or lists_out.term.exited != 0) {
        if (lists_out.term == .exited and lists_out.term.exited == 1) {
            try stderr.print("tw-reminders: remctl exited with code 1 — may need TCC permission\n", .{});
        }
        return error.RemctlFailed;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const lists_parsed = try std.json.parseFromSlice([]RemctlList, arena.allocator(), lists_out.stdout.items, .{
        .ignore_unknown_fields = true,
    });

    for (lists_parsed.value) |lst| {
        // Check against filter
        if (list_filter) |filter| {
            var found = false;
            var it = std.mem.splitScalar(u8, filter, ',');
            while (it.next()) |fname| {
                const trimmed = std.mem.trim(u8, fname, " ");
                if (std.mem.eql(u8, lst.name, trimmed)) { found = true; break; }
            }
            if (!found) continue;
        }
        try fetchListReminders(allocator, io, lst.name, stdout, stderr);
    }
}

const RemctlOutput = struct {
    stdout: std.ArrayList(u8),
    stderr: std.ArrayList(u8),
    term: std.process.Child.Term,
};

fn runRemctl(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !RemctlOutput {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| switch (err) {
        error.FileNotFound => return error.RemctlNotFound,
        else => return err,
    };

    // Read stdout
    var stdout_out: std.ArrayList(u8) = .empty;
    if (child.stdout) |stdout_file| {
        var read_buf: [4096]u8 = undefined;
        var reader = stdout_file.reader(io, &read_buf);
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        _ = try reader.interface.streamRemaining(&aw.writer);
        var body_list = aw.toArrayList();
        defer body_list.deinit(allocator);
        try stdout_out.appendSlice(allocator, body_list.items);
    }
    // Drain stderr
    var stderr_out: std.ArrayList(u8) = .empty;
    if (child.stderr) |stderr_file| {
        var read_buf: [4096]u8 = undefined;
        var reader = stderr_file.reader(io, &read_buf);
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        _ = try reader.interface.streamRemaining(&aw.writer);
        var body_list = aw.toArrayList();
        defer body_list.deinit(allocator);
        try stderr_out.appendSlice(allocator, body_list.items);
    }
    const term = try child.wait(io);
    return .{ .stdout = stdout_out, .stderr = stderr_out, .term = term };
}

fn fetchListReminders(
    allocator: std.mem.Allocator,
    io: std.Io,
    list_name: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var out = try runRemctl(allocator, io, &.{ "remctl", "tasks", list_name, "--format", "json", "--pending" });
    defer {
        out.stdout.deinit(allocator);
        out.stderr.deinit(allocator);
    }

    if (out.term != .exited or out.term.exited != 0) return error.RemctlFailed;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const reminders = std.json.parseFromSlice([]RemctlReminder, arena.allocator(), out.stdout.items, .{
        .ignore_unknown_fields = true,
    }) catch |e| {
        try stderr.print("tw-reminders: parse error: {s}\n", .{@errorName(e)});
        return;
    };

    for (reminders.value) |rem| {
        try emitReminder(allocator, io, rem, list_name, stdout, stderr);
    }
}

fn emitReminder(
    allocator: std.mem.Allocator,
    io: std.Io,
    rem: RemctlReminder,
    list_name: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var existing = tw.dedup.findExisting(allocator, io, rem.id) catch |err| {
        stderr.print("tw-reminders: dedup error: {s}\n", .{@errorName(err)}) catch {};
        return;
    };
    defer if (existing) |*e| e.deinit();
    // Completed or deleted in Taskwarrior: re-emitting would reopen it.
    if (existing) |e| if (e.isClosed()) return;
    const existing_uuid: ?[]const u8 = if (existing) |e| e.uuid else null;

    var due_str: ?[]const u8 = null;
    defer if (due_str) |d| allocator.free(d);
    if (rem.dueDate) |dd| {
        if (dd.len >= 10) {
            due_str = try std.fmt.allocPrint(allocator, "{s}{s}{s}T120000Z", .{
                dd[0..4], dd[5..7], dd[8..10],
            });
        }
    }

    var annotations: ?[]tw.Annotation = null;
    defer if (annotations) |a| allocator.free(a);
    if (rem.notes) |notes| {
        if (notes.len > 0) {
            const entry_ts = tw.formatTimestamp(std.Io.Timestamp.now(io, .real).toSeconds());
            const entry_str = try allocator.dupe(u8, &entry_ts);
            defer allocator.free(entry_str);
            const ann = try allocator.alloc(tw.Annotation, 1);
            ann[0] = .{ .entry = entry_str, .description = notes };
            annotations = ann;
        }
    }

    const t = tw.Task{
        .uuid = existing_uuid,
        .description = rem.title,
        .project = list_name,
        .due = due_str,
        .tags = rem.tags,
        .annotations = annotations,
        .source = "reminders",
        .source_id = rem.id,
    };

    try tw.importer.emitOver(allocator, stdout, t, if (existing) |e| e.raw else null);
}

fn markCompleteRemctl(
    allocator: std.mem.Allocator,
    io: std.Io,
    id: []const u8,
    stderr: *std.Io.Writer,
) !void {
    var out = try runRemctl(allocator, io, &.{ "remctl", "complete", id });
    defer {
        out.stdout.deinit(allocator);
        out.stderr.deinit(allocator);
    }
    if (out.term != .exited or out.term.exited != 0) {
        try stderr.print("tw-reminders: remctl complete failed for {s}\n", .{id});
    }
}

/// Fallback: use osascript to read reminders.
/// Output format is unstructured; we do basic line parsing.
fn fetchRemindersAppleScript(
    allocator: std.mem.Allocator,
    io: std.Io,
    list_filter: ?[]const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    _ = list_filter; // use all lists for simplicity in fallback

    const script =
        \\tell application "Reminders"
        \\  set output to ""
        \\  repeat with r in reminders whose completed is false
        \\    set output to output & id of r & "\t" & name of r & "\n"
        \\  end repeat
        \\  return output
        \\end tell
    ;
    var out = try runRemctl(allocator, io, &.{ "osascript", "-e", script });
    defer {
        out.stdout.deinit(allocator);
        out.stderr.deinit(allocator);
    }

    if (out.term != .exited or out.term.exited != 0) {
        try stderr.print("tw-reminders: osascript fallback also failed\n", .{});
        return error.AppleScriptFailed;
    }

    var line_it = std.mem.splitScalar(u8, out.stdout.items, '\n');
    while (line_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;

        const tab = std.mem.indexOf(u8, trimmed, "\t") orelse continue;
        const rid = trimmed[0..tab];
        const title = trimmed[tab + 1 ..];

        var existing = tw.dedup.findExisting(allocator, io, rid) catch continue;
        defer if (existing) |*e| e.deinit();
        if (existing) |e| if (e.isClosed()) continue;
        const existing_uuid: ?[]const u8 = if (existing) |e| e.uuid else null;

        const t = tw.Task{
            .uuid = existing_uuid,
            .description = title,
            .source = "reminders",
            .source_id = rid,
        };
        tw.importer.emitOver(allocator, stdout, t, if (existing) |e| e.raw else null) catch {};
    }
}
