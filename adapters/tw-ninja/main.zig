const std = @import("std");
const Array = std.ArrayList;
const Allocator = std.mem.Allocator;
const tst = std.testing;
const math = std.math;
const Io = std.Io;

const tw = @import("twsync");

const VERSION = "0.1.0";

fn printHelp(prog: []const u8, writer: *std.Io.Writer) !void {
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
        \\Optional env: NINJA_URL (default: https://invoicing.co)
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
    io: std.Io,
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
        try markComplete(allocator, &client, base_url, auth_header, id, stderr);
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

        const parsed = std.json.parseFromSlice(Envelope, arena.allocator(), body, .{
            .ignore_unknown_fields = true,
        }) catch |e| {
            try stderr.print("tw-ninja: parse error: {s}\n{}", .{ @errorName(e), e });
            break;
        };

        total = parsed.value.meta.pagination.total_pages;

        for (parsed.value.data) |task_raw| {
            // Skip done tasks (status_id 4)
            const status_id = if (task_raw.status_id) |s|
                std.fmt.parseInt(u32, s, 10) catch 0
            else
                0;
            if (status_id == 4) continue;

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
    var stdout_fw = Io.File.stdout().writer(tst.io, &bw);
    const stdout = &stdout_fw.interface;
    try stdout_fw.flush();

    var ebw: [4096]u8 = @splat(0);
    var stderr_fw = Io.File.stderr().writer(tst.io, &ebw);
    const stderr = &stderr_fw.interface;
    try emitNinjaTask(tst.allocator, tst.io, t.value, stdout, stderr);
    try stderr_fw.flush();

    var len = bw.len;
    while (len > 0 and bw[len - 1] == 0) len -= 1;
    try tst.expectEqualSlices(u8,
        \\{"description":"A wonder task to work on","status":"pending","entry":"19700101T000001Z","source":"ninja","source_id":"Opnel5aKBz"}
        \\
    , bw[0..len]);
    len = ebw.len;
    while (len > 0 and ebw[len - 1] == 0) len -= 1;
    try tst.expectEqualSlices(u8, "", ebw[0..len]);
}
const NinjaTaskRaw = struct {
    id: []const u8,
    description: ?[]const u8 = null,
    status_id: ?[]const u8 = null,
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
    const existing_uuid = tw.dedup.findExistingUuid(allocator, io, task_raw.id) catch |err| {
        stderr.print("tw-ninja: dedup error for {s}: {s}\n", .{ task_raw.id, @errorName(err) }) catch {};
        return;
    };
    defer if (existing_uuid) |u| allocator.free(u);

    // Strip HTML from description
    const raw_desc = task_raw.description orelse "(no description)";
    const desc = try stripHtml(allocator, raw_desc);
    defer allocator.free(desc);

    // Project name
    const project: ?[]const u8 = if (task_raw.project) |p| p.name else null;

    // Build annotations: client name
    var annotations: ?[]tw.Annotation = null;
    defer if (annotations) |a| {
        for (a) |ann| {
            allocator.free(ann.entry);
            allocator.free(ann.description);
        }
        allocator.free(a);
    };
    if (task_raw.client) |c| {
        if (c.name) |cn| {
            const entry_ts = tw.formatTimestamp(std.Io.Timestamp.now(io, .real).toSeconds());
            const entry_str = try allocator.dupe(u8, &entry_ts);
            // defer allocator.free(entry_str);
            const ann_desc = try std.fmt.allocPrint(allocator, "Client: {s}", .{cn});
            // defer allocator.free(ann_desc);
            const ann = try allocator.alloc(tw.Annotation, 1);
            ann[0] = .{ .entry = entry_str, .description = ann_desc };
            annotations = ann;
        }
    }

    // Extract first time_log start epoch
    var entry_str: ?[]const u8 = null;
    defer if (entry_str) |e| allocator.free(e);
    if (task_raw.time_log) |log| {
        const tlp = try std.json.parseFromSlice(std.json.Value, allocator, log.string, .{});
        defer tlp.deinit();
        const tl = tlp.value;
        if (tl == .array and tl.array.items.len > 0) {
            const first = tl.array.items[0];
            if (first == .array and first.array.items.len > 0) {
                const start = first.array.items[0];
                if (start == .integer) {
                    const ts = tw.formatTimestamp(start.integer);
                    entry_str = try allocator.dupe(u8, &ts);
                }
            }
        }
    }

    const t = tw.Task{
        .uuid = existing_uuid,
        .description = desc,
        .project = project,
        .entry = entry_str,
        .annotations = annotations,
        .source = "ninja",
        .source_id = task_raw.id,
    };

    try tw.importer.emit(allocator, stdout, t);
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

fn markComplete(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    base_url: []const u8,
    auth_header: []const u8,
    id: []const u8,
    stderr: *std.Io.Writer,
) !void {
    const url = try std.fmt.allocPrint(allocator, "{s}/api/v1/tasks/{s}", .{ base_url, id });
    defer allocator.free(url);

    const payload = "{\"status_id\":4}";
    const body = httpGet(allocator, client, url, auth_header, payload) catch |err| {
        try stderr.print("tw-ninja: writeback error: {s}\n", .{@errorName(err)});
        return;
    };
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

    _ = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .extra_headers = &extra,
        .payload = payload,
        .response_writer = &aw.writer,
    });

    var body_list = aw.toArrayList();
    return body_list.toOwnedSlice(allocator) catch body_list.items;
}
