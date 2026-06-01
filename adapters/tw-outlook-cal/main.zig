const std = @import("std");
const tw = @import("twsync");
const Io = std.Io;

const VERSION = "0.1.0";
const GRAPH_BASE = "https://graph.microsoft.com/v1.0";

fn printHelp(prog: []const u8, writer: *std.Io.Writer) !void {
    try writer.print(
        \\Usage: {s} [flags]
        \\
        \\  --days <n>         Lookahead window in days (default: 14)
        \\  --calendar <name>  Specific calendar (default: primary)
        \\  --help             Show this help
        \\  --version          Show version
        \\
        \\Uses the same token as tw-mstodo.
        \\Required env: MSTODO_CLIENT_ID
        \\Optional env: MSTODO_TOKEN_FILE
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
        stderr.print("tw-outlook-cal: error: {s}\n", .{@errorName(err)}) catch {};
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

fn freeToken(allocator: std.mem.Allocator, token: *TokenData) void {
    allocator.free(token.access_token);
    if (token.refresh_token) |r| allocator.free(r);
    allocator.free(token.token_type);
}

fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var days: u32 = 14;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--days") and i + 1 < args.len) {
            i += 1;
            days = std.fmt.parseInt(u32, args[i], 10) catch 14;
        } else if (std.mem.eql(u8, arg, "--calendar") and i + 1 < args.len) {
            i += 1;
            // Primary calendar is used by default; named calendar not yet supported
            _ = args[i];
        }
    }

    const token_path = try getTokenFilePath(allocator, env);
    defer allocator.free(token_path);

    var token = loadToken(io, allocator, token_path) catch {
        try stderr.print("tw-outlook-cal: no token found, run: tw-mstodo --auth\n", .{});
        return error.NoToken;
    };
    defer freeToken(allocator, &token);

    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token.access_token});
    defer allocator.free(auth_header);

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();

    // Build ISO 8601 start/end datetimes from current timestamp
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const end_secs = now + @as(i64, days) * 86400;

    const start_ts = tw.formatTimestamp(now);
    const end_ts = tw.formatTimestamp(end_secs);

    // Convert "YYYYMMDDTHHmmssZ" to "YYYY-MM-DDTHH:mm:ss.000Z"
    const start_iso = try formatIso8601(allocator, &start_ts);
    defer allocator.free(start_iso);
    const end_iso = try formatIso8601(allocator, &end_ts);
    defer allocator.free(end_iso);

    var next_url: ?[]u8 = try std.fmt.allocPrint(
        allocator,
        "{s}/me/calendar/calendarView?startDateTime={s}&endDateTime={s}&$top=100",
        .{ GRAPH_BASE, start_iso, end_iso },
    );

    while (next_url) |url| {
        defer allocator.free(url);
        const body = graphGet(allocator, &client, url, auth_header) catch |e| {
            try stderr.print("tw-outlook-cal: GET error: {s}\n", .{@errorName(e)});
            break;
        };
        defer allocator.free(body);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();

        const EventsResp = struct {
            value: []CalendarEvent,
            @"@odata.nextLink": ?[]const u8 = null,
        };
        const parsed = std.json.parseFromSlice(EventsResp, arena.allocator(), body, .{
            .ignore_unknown_fields = true,
        }) catch |e| {
            try stderr.print("tw-outlook-cal: parse error: {s}\n", .{@errorName(e)});
            break;
        };

        for (parsed.value.value) |event| {
            try emitEvent(allocator, io, event, stdout, stderr);
        }

        next_url = if (parsed.value.@"@odata.nextLink") |nl|
            try allocator.dupe(u8, nl)
        else
            null;
    }
}

const CalendarEvent = struct {
    id: []const u8,
    subject: []const u8,
    isAllDay: bool = false,
    start: struct {
        dateTime: []const u8,
        timeZone: ?[]const u8 = null,
    },
    webLink: ?[]const u8 = null,
    bodyPreview: ?[]const u8 = null,
};

fn emitEvent(
    allocator: std.mem.Allocator,
    io: std.Io,
    event: CalendarEvent,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const existing_uuid = tw.dedup.findExistingUuid(allocator, io, event.id) catch |err| {
        stderr.print("tw-outlook-cal: dedup error: {s}\n", .{@errorName(err)}) catch {};
        return;
    };
    defer if (existing_uuid) |u| allocator.free(u);

    // Convert event start to TW timestamp
    const start_dt = event.start.dateTime;
    var due_str: ?[]const u8 = null;
    defer if (due_str) |d| allocator.free(d);
    if (start_dt.len >= 10) {
        // "2026-06-01T10:00:00" or "2026-06-01T00:00:00"
        const date = start_dt[0..10];
        const time_part = if (start_dt.len >= 19) start_dt[11..19] else "000000";
        // Remove colons from time: "10:00:00" -> "100000"
        var time_buf: [6]u8 = undefined;
        var ti: usize = 0;
        for (time_part) |c| {
            if (c != ':' and ti < 6) {
                time_buf[ti] = c;
                ti += 1;
            }
        }
        due_str = try std.fmt.allocPrint(allocator, "{s}{s}{s}T{s}Z", .{
            date[0..4], date[5..7], date[8..10],
            time_buf[0..6],
        });
    }

    // Wait = start - 1 hour
    var wait_str: ?[]const u8 = null;
    defer if (wait_str) |w| allocator.free(w);
    if (due_str) |due| {
        const epoch = tw.parseTimestamp(due);
        if (epoch > 3600) {
            const wait_ts = tw.formatTimestamp(epoch - 3600);
            wait_str = try allocator.dupe(u8, &wait_ts);
        }
    }

    // Build tags
    var tags: [2][]const u8 = undefined;
    var tag_count: usize = 1;
    tags[0] = "calendar";
    if (event.isAllDay) {
        tags[1] = "allday";
        tag_count = 2;
    }

    const t = tw.Task{
        .uuid = existing_uuid,
        .description = event.subject,
        .tags = tags[0..tag_count],
        .due = due_str,
        .wait = wait_str,
        .source = "mstodo",
        .source_id = event.id,
        .source_url = event.webLink,
    };

    try tw.importer.emit(allocator, stdout, t);
}

/// Convert "YYYYMMDDTHHmmssZ" to "YYYY-MM-DDTHH:mm:ss.000Z"
fn formatIso8601(allocator: std.mem.Allocator, ts: *const [16]u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}-{s}-{s}T{s}:{s}:{s}.000Z", .{
        ts[0..4], ts[4..6], ts[6..8],
        ts[9..11], ts[11..13], ts[13..15],
    });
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
