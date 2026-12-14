const std = @import("std");
const tw = @import("twsync");
const graph = tw.graph;
const Io = std.Io;

const VERSION = "0.1.0";

fn printHelp(prog: []const u8, writer: *std.Io.Writer) !void {
    try writer.print(
        \\Usage: {s} [flags]
        \\
        \\  --all-lists                     Fetch from all lists (default)
        \\  --list <displayName>            Fetch specific list(s) (repeatable)
        \\  --auth                          Run device flow auth and save token, then exit
        \\  --writeback-complete <source_id> Mark task complete in MS Todo
        \\  --help                          Show this help
        \\  --version                       Show version
        \\
        \\Required env: MSTODO_CLIENT_ID
        \\Optional env: MSTODO_TENANT_ID (default: consumers)
        \\               MSTODO_TOKEN_FILE (default: ~/.config/tw-mstodo/token.json)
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
        stderr.print("tw-mstodo: error: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        std.process.exit(1);
    };
    try stdout.flush();
    try stderr.flush();
}

fn runDeviceFlow(
    allocator: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    client_id: []const u8,
    tenant_id: []const u8,
    stderr: *std.Io.Writer,
) !graph.TokenData {
    const device_url = try std.fmt.allocPrint(
        allocator,
        "https://login.microsoftonline.com/{s}/oauth2/v2.0/devicecode",
        .{tenant_id},
    );
    defer allocator.free(device_url);

    const payload = try std.fmt.allocPrint(
        allocator,
        "client_id={s}&scope={s}",
        .{ client_id, graph.SCOPES },
    );
    defer allocator.free(payload);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    const dc_res = try client.fetch(.{
        .location = .{ .url = device_url },
        .method = .POST,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
        .payload = payload,
        .response_writer = &aw.writer,
    });
    if (dc_res.status.class() != .success) {
        try stderr.print("tw-mstodo: device code request failed: HTTP {d}\n", .{@intFromEnum(dc_res.status)});
        try stderr.flush();
        return error.DeviceFlowFailed;
    }
    const device_body = aw.written();

    const DeviceCode = struct {
        device_code: []const u8,
        user_code: []const u8,
        verification_uri: []const u8,
        expires_in: i64 = 900,
        interval: i64 = 5,
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const dc = try std.json.parseFromSliceLeaky(DeviceCode, arena.allocator(), device_body, .{
        .ignore_unknown_fields = true,
    });

    try stderr.print(
        \\tw-mstodo: Open {s} and enter code: {s}
        \\Waiting for authorization...
        \\
    , .{ dc.verification_uri, dc.user_code });
    try stderr.flush();

    const token_url = try std.fmt.allocPrint(
        allocator,
        "https://login.microsoftonline.com/{s}/oauth2/v2.0/token",
        .{tenant_id},
    );
    defer allocator.free(token_url);

    const deadline = std.Io.Timestamp.now(io, .real).toSeconds() + dc.expires_in;
    var interval = dc.interval;
    while (std.Io.Timestamp.now(io, .real).toSeconds() < deadline) {
        try std.Io.sleep(io, .{ .nanoseconds = @as(i96, @intCast(interval)) * std.time.ns_per_s }, .real);

        const poll_payload = try std.fmt.allocPrint(
            allocator,
            "client_id={s}&device_code={s}&grant_type=urn:ietf:params:oauth:grant-type:device_code",
            .{ client_id, dc.device_code },
        );
        defer allocator.free(poll_payload);

        var aw2 = std.Io.Writer.Allocating.init(allocator);
        defer aw2.deinit();
        _ = try client.fetch(.{
            .location = .{ .url = token_url },
            .method = .POST,
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
            .payload = poll_payload,
            .response_writer = &aw2.writer,
        });
        const poll_body = aw2.written();

        const TokenResp = struct {
            access_token: ?[]const u8 = null,
            refresh_token: ?[]const u8 = null,
            expires_in: ?i64 = null,
            token_type: ?[]const u8 = null,
            error_description: ?[]const u8 = null,
            @"error": ?[]const u8 = null,
        };
        var arena2 = std.heap.ArenaAllocator.init(allocator);
        defer arena2.deinit();
        const tr = try std.json.parseFromSliceLeaky(TokenResp, arena2.allocator(), poll_body, .{
            .ignore_unknown_fields = true,
        });

        if (tr.access_token) |at| {
            return .{
                .access_token = try allocator.dupe(u8, at),
                .refresh_token = if (tr.refresh_token) |r| try allocator.dupe(u8, r) else null,
                .token_type = try allocator.dupe(u8, tr.token_type orelse "Bearer"),
                .expires_at = std.Io.Timestamp.now(io, .real).toSeconds() + (tr.expires_in orelse 3600),
            };
        }

        const code = tr.@"error" orelse "unknown_error";
        switch (graph.classifyPollError(code)) {
            .pending => {},
            .slow_down => interval += 5,
            .fatal => {
                try stderr.print("tw-mstodo: device authorization failed: {s}\n", .{code});
                try stderr.flush();
                return error.DeviceFlowFailed;
            },
        }
    }
    return error.DeviceFlowTimeout;
}

fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const client_id = env.get("MSTODO_CLIENT_ID") orelse {
        try stderr.print("tw-mstodo: MSTODO_CLIENT_ID environment variable is required\n", .{});
        return error.MissingClientId;
    };
    const tenant_id = env.get("MSTODO_TENANT_ID") orelse "consumers";

    var want_auth = false;
    var writeback_id: ?[]const u8 = null;
    var list_filters: std.ArrayList([]const u8) = .empty;
    defer list_filters.deinit(allocator);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--auth")) {
            want_auth = true;
        } else if (std.mem.eql(u8, arg, "--writeback-complete") and i + 1 < args.len) {
            i += 1;
            writeback_id = args[i];
        } else if (std.mem.eql(u8, arg, "--list") and i + 1 < args.len) {
            i += 1;
            try list_filters.append(allocator, args[i]);
        }
    }

    const token_path = try graph.tokenFilePath(allocator, env);
    defer allocator.free(token_path);

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();

    if (want_auth) {
        var token = try runDeviceFlow(allocator, io, &client, client_id, tenant_id, stderr);
        defer graph.freeToken(allocator, &token);
        try graph.saveToken(io, allocator, token_path, token);
        try stderr.print("tw-mstodo: authentication successful, token saved to {s}\n", .{token_path});
        try stderr.flush();
        return;
    }

    var token = graph.loadToken(io, allocator, token_path) catch {
        try stderr.print("tw-mstodo: no token found, run: tw-mstodo --auth\n", .{});
        return error.NoToken;
    };
    defer graph.freeToken(allocator, &token);

    graph.ensureFresh(allocator, io, &client, client_id, tenant_id, token_path, &token) catch |err| {
        try stderr.print("tw-mstodo: token refresh failed ({s}); run: tw-mstodo --auth\n", .{@errorName(err)});
        try stderr.flush();
        return err;
    };

    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token.access_token});
    defer allocator.free(auth_header);

    if (writeback_id) |id| {
        try markComplete(allocator, &client, auth_header, id, stderr);
        return;
    }

    const lists = try fetchLists(allocator, &client, auth_header, stderr);
    defer freeLists(allocator, lists);

    for (lists) |lst| {
        if (list_filters.items.len > 0) {
            var found = false;
            for (list_filters.items) |f| {
                if (std.mem.eql(u8, lst.displayName, f)) {
                    found = true;
                    break;
                }
            }
            if (!found) continue;
        }
        try fetchListTasks(allocator, io, &client, auth_header, lst.id, lst.displayName, stdout, stderr);
    }
}

const MsList = struct {
    id: []u8,
    displayName: []u8,
};

fn freeLists(allocator: std.mem.Allocator, lists: []MsList) void {
    for (lists) |lst| {
        allocator.free(lst.id);
        allocator.free(lst.displayName);
    }
    allocator.free(lists);
}

fn fetchLists(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    auth_header: []const u8,
    stderr: *std.Io.Writer,
) ![]MsList {
    const url = graph.GRAPH_BASE ++ "/me/todo/lists";
    const body = try graph.graphGet(allocator, client, url, auth_header, stderr);
    defer allocator.free(body);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ListsResp = struct {
        value: []struct {
            id: []const u8,
            displayName: []const u8,
        },
    };
    const parsed = std.json.parseFromSliceLeaky(ListsResp, arena.allocator(), body, .{
        .ignore_unknown_fields = true,
    }) catch |e| {
        try stderr.print("tw-mstodo: parse lists error: {s}\n", .{@errorName(e)});
        return error.ParseError;
    };

    const result = try allocator.alloc(MsList, parsed.value.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |lst| {
            allocator.free(lst.id);
            allocator.free(lst.displayName);
        }
        allocator.free(result);
    }
    for (parsed.value, 0..) |lst, idx| {
        result[idx] = .{
            .id = try allocator.dupe(u8, lst.id),
            .displayName = try allocator.dupe(u8, lst.displayName),
        };
        built += 1;
    }
    return result;
}

const MsTask = struct {
    id: []const u8,
    title: []const u8,
    status: ?[]const u8 = null,
    importance: ?[]const u8 = null,
    dueDateTime: ?struct {
        dateTime: []const u8,
        timeZone: ?[]const u8 = null,
    } = null,
    webLink: ?[]const u8 = null,
};

fn fetchListTasks(
    allocator: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    auth_header: []const u8,
    list_id: []const u8,
    list_name: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    // %20 for spaces: an unencoded space makes Graph reject the URL.
    const initial_url = try std.fmt.allocPrint(
        allocator,
        "{s}/me/todo/lists/{s}/tasks?$filter=status%20ne%20'completed'&$top=100",
        .{ graph.GRAPH_BASE, list_id },
    );
    defer allocator.free(initial_url);

    var next_url: ?[]u8 = try allocator.dupe(u8, initial_url);
    while (next_url) |url| {
        defer allocator.free(url);
        const body = try graph.graphGet(allocator, client, url, auth_header, stderr);
        defer allocator.free(body);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();

        const TasksResp = struct {
            value: []MsTask,
            @"@odata.nextLink": ?[]const u8 = null,
        };
        const parsed = std.json.parseFromSliceLeaky(TasksResp, arena.allocator(), body, .{
            .ignore_unknown_fields = true,
        }) catch |e| {
            try stderr.print("tw-mstodo: parse tasks error: {s}\n", .{@errorName(e)});
            return error.ParseError;
        };

        for (parsed.value) |ms_task| {
            try emitMsTask(allocator, io, ms_task, list_name, stdout, stderr);
        }

        next_url = if (parsed.@"@odata.nextLink") |nl|
            try allocator.dupe(u8, nl)
        else
            null;
    }
}

fn emitMsTask(
    allocator: std.mem.Allocator,
    io: std.Io,
    ms_task: MsTask,
    list_name: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    // A failed lookup must stop the run. Emitting anyway would create a duplicate.
    var existing = tw.dedup.findExisting(allocator, io, ms_task.id) catch |err| {
        try stderr.print("tw-mstodo: dedup error: {s}\n", .{@errorName(err)});
        try stderr.flush();
        return err;
    };
    defer if (existing) |*e| e.deinit();
    // Completed or deleted in Taskwarrior: re-emitting would reopen it.
    if (existing) |e| if (e.isClosed()) return;
    const existing_uuid: ?[]const u8 = if (existing) |e| e.uuid else null;

    const priority: ?tw.Priority = if (ms_task.importance) |imp| blk: {
        if (std.mem.eql(u8, imp, "high")) break :blk .H;
        if (std.mem.eql(u8, imp, "low")) break :blk .L;
        break :blk .M;
    } else null;

    // Due date: treat as noon UTC, since the timeZone field is not used yet.
    var due_str: ?[]const u8 = null;
    defer if (due_str) |d| allocator.free(d);
    if (ms_task.dueDateTime) |ddt| {
        const dt = ddt.dateTime;
        if (dt.len >= 10) {
            const date_part = dt[0..10]; // YYYY-MM-DD
            due_str = try std.fmt.allocPrint(allocator, "{s}{s}{s}T120000Z", .{
                date_part[0..4], date_part[5..7], date_part[8..10],
            });
        }
    }

    const t = tw.Task{
        .uuid = existing_uuid,
        .description = ms_task.title,
        .project = list_name,
        .priority = priority,
        .due = due_str,
        .source = "mstodo",
        .source_id = ms_task.id,
        .source_url = ms_task.webLink,
    };

    try tw.importer.emitOver(allocator, stdout, t, if (existing) |e| e.raw else null);
}

/// Marks a task complete. A task id is only unique within its list, and the
/// source_id does not record the list, so PATCH each list until one accepts it.
fn markComplete(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    auth_header: []const u8,
    task_id: []const u8,
    stderr: *std.Io.Writer,
) !void {
    const lists = try fetchLists(allocator, client, auth_header, stderr);
    defer freeLists(allocator, lists);

    for (lists) |lst| {
        const url = try std.fmt.allocPrint(allocator, "{s}/me/todo/lists/{s}/tasks/{s}", .{
            graph.GRAPH_BASE, lst.id, task_id,
        });
        defer allocator.free(url);

        const resp = try graph.request(allocator, client, .PATCH, url, auth_header, "{\"status\":\"completed\"}", &.{});
        defer allocator.free(resp.body);

        if (resp.status >= 200 and resp.status < 300) return;
        if (resp.status == 404) continue; // not in this list
        try graph.reportStatus(stderr, resp.status, resp.body);
        return error.WritebackFailed;
    }

    try stderr.print("tw-mstodo: task {s} not found in any list\n", .{task_id});
    try stderr.flush();
    return error.TaskNotFound;
}
