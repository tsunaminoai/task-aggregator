const std = @import("std");
const Array = std.ArrayList;
const Allocator = std.mem.Allocator;
const tst = std.testing;
const math = std.math;
const sio = std.Io;

const tw = @import("twsync");

const VERSION = "0.1.0";

fn printHelp(prog: []const u8, writer: *sio.Writer) !void {
    try writer.print(
        \\Usage: {s} [flags]
        \\
        \\  --project-filter <name>  Only fetch tasks in this project
        \\  --client-filter <name>   Only fetch tasks for this client
        \\  --complete <id>          Mark task done (status_id=4)
        \\  --help                   Show this help
        \\  --version                Show version
        \\
        \\Required env: NINJA_TOKEN
        \\Required for --complete: NINJA_DONE_STATUS_ID (encoded id of your Done status)
        \\Optional env: NINJA_URL (default: https://invoicing.co)
        \\
    , .{prog});
}

fn printVersion(writer: *sio.Writer) !void {
    try writer.print("{s}\n", .{VERSION});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var bw: [65536]u8 = undefined;
    var stdout_fw = sio.File.stdout().writer(io, &bw);
    const stdout = &stdout_fw.interface;

    var ebw: [4096]u8 = undefined;
    var stderr_fw = sio.File.stderr().writer(io, &ebw);
    const stderr = &stderr_fw.interface;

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

    run(gpa, init.io, init.environ_map, args, stdout, stderr) catch |err| {
        stderr.print("tw-ninja: error: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        std.process.exit(1);
    };
    try stdout.flush();
    try stderr.flush();
}

fn run(
    allocator: std.mem.Allocator,
    io: sio,
    env: *std.process.Environ.Map,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const token = env.get("NINJA_TOKEN") orelse {
        try stderr.print("tw-ninja: NINJA_TOKEN environment variable is required\n", .{});
        return error.MissingToken;
    };
    const raw_url = env.get("NINJA_URL") orelse "https://invoicing.co";
    // Strip trailing slash
    const base_url = std.mem.trimEnd(u8, raw_url, "/");

    var project_filter: ?[]const u8 = null;
    var client_filter: ?[]const u8 = null;
    var complete_id: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--project-filter") and i + 1 < args.len) {
            i += 1;
            project_filter = args[i];
        } else if (std.mem.eql(u8, arg, "--client-filter") and i + 1 < args.len) {
            i += 1;
            client_filter = args[i];
        } else if (std.mem.eql(u8, arg, "--complete") and i + 1 < args.len) {
            i += 1;
            complete_id = args[i];
        }
    }

    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth_header);

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();

    // Handle --complete writeback
    if (complete_id) |id| {
        try markComplete(allocator, &client, base_url, auth_header, id, env.get("NINJA_DONE_STATUS_ID"), stderr);
        return;
    }

    // Paginate through tasks
    var current_page: u32 = 1;
    var total: u32 = 1;

    while (current_page <= total) : (current_page += 1) {
        const url = try std.fmt.allocPrint(
            allocator,
            "{s}/api/v1/tasks?include=project,client&per_page=100&page={d}",
            .{ base_url, current_page },
        );
        defer allocator.free(url);

        const body = try httpGet(allocator, &client, url, auth_header, null);
        defer allocator.free(body);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();

        // Parse the response envelope

        // Fail loudly: a silent break here would exit 0 with a partial import.
        const parsed = std.json.parseFromSlice(Envelope, arena.allocator(), body, .{
            .ignore_unknown_fields = true,
        }) catch |e| {
            try stderr.print("tw-ninja: parse error: {s} (page {d})\n", .{ @errorName(e), current_page });
            return error.ParseError;
        };

        total = parsed.value.meta.pagination.total_pages;

        for (parsed.value.data) |task_raw| {
            // status_id is an encoded hash, and "done" is a company-defined status
            // with no flag, so done-ness cannot be read from it. Skip deleted and
            // archived tasks only.
            if (task_raw.is_deleted or (task_raw.archived_at orelse 0) != 0) continue;

            // Apply filters
            if (project_filter) |pf| {
                if (task_raw.project) |p| {
                    if (p.name) |pn| {
                        if (!std.mem.eql(u8, pn, pf)) continue;
                    } else continue;
                } else continue;
            }
            if (client_filter) |cf| {
                if (task_raw.client) |c| {
                    if (c.name) |cn| {
                        if (!std.mem.eql(u8, cn, cf)) continue;
                    } else continue;
                } else continue;
            }

            try emitNinjaTask(allocator, io, task_raw, stdout, stderr);
        }
    }
}

const Envelope = struct {
    data: []NinjaTaskRaw,
    meta: struct {
        pagination: struct {
            total: u32,
            count: u32,
            per_page: u32,
            current_page: u32,
            total_pages: u32,
        },
    },
};

test "in_task_raw" {
    const task =
        \\{
        \\  "id": "Opnel5aKBz",
        \\  "user_id": "Opnel5aKBz",
        \\  "assigned_user_id": "Opnel5aKBz",
        \\  "client_id": "Opnel5aKBz",
        \\  "invoice_id": "Opnel5aKBz",
        \\  "project_id": "Opnel5aKBz",
        \\  "number": "TASK-123",
        \\  "time_log": "[[1,2],[3,4]]",
        \\  "is_running": true,
        \\  "is_deleted": true,
        \\  "task_status_id": "Opnel5aKBz",
        \\  "description": "A wonder task to work on",
        \\  "duration": 3600,
        \\  "due_date": "2024-01-31",
        \\  "estimated_duration": 7200,
        \\  "task_status_order": 4,
        \\  "rate": 10,
        \\  "custom_value1": "2022-10-10",
        \\  "custom_value2": "$1100",
        \\  "custom_value3": "I need help",
        \\  "custom_value4": "INV-3343",
        \\  "is_date_based": true,
        \\  "calculated_start_date": "2022-10-10",
        \\  "invoice_documents": true,
        \\  "created_at": 1434342123,
        \\  "updated_at": 1434342123,
        \\  "archived_at": 1434342123,
        \\  "hash": "a1b2c3d4e5f6",
        \\  "meta": {},
        \\  "status_id": "Opnel5aKBz",
        \\  "status_order": 1,
        \\  "status_sort_order": 1,
        \\  "tags": [
        \\    {
        \\      "id": "Opnel5aKBz",
        \\      "name": "Urgent",
        \\      "color": "#FF0000"
        \\    }
        \\  ],
        \\  "date": "2024-01-15"
        \\}
    ;
    var a = std.heap.ArenaAllocator.init(tst.allocator);
    defer a.deinit();
    const t = try std.json.parseFromSlice(NinjaTaskRaw, a.allocator(), task, .{
        .ignore_unknown_fields = true,
    });
    var bw: [65536]u8 = @splat(0);
    var stdout_fw = sio.File.stdout().writer(tst.io, &bw);
    const stdout = &stdout_fw.interface;
    try stdout_fw.flush();

    var ebw: [4096]u8 = @splat(0);
    var stderr_fw = sio.File.stderr().writer(tst.io, &ebw);
    const stderr = &stderr_fw.interface;
    try emitNinjaTask(tst.allocator, tst.io, t.value, stdout, stderr);
    try stderr_fw.flush();

    var len = bw.len;
    while (len > 0 and bw[len - 1] == 0) len -= 1;
    try tst.expectEqualSlices(u8,
        \\{"description":"A wonder task to work on","status":"pending","annotations":[{"entry":"19700101T000001Z","description":"ninja: 1970-01-01 00:00 to 1970-01-01 00:00 (0.00h)"},{"entry":"19700101T000003Z","description":"ninja: 1970-01-01 00:00 to 1970-01-01 00:00 (0.00h)"}],"source":"ninja","source_id":"Opnel5aKBz","ninja_secs":2}
        \\
    , bw[0..len]);
    len = ebw.len;
    while (len > 0 and ebw[len - 1] == 0) len -= 1;
    try tst.expectEqualSlices(u8, "", ebw[0..len]);
}
const NinjaTaskRaw = struct {
    id: []const u8,
    description: ?[]const u8 = null,
    is_deleted: bool = false,
    archived_at: ?i64 = null,
    time_log: ?std.json.Value = null,
    project: ?struct { name: ?[]const u8 = null } = null,
    client: ?struct { name: ?[]const u8 = null } = null,
    client_id: ?[]const u8 = null,
};

fn emitNinjaTask(
    allocator: std.mem.Allocator,
    io: std.Io,
    task_raw: NinjaTaskRaw,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var existing = tw.dedup.findExisting(allocator, io, task_raw.id) catch |err| {
        stderr.print("tw-ninja: dedup error for {s}: {s}\n", .{ task_raw.id, @errorName(err) }) catch {};
        return;
    };
    defer if (existing) |*e| e.deinit();
    // Completed or deleted in Taskwarrior: re-emitting would reopen it.
    if (existing) |e| if (e.isClosed()) return;
    const existing_uuid: ?[]const u8 = if (existing) |e| e.uuid else null;
    const existing_anns: []const tw.Annotation = if (existing) |e| e.annotations else &.{};

    // Everything below that is per-emit lives in one arena.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Strip HTML from description
    const raw_desc = task_raw.description orelse "(no description)";
    const desc = try stripHtml(allocator, raw_desc);
    defer allocator.free(desc);

    // Project name
    const project: ?[]const u8 = if (task_raw.project) |p| p.name else null;

    // Client name is a UDA (not an annotation): annotations would be re-appended
    // on every sync run.
    const client_name: ?[]const u8 = if (task_raw.client) |c| c.name else null;

    // Billable time: sum of closed time_log entries. `entry` is deliberately NOT
    // touched — it is the task's creation time, not the first time log.
    const logged = try loggedSeconds(arena, task_raw.time_log);

    // Taskwarrior replaces the whole annotation set on import, so send the
    // user's own annotations back alongside this sync's block annotations.
    const merged = try mergeAnnotations(arena, existing_anns, try blockAnnotations(arena, task_raw.time_log));

    const t = tw.Task{
        .uuid = existing_uuid,
        .description = desc,
        .project = project,
        .annotations = merged,
        .source = "ninja",
        .source_id = task_raw.id,
        .client = client_name,
        .ninja_secs = logged,
    };

    try tw.importer.emitOver(allocator, stdout, t, if (existing) |e| e.raw else null);
}

/// Annotation descriptions written by this adapter start with this prefix.
/// Any existing annotation with it is replaced on every sync; others are kept.
const NINJA_PREFIX = "ninja: ";
/// Earlier builds wrote the client as an annotation. Those are replaced too.
const LEGACY_CLIENT_PREFIX = "Client: ";

fn isNinjaOwned(description: []const u8) bool {
    return std.mem.startsWith(u8, description, NINJA_PREFIX) or
        std.mem.startsWith(u8, description, LEGACY_CLIENT_PREFIX);
}

/// Keep the user's hand-written annotations and append this sync's block annotations.
fn mergeAnnotations(
    arena: std.mem.Allocator,
    existing: []const tw.Annotation,
    ninja: []const tw.Annotation,
) ![]tw.Annotation {
    var out: std.ArrayList(tw.Annotation) = .empty;
    for (existing) |a| {
        if (!isNinjaOwned(a.description)) try out.append(arena, a);
    }
    try out.appendSlice(arena, ninja);
    return out.toOwnedSlice(arena);
}

/// Parse time_log into its array form. Accepts the JSON-encoded string the API
/// returns or a raw array. Allocations go into `arena`. Returns null if absent
/// or not an array.
fn timeLogArray(arena: std.mem.Allocator, time_log: ?std.json.Value) !?std.json.Value {
    const raw = time_log orelse return null;
    const tl: std.json.Value = switch (raw) {
        .string => |s| try std.json.parseFromSliceLeaky(std.json.Value, arena, s, .{}),
        else => raw,
    };
    if (tl != .array) return null;
    return tl;
}

/// A closed time_log block. Invoice Ninja stores entries as
/// [start, end, description?, billable?]. The description is a string. The
/// billable flag is a boolean, and a missing flag means billable (matches
/// Invoice Ninja's own ProjectBurnUpService). A running block has end `false`
/// (or 0) and is skipped.
const Block = struct { start: i64, end: i64, note: []const u8, billable: bool };

fn blockAt(entry: std.json.Value) ?Block {
    if (entry != .array or entry.array.items.len < 2) return null;
    const s = entry.array.items[0];
    const e = entry.array.items[1];
    if (s != .integer or e != .integer) return null; // `false` end (running) lands here
    if (e.integer <= 0 or e.integer <= s.integer) return null; // malformed
    const note: []const u8 = if (entry.array.items.len >= 3 and entry.array.items[2] == .string)
        entry.array.items[2].string
    else
        "";
    const billable = if (entry.array.items.len >= 4) truthy(entry.array.items[3]) else true;
    return .{ .start = s.integer, .end = e.integer, .note = note, .billable = billable };
}

/// PHP-style truthiness for the billable flag: `false`, `null`, and 0 are not billable.
fn truthy(v: std.json.Value) bool {
    return switch (v) {
        .bool => |b| b,
        .integer => |i| i != 0,
        .null => false,
        else => true,
    };
}

/// Total billable seconds across closed time_log blocks. Non-billable blocks are
/// excluded. Returns null when there is no time_log.
fn loggedSeconds(arena: std.mem.Allocator, time_log: ?std.json.Value) !?i64 {
    const tl = (try timeLogArray(arena, time_log)) orelse return null;
    var total: i64 = 0;
    for (tl.array.items) |entry| {
        if (blockAt(entry)) |b| {
            if (b.billable) total += b.end - b.start;
        }
    }
    return total;
}

/// One annotation per closed time_log block. The entry timestamp is the block
/// start, which keys the block so it stays stable across syncs.
fn blockAnnotations(arena: std.mem.Allocator, time_log: ?std.json.Value) ![]tw.Annotation {
    const tl = (try timeLogArray(arena, time_log)) orelse return &.{};
    var out: std.ArrayList(tw.Annotation) = .empty;
    for (tl.array.items) |entry| {
        const b = blockAt(entry) orelse continue;
        const start_ts = tw.formatTimestamp(b.start);
        const end_ts = tw.formatTimestamp(b.end);
        const hours = @as(f64, @floatFromInt(b.end - b.start)) / 3600.0;
        // Non-billable blocks stay visible (for review) but are marked, and they are
        // not counted in ninja_secs.
        const flag: []const u8 = if (b.billable) "" else " [non-billable]";
        const note_part: []const u8 = if (b.note.len > 0 or !b.billable)
            try std.fmt.allocPrint(arena, "{s} {s}", .{ flag, b.note })
        else
            "";
        const desc = try std.fmt.allocPrint(
            arena,
            "{s}{s}-{s}-{s} {s}:{s} to {s}-{s}-{s} {s}:{s} ({d:.2}h){s}",
            .{
                NINJA_PREFIX,
                start_ts[0..4],  start_ts[4..6],  start_ts[6..8], start_ts[9..11], start_ts[11..13],
                end_ts[0..4],    end_ts[4..6],    end_ts[6..8],   end_ts[9..11],   end_ts[11..13],
                hours,
                note_part,
            },
        );
        try out.append(arena, .{
            .entry = try arena.dupe(u8, &start_ts),
            .description = desc,
        });
    }
    return out.toOwnedSlice(arena);
}

test "loggedSeconds string form, skips running entry" {
    var a = std.heap.ArenaAllocator.init(tst.allocator);
    defer a.deinit();
    const v: std.json.Value = .{ .string = "[[100,160],[200,0],[300,330,\"x\",1]]" };
    try tst.expectEqual(@as(?i64, 90), try loggedSeconds(a.allocator(), v));
}

test "loggedSeconds excludes non-billable blocks and running blocks with end false" {
    var a = std.heap.ArenaAllocator.init(tst.allocator);
    defer a.deinit();
    // [100,160] non-billable: skipped. [200,false] running: skipped. [300,330] has no flag: billable.
    const v: std.json.Value = .{ .string = "[[100,160,\"lunch\",false],[200,false],[300,330]]" };
    try tst.expectEqual(@as(?i64, 30), try loggedSeconds(a.allocator(), v));
}

test "loggedSeconds absent or null" {
    try tst.expectEqual(@as(?i64, null), try loggedSeconds(tst.allocator, null));
    try tst.expectEqual(@as(?i64, null), try loggedSeconds(tst.allocator, .null));
}

test "blockAnnotations keys on start and skips running blocks" {
    var a = std.heap.ArenaAllocator.init(tst.allocator);
    defer a.deinit();
    const v: std.json.Value = .{ .string = "[[1700000000,1700003600,\"review\"],[1700010000,0]]" };
    const anns = try blockAnnotations(a.allocator(), v);
    try tst.expectEqual(@as(usize, 1), anns.len);
    try tst.expectEqualStrings("20231114T221320Z", anns[0].entry);
    try tst.expectEqualStrings(
        "ninja: 2023-11-14 22:13 to 2023-11-14 23:13 (1.00h) review",
        anns[0].description,
    );
}

test "mergeAnnotations keeps user notes and replaces ninja ones" {
    var a = std.heap.ArenaAllocator.init(tst.allocator);
    defer a.deinit();
    const existing = [_]tw.Annotation{
        .{ .entry = "20230101T000000Z", .description = "my own note" },
        .{ .entry = "20230102T000000Z", .description = "ninja: old block" },
        .{ .entry = "20230103T000000Z", .description = "Client: Acme" },
    };
    const fresh = [_]tw.Annotation{
        .{ .entry = "20231114T221320Z", .description = "ninja: new block" },
    };
    const merged = try mergeAnnotations(a.allocator(), &existing, &fresh);
    try tst.expectEqual(@as(usize, 2), merged.len);
    try tst.expectEqualStrings("my own note", merged[0].description);
    try tst.expectEqualStrings("ninja: new block", merged[1].description);
}

/// Strip HTML tags from a string. Returns a newly allocated string.
fn stripHtml(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var in_tag = false;
    for (input) |c| {
        if (c == '<') {
            in_tag = true;
        } else if (c == '>') {
            in_tag = false;
        } else if (!in_tag) {
            try out.append(allocator, c);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Sets the task's status to `done_status_id`. That is the encoded id of the
/// company's Done status (NINJA_DONE_STATUS_ID), because the API takes status_id
/// as an encoded string, not an integer.
fn markComplete(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    base_url: []const u8,
    auth_header: []const u8,
    id: []const u8,
    done_status_id: ?[]const u8,
    stderr: *std.Io.Writer,
) !void {
    const status = done_status_id orelse {
        try stderr.print("tw-ninja: NINJA_DONE_STATUS_ID is required for --complete (encoded id of your Done task status)\n", .{});
        return error.MissingDoneStatus;
    };

    const url = try std.fmt.allocPrint(allocator, "{s}/api/v1/tasks/{s}", .{ base_url, id });
    defer allocator.free(url);

    const payload = try std.fmt.allocPrint(allocator, "{{\"status_id\":\"{s}\"}}", .{status});
    defer allocator.free(payload);

    // Errors propagate, so a failed writeback exits non-zero.
    const body = try httpGet(allocator, client, url, auth_header, payload);
    allocator.free(body);
}

fn httpGet(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    auth_header: []const u8,
    payload: ?[]const u8,
) ![]u8 {
    const method: std.http.Method = if (payload != null) .PUT else .GET;
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    var extra = [_]std.http.Header{
        .{ .name = "Authorization", .value = auth_header },
        .{ .name = "Accept", .value = "application/json" },
        .{ .name = "X-Api-Token", .value = auth_header["Bearer ".len..] },
        .{ .name = "Content-Type", .value = "application/json" },
        .{ .name = "X-Requested-With", .value = "XMLHttpRequest" },
    };

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .extra_headers = &extra,
        .payload = payload,
        .response_writer = &aw.writer,
    });
    const code = @intFromEnum(res.status);
    if (code < 200 or code >= 300) return error.HttpStatus;

    var body_list = aw.toArrayList();
    return body_list.toOwnedSlice(allocator) catch body_list.items;
}
