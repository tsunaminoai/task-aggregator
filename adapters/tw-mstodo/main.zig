const std = @import("std");
const tw = @import("twsync");
const Io = std.Io;

const VERSION = "0.1.0";
const GRAPH_BASE = "https://graph.microsoft.com/v1.0";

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

const TokenData = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    token_type: []const u8 = "Bearer",
    expires_at: i64 = 0,
};

fn getTokenFilePath(allocator: std.mem.Allocator, env: *std.process.Environ.Map) ![]u8 {
    if (env.get("MSTODO_TOKEN_FILE")) |p| return allocator.dupe(u8, p);
    const home = env.get("HOME") orelse "/tmp";
    return std.fmt.allocPrint(allocator, "{s}/.config/tw-mstodo/token.json", .{home});
}

fn loadToken(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !TokenData {
    const content = try std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        allocator,
        .limited(64 * 1024),
    );
    defer allocator.free(content);
    const parsed = try std.json.parseFromSlice(TokenData, allocator, content, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    return .{
        .access_token = try allocator.dupe(u8, parsed.value.access_token),
        .refresh_token = if (parsed.value.refresh_token) |r| try allocator.dupe(u8, r) else null,
        .token_type = try allocator.dupe(u8, parsed.value.token_type),
        .expires_at = parsed.value.expires_at,
    };
}

fn saveToken(io: std.Io, allocator: std.mem.Allocator, path: []const u8, token: TokenData) !void {
    // Ensure parent directory exists
    const dir_path = std.fs.path.dirname(path) orelse ".";
    std.Io.Dir.createDirAbsolute(io, dir_path, .default_dir) catch |e| if (e != error.PathAlreadyExists) return e;

    const json = try std.json.Stringify.valueAlloc(allocator, token, .{});
    defer allocator.free(json);

    // Write with permissions 0o600 (owner read/write only)
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = json,
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
    });
}

fn freeToken(allocator: std.mem.Allocator, token: *TokenData) void {
    allocator.free(token.access_token);
    if (token.refresh_token) |r| allocator.free(r);
    allocator.free(token.token_type);
}

fn refreshToken(
    allocator: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    client_id: []const u8,
    tenant_id: []const u8,
    token: *TokenData,
) !void {
    const refresh_tok = token.refresh_token orelse return error.NoRefreshToken;
    const url = try std.fmt.allocPrint(
        allocator,
        "https://login.microsoftonline.com/{s}/oauth2/v2.0/token",
        .{tenant_id},
    );
    defer allocator.free(url);

    const payload = try std.fmt.allocPrint(
        allocator,
        "client_id={s}&refresh_token={s}&grant_type=refresh_token&scope=Tasks.ReadWrite+Calendars.Read+offline_access",
        .{ client_id, refresh_tok },
    );
    defer allocator.free(payload);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .extra_headers = &.{
            .{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" },
        },
        .payload = payload,
        .response_writer = &aw.writer,
    });
    _ = result;

    var body_list = aw.toArrayList();
    defer body_list.deinit(allocator);

    const TokenResp = struct {
        access_token: []const u8,
        refresh_token: ?[]const u8 = null,
        expires_in: ?i64 = null,
        token_type: ?[]const u8 = null,
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSlice(TokenResp, arena.allocator(), body_list.items, .{
        .ignore_unknown_fields = true,
    });

    freeToken(allocator, token);
    token.* = .{
        .access_token = try allocator.dupe(u8, parsed.value.access_token),
        .refresh_token = if (parsed.value.refresh_token) |r| try allocator.dupe(u8, r) else null,
        .token_type = try allocator.dupe(u8, parsed.value.token_type orelse "Bearer"),
        .expires_at = std.Io.Timestamp.now(io, .real).toSeconds() + (parsed.value.expires_in orelse 3600),
    };
}

fn runDeviceFlow(
    allocator: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    client_id: []const u8,
    tenant_id: []const u8,
    stderr: *std.Io.Writer,
) !TokenData {
    const device_url = try std.fmt.allocPrint(
        allocator,
        "https://login.microsoftonline.com/{s}/oauth2/v2.0/devicecode",
        .{tenant_id},
    );
    defer allocator.free(device_url);

    const payload = try std.fmt.allocPrint(
        allocator,
        "client_id={s}&scope=Tasks.ReadWrite+Calendars.Read+offline_access",
        .{client_id},
    );
    defer allocator.free(payload);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    _ = try client.fetch(.{
        .location = .{ .url = device_url },
        .method = .POST,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
        .payload = payload,
        .response_writer = &aw.writer,
    });
    var device_body = aw.toArrayList();
    defer device_body.deinit(allocator);

    const DeviceCode = struct {
        device_code: []const u8,
        user_code: []const u8,
        verification_uri: []const u8,
        expires_in: i64 = 900,
        interval: i64 = 5,
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const dc_parsed = try std.json.parseFromSlice(DeviceCode, arena.allocator(), device_body.items, .{
        .ignore_unknown_fields = true,
    });
    const dc = dc_parsed.value;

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
    while (std.Io.Timestamp.now(io, .real).toSeconds() < deadline) {
        try std.Io.sleep(io, .{ .nanoseconds = @as(i96, @intCast(dc.interval)) * std.time.ns_per_s }, .real);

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
        var poll_body = aw2.toArrayList();
        defer poll_body.deinit(allocator);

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
        const tr = try std.json.parseFromSlice(TokenResp, arena2.allocator(), poll_body.items, .{
            .ignore_unknown_fields = true,
        });

        if (tr.value.access_token) |at| {
            return .{
                .access_token = try allocator.dupe(u8, at),
                .refresh_token = if (tr.value.refresh_token) |r| try allocator.dupe(u8, r) else null,
                .token_type = try allocator.dupe(u8, tr.value.token_type orelse "Bearer"),
                .expires_at = std.Io.Timestamp.now(io, .real).toSeconds() + (tr.value.expires_in orelse 3600),
            };
        }
        // "authorization_pending" is normal — keep polling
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

    const token_path = try getTokenFilePath(allocator, env);
    defer allocator.free(token_path);

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();

    if (want_auth) {
        var token = try runDeviceFlow(allocator, io, &client, client_id, tenant_id, stderr);
        defer freeToken(allocator, &token);
        try saveToken(io, allocator, token_path, token);
        try stderr.print("tw-mstodo: authentication successful, token saved to {s}\n", .{token_path});
        try stderr.flush();
        return;
    }

    // Load + refresh token
    var token = loadToken(io, allocator, token_path) catch {
        try stderr.print("tw-mstodo: no token found, run: tw-mstodo --auth\n", .{});
        return error.NoToken;
    };
    defer freeToken(allocator, &token);

    if (std.Io.Timestamp.now(io, .real).toSeconds() >= token.expires_at - 60) {
        try refreshToken(allocator, io, &client, client_id, tenant_id, &token);
        try saveToken(io, allocator, token_path, token);
    }

    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token.access_token});
    defer allocator.free(auth_header);

    // Handle writeback
    if (writeback_id) |id| {
        try markComplete(allocator, &client, auth_header, id, stderr);
        return;
    }

    // Fetch all lists
    const lists = try fetchLists(allocator, &client, auth_header, stderr);
    defer {
        for (lists) |lst| {
            allocator.free(lst.id);
            allocator.free(lst.displayName);
        }
        allocator.free(lists);
    }

    for (lists) |lst| {
        if (list_filters.items.len > 0) {
            var found = false;
            for (list_filters.items) |f| {
                if (std.mem.eql(u8, lst.displayName, f)) { found = true; break; }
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

fn fetchLists(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    auth_header: []const u8,
    stderr: *std.Io.Writer,
) ![]MsList {
    const url = GRAPH_BASE ++ "/me/todo/lists";
    const body = try graphGet(allocator, client, url, auth_header);
    defer allocator.free(body);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const ListsResp = struct {
        value: []struct {
            id: []const u8,
            displayName: []const u8,
        },
    };
    const parsed = std.json.parseFromSlice(ListsResp, arena.allocator(), body, .{
        .ignore_unknown_fields = true,
    }) catch |e| {
        try stderr.print("tw-mstodo: parse lists error: {s}\n", .{@errorName(e)});
        return &.{};
    };

    const result = try allocator.alloc(MsList, parsed.value.value.len);
    for (parsed.value.value, 0..) |lst, idx| {
        result[idx] = .{
            .id = try allocator.dupe(u8, lst.id),
            .displayName = try allocator.dupe(u8, lst.displayName),
        };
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
    const initial_url = try std.fmt.allocPrint(
        allocator,
        "{s}/me/todo/lists/{s}/tasks?$filter=status ne 'completed'&$top=100",
        .{ GRAPH_BASE, list_id },
    );
    defer allocator.free(initial_url);

    var next_url: ?[]u8 = try allocator.dupe(u8, initial_url);
    while (next_url) |url| {
        defer allocator.free(url);
        const body = graphGet(allocator, client, url, auth_header) catch |e| {
            try stderr.print("tw-mstodo: GET tasks error: {s}\n", .{@errorName(e)});
            break;
        };
        defer allocator.free(body);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();

        const TasksResp = struct {
            value: []MsTask,
            @"@odata.nextLink": ?[]const u8 = null,
        };
        const parsed = std.json.parseFromSlice(TasksResp, arena.allocator(), body, .{
            .ignore_unknown_fields = true,
        }) catch |e| {
            try stderr.print("tw-mstodo: parse tasks error: {s}\n", .{@errorName(e)});
            break;
        };

        for (parsed.value.value) |ms_task| {
            try emitMsTask(allocator, io, ms_task, list_name, stdout, stderr);
        }

        next_url = if (parsed.value.@"@odata.nextLink") |nl|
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
    const existing_uuid = tw.dedup.findExistingUuid(allocator, io, ms_task.id) catch |err| {
        stderr.print("tw-mstodo: dedup error: {s}\n", .{@errorName(err)}) catch {};
        return;
    };
    defer if (existing_uuid) |u| allocator.free(u);

    const priority: ?tw.Priority = if (ms_task.importance) |imp| blk: {
        if (std.mem.eql(u8, imp, "high")) break :blk .H;
        if (std.mem.eql(u8, imp, "low")) break :blk .L;
        break :blk .M;
    } else null;

    // Due date — treat as noon UTC if timezone unclear
    var due_str: ?[]const u8 = null;
    defer if (due_str) |d| allocator.free(d);
    if (ms_task.dueDateTime) |ddt| {
        const dt = ddt.dateTime;
        // "2026-06-30T12:00:00.0000000" — strip to first 19 chars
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

    try tw.importer.emit(allocator, stdout, t);
}

fn markComplete(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    auth_header: []const u8,
    source_id: []const u8,
    stderr: *std.Io.Writer,
) !void {
    // Full writeback requires storing list_id alongside source_id in the UDA.
    // For now, PATCH using a known pattern — MS Graph needs both list and task IDs.
    _ = allocator;
    _ = client;
    _ = auth_header;
    try stderr.print("tw-mstodo: writeback for {s} not fully implemented (requires list_id)\n", .{source_id});
}

fn graphGet(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    auth_header: []const u8,
) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    _ = try client.fetch(.{
        .location = .{ .url = url },
        .extra_headers = &.{
            .{ .name = "Authorization", .value = auth_header },
            .{ .name = "Accept", .value = "application/json" },
        },
        .response_writer = &aw.writer,
    });
    var body_list = aw.toArrayList();
    return body_list.toOwnedSlice(allocator) catch body_list.items;
}
