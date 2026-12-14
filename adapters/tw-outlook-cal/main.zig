const std = @import("std");
const tw = @import("twsync");
const graph = tw.graph;
const Io = std.Io;

const VERSION = "0.1.0";

fn printHelp(prog: []const u8, writer: *std.Io.Writer) !void {
    try writer.print(
        \\Usage: {s} [flags]
        \\
        \\  --days <n>         Lookahead window in days (default: 14)
        \\  --calendar <name>  Specific calendar (default: primary)
        \\  --help             Show this help
        \\  --version          Show version
        \\
        \\Uses the same token as tw-mstodo (run `tw-mstodo --auth` first).
        \\Required env: MSTODO_CLIENT_ID (needed to refresh the token)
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

fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var days: u32 = 14;
    var calendar_name: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--days") and i + 1 < args.len) {
            i += 1;
            days = std.fmt.parseInt(u32, args[i], 10) catch 14;
        } else if (std.mem.eql(u8, arg, "--calendar") and i + 1 < args.len) {
            i += 1;
            calendar_name = args[i];
        }
    }

    const client_id = env.get("MSTODO_CLIENT_ID") orelse {
        try stderr.print("tw-outlook-cal: MSTODO_CLIENT_ID environment variable is required\n", .{});
        return error.MissingClientId;
    };
    const tenant_id = env.get("MSTODO_TENANT_ID") orelse "consumers";

    const token_path = try graph.tokenFilePath(allocator, env);
    defer allocator.free(token_path);

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();

    var token = graph.loadToken(io, allocator, token_path) catch {
        try stderr.print("tw-outlook-cal: no token found, run: tw-mstodo --auth\n", .{});
        return error.NoToken;
    };
    defer graph.freeToken(allocator, &token);

    // Refresh like tw-mstodo does. Access tokens expire within about an hour, and
    // a timer run after that would otherwise get 401s and exit with no output.
    graph.ensureFresh(allocator, io, &client, client_id, tenant_id, token_path, &token) catch |err| {
        try stderr.print("tw-outlook-cal: token refresh failed ({s}); run: tw-mstodo --auth\n", .{@errorName(err)});
        try stderr.flush();
        return err;
    };

    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token.access_token});
    defer allocator.free(auth_header);

    // Build ISO 8601 start/end datetimes from current timestamp
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    const end_secs = now + @as(i64, days) * 86400;

    const start_ts = tw.formatTimestamp(now);
    const end_ts = tw.formatTimestamp(end_secs);

    const start_iso = try formatIso8601(allocator, &start_ts);
    defer allocator.free(start_iso);
    const end_iso = try formatIso8601(allocator, &end_ts);
    defer allocator.free(end_iso);

    const cal_path = if (calendar_name) |name|
        try resolveCalendarPath(allocator, &client, auth_header, name, stderr)
    else
        try allocator.dupe(u8, "/me/calendar");
    defer allocator.free(cal_path);

    // Graph returns times in the mailbox timezone unless asked otherwise. Ask for
    // UTC so `due` and `wait` are real instants.
    const utc_pref = [_]std.http.Header{.{ .name = "Prefer", .value = "outlook.timezone=\"UTC\"" }};

    var next_url: ?[]u8 = try std.fmt.allocPrint(
        allocator,
        "{s}{s}/calendarView?startDateTime={s}&endDateTime={s}&$top=100",
        .{ graph.GRAPH_BASE, cal_path, start_iso, end_iso },
    );

    while (next_url) |url| {
        defer allocator.free(url);
        const body = try graph.graphGetWith(allocator, &client, url, auth_header, &utc_pref, stderr);
        defer allocator.free(body);

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();

        const EventsResp = struct {
            value: []CalendarEvent,
            @"@odata.nextLink": ?[]const u8 = null,
        };
        const parsed = std.json.parseFromSliceLeaky(EventsResp, arena.allocator(), body, .{
            .ignore_unknown_fields = true,
        }) catch |e| {
            try stderr.print("tw-outlook-cal: parse error: {s}\n", .{@errorName(e)});
            try stderr.flush();
            return error.ParseError;
        };

        for (parsed.value) |event| {
            if (event.isCancelled) continue;
            try emitEvent(allocator, io, event, stdout, stderr);
        }

        next_url = if (parsed.@"@odata.nextLink") |nl|
            try allocator.dupe(u8, nl)
        else
            null;
    }
}

/// Resolve a calendar display name to its Graph path (`/me/calendars/{id}`).
/// Fails with CalendarNotFound rather than falling back to the primary calendar.
fn resolveCalendarPath(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    auth_header: []const u8,
    name: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    const body = try graph.graphGet(allocator, client, graph.GRAPH_BASE ++ "/me/calendars?$top=100", auth_header, stderr);
    defer allocator.free(body);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const CalResp = struct {
        value: []struct {
            id: []const u8,
            name: []const u8,
        },
    };
    const parsed = std.json.parseFromSliceLeaky(CalResp, arena.allocator(), body, .{
        .ignore_unknown_fields = true,
    }) catch return error.ParseError;

    for (parsed.value) |cal| {
        if (std.mem.eql(u8, cal.name, name)) {
            return std.fmt.allocPrint(allocator, "/me/calendars/{s}", .{cal.id});
        }
    }
    try stderr.print("tw-outlook-cal: no calendar named \"{s}\"\n", .{name});
    try stderr.flush();
    return error.CalendarNotFound;
}

const CalendarEvent = struct {
    id: []const u8,
    subject: []const u8,
    isAllDay: bool = false,
    isCancelled: bool = false,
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
    var existing = tw.dedup.findExisting(allocator, io, event.id) catch |err| {
        try stderr.print("tw-outlook-cal: dedup error: {s}\n", .{@errorName(err)});
        try stderr.flush();
        return err;
    };
    defer if (existing) |*e| e.deinit();
    // Completed or deleted in Taskwarrior: re-emitting would reopen it.
    if (existing) |e| if (e.isClosed()) return;
    const existing_uuid: ?[]const u8 = if (existing) |e| e.uuid else null;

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

    // Taskwarrior rejects an empty description.
    const description = if (event.subject.len > 0) event.subject else "(no subject)";

    const t = tw.Task{
        .uuid = existing_uuid,
        .description = description,
        .tags = tags[0..tag_count],
        .due = due_str,
        .wait = wait_str,
        // Own source, so the writeback hook never sends an event id to tw-mstodo.
        // Dedup matches on source_id alone, so existing events are updated, not duplicated.
        .source = "outlook",
        .source_id = event.id,
        .source_url = event.webLink,
    };

    try tw.importer.emitOver(allocator, stdout, t, if (existing) |e| e.raw else null);
}

/// Convert "YYYYMMDDTHHmmssZ" to "YYYY-MM-DDTHH:mm:ss.000Z"
fn formatIso8601(allocator: std.mem.Allocator, ts: *const [16]u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}-{s}-{s}T{s}:{s}:{s}.000Z", .{
        ts[0..4], ts[4..6], ts[6..8],
        ts[9..11], ts[11..13], ts[13..15],
    });
}
