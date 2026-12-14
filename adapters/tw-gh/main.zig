const std = @import("std");
const Io = std.Io;

const tw = @import("twsync");

const VERSION = "0.1.0";

fn printHelp(prog: []const u8, writer: *std.Io.Writer) !void {
    try writer.print(
        \\Usage: {s} [flags]
        \\
        \\  --org <name>        Fetch all repos in org (repeatable)
        \\  --repo <owner/name> Fetch a specific repo (repeatable)
        \\  --label <label>     Filter by label (repeatable, OR logic)
        \\  --assignee <login>  Filter by assignee
        \\  --since <date>      ISO date filter on updated_at
        \\  --state <state>     open|closed|all (default: open)
        \\  --project <prefix>  Taskwarrior project prefix
        \\  --help              Show this help
        \\  --version           Show version
        \\
        \\Required env: GH_TOKEN
        \\Optional env: GH_API_URL (default: https://api.github.com)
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
        stderr.print("tw-gh: error: {s}\n", .{@errorName(err)}) catch {};
        stderr.flush() catch {};
        std.process.exit(1);
    };
    try stdout.flush();
    try stderr.flush();
}

const Opts = struct {
    orgs: std.ArrayList([]const u8),
    repos: std.ArrayList([]const u8),
    labels: std.ArrayList([]const u8),
    assignee: ?[]const u8 = null,
    since: ?[]const u8 = null,
    state: []const u8 = "open",
    project: ?[]const u8 = null,
};

fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const token = env.get("GH_TOKEN") orelse {
        try stderr.print("tw-gh: GH_TOKEN environment variable is required\n", .{});
        return error.MissingToken;
    };
    const api_url = env.get("GH_API_URL") orelse "https://api.github.com";

    var opts = Opts{
        .orgs = .empty,
        .repos = .empty,
        .labels = .empty,
    };
    defer opts.orgs.deinit(allocator);
    defer opts.repos.deinit(allocator);
    defer opts.labels.deinit(allocator);

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--org") and i + 1 < args.len) {
            i += 1;
            try opts.orgs.append(allocator, args[i]);
        } else if (std.mem.eql(u8, arg, "--repo") and i + 1 < args.len) {
            i += 1;
            try opts.repos.append(allocator, args[i]);
        } else if (std.mem.eql(u8, arg, "--label") and i + 1 < args.len) {
            i += 1;
            try opts.labels.append(allocator, args[i]);
        } else if (std.mem.eql(u8, arg, "--assignee") and i + 1 < args.len) {
            i += 1;
            opts.assignee = args[i];
        } else if (std.mem.eql(u8, arg, "--since") and i + 1 < args.len) {
            i += 1;
            opts.since = args[i];
        } else if (std.mem.eql(u8, arg, "--state") and i + 1 < args.len) {
            i += 1;
            opts.state = args[i];
        } else if (std.mem.eql(u8, arg, "--project") and i + 1 < args.len) {
            i += 1;
            opts.project = args[i];
        }
    }

    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token});
    defer allocator.free(auth_header);

    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();

    // Fetch repos for each org
    for (opts.orgs.items) |org| {
        var page_url: ?[]u8 = try std.fmt.allocPrint(
            allocator,
            "{s}/orgs/{s}/repos?per_page=100&type=all",
            .{ api_url, org },
        );
        while (page_url) |url| {
            const result = try httpGet(allocator, &client, url, auth_header);
            allocator.free(url);
            defer allocator.free(result.body);

            if (result.status != .ok) {
                try stderr.print("tw-gh: GET repos failed: {}\n", .{result.status});
                page_url = result.link_next;
                continue;
            }

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const repos = parseRepos(arena.allocator(), result.body) catch |e| {
                try stderr.print("tw-gh: parse repos error: {s}\n", .{@errorName(e)});
                page_url = result.link_next;
                continue;
            };
            for (repos) |repo| {
                const project = opts.project orelse org;
                try fetchIssues(allocator, io, &client, api_url, auth_header, repo, project, &opts, stdout, stderr);
            }
            page_url = result.link_next;
        }
    }

    // Fetch explicitly specified repos
    for (opts.repos.items) |repo_spec| {
        const project = opts.project orelse blk: {
            if (std.mem.indexOfScalar(u8, repo_spec, '/')) |slash| {
                break :blk repo_spec[0..slash];
            }
            break :blk repo_spec;
        };
        try fetchIssues(allocator, io, &client, api_url, auth_header, repo_spec, project, &opts, stdout, stderr);
    }
}

const GithubRepo = struct {
    full_name: []const u8,
};

fn parseRepos(allocator: std.mem.Allocator, body: []const u8) ![][]const u8 {
    const parsed = try std.json.parseFromSlice([]GithubRepo, allocator, body, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    var names = try allocator.alloc([]const u8, parsed.value.len);
    for (parsed.value, 0..) |r, idx| {
        names[idx] = try allocator.dupe(u8, r.full_name);
    }
    return names;
}

const GithubIssue = struct {
    number: u64,
    title: []const u8,
    html_url: []const u8,
    body: ?[]const u8 = null,
    labels: []struct { name: []const u8 } = &.{},
    milestone: ?struct { due_on: ?[]const u8 = null } = null,
    state: []const u8,
    pull_request: ?struct { url: ?[]const u8 = null } = null,
    created_at: ?[]const u8 = null,
};

/// Annotations starting with this are owned by tw-gh and rewritten each run.
const GH_PREFIX = "gh: ";
const GH_SNIPPET_MAX = 200;

fn fetchIssues(
    allocator: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    api_url: []const u8,
    auth_header: []const u8,
    repo: []const u8,
    project: []const u8,
    opts: *const Opts,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    var url_buf: [2048]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&url_buf, "{s}/repos/{s}/issues?state={s}&per_page=100", .{
        api_url, repo, opts.state,
    });

    var extra_buf: std.ArrayList(u8) = .empty;
    defer extra_buf.deinit(allocator);
    try extra_buf.appendSlice(allocator, base_url);
    if (opts.assignee) |a| {
        const s = try std.fmt.allocPrint(allocator, "&assignee={s}", .{a});
        defer allocator.free(s);
        try extra_buf.appendSlice(allocator, s);
    }
    if (opts.since) |s| {
        const ss = try std.fmt.allocPrint(allocator, "&since={s}", .{s});
        defer allocator.free(ss);
        try extra_buf.appendSlice(allocator, ss);
    }

    var page_url: ?[]u8 = try allocator.dupe(u8, extra_buf.items);
    while (page_url) |url| {
        const result = try httpGet(allocator, client, url, auth_header);
        allocator.free(url);
        defer allocator.free(result.body);

        // Check rate limit
        if (result.rate_remaining != null and result.rate_remaining.? < 10) {
            try stderr.print("tw-gh: rate limit low, sleeping 60s\n", .{});
            try std.Io.sleep(io, .{ .nanoseconds = 60 * std.time.ns_per_s }, .real);
        }

        if (result.status != .ok) {
            try stderr.print("tw-gh: GET issues failed for {s}: {}\n", .{ repo, result.status });
            page_url = result.link_next;
            continue;
        }

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const issues = std.json.parseFromSlice([]GithubIssue, arena.allocator(), result.body, .{
            .ignore_unknown_fields = true,
        }) catch |e| {
            try stderr.print("tw-gh: parse issues error: {s}\n", .{@errorName(e)});
            page_url = result.link_next;
            continue;
        };

        for (issues.value) |issue| {
            // Skip pull requests
            if (issue.pull_request != null) continue;
            // Apply label filter
            if (opts.labels.items.len > 0) {
                var matched = false;
                for (issue.labels) |lbl| {
                    for (opts.labels.items) |wanted| {
                        if (std.mem.eql(u8, lbl.name, wanted)) {
                            matched = true;
                            break;
                        }
                    }
                    if (matched) break;
                }
                if (!matched) continue;
            }
            const repo_name = repo[(std.mem.lastIndexOfScalar(u8, repo, '/') orelse 0) + 1 ..];
            const pro = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ project, repo_name });
            defer allocator.free(pro);

            try emitIssue(allocator, io, issue, repo, pro, stdout, stderr);
        }
        page_url = result.link_next;
    }
}

fn emitIssue(
    allocator: std.mem.Allocator,
    io: std.Io,
    issue: GithubIssue,
    repo: []const u8,
    project: []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    const source_id = try std.fmt.allocPrint(allocator, "{s}#{d}", .{ repo, issue.number });
    defer allocator.free(source_id);

    var existing = tw.dedup.findExisting(allocator, io, source_id) catch |err| {
        try stderr.print("tw-gh: dedup error for {s}: {s}\n", .{ source_id, @errorName(err) });
        return;
    };
    defer if (existing) |*e| e.deinit();
    // Completed or deleted in Taskwarrior: re-emitting would reopen it.
    if (existing) |e| if (e.isClosed()) return;
    const existing_uuid: ?[]const u8 = if (existing) |e| e.uuid else null;
    const existing_anns: []const tw.Annotation = if (existing) |e| e.annotations else &.{};

    // Per-emit allocations below live in one arena.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Build tags from labels, replacing spaces with _
    var tags_list: std.ArrayList([]const u8) = .empty;
    defer {
        for (tags_list.items) |t| allocator.free(t);
        tags_list.deinit(allocator);
    }
    for (issue.labels) |lbl| {
        const tag = try std.mem.replaceOwned(u8, allocator, lbl.name, " ", "_");
        try tags_list.append(allocator, tag);
    }

    // Body snippet as a "gh: " annotation keyed on the issue's creation time, so
    // it updates in place. task import replaces the whole annotation set, so the
    // user's own notes are merged back in.
    var fresh: []const tw.Annotation = &.{};
    const body_text = issue.body orelse "";
    if (body_text.len > 0) {
        const snippet = try arena.dupe(u8, tw.truncateUtf8(body_text, GH_SNIPPET_MAX));
        for (snippet) |*c| {
            if (c.* == '\n' or c.* == '\r') c.* = ' ';
        }
        const entry_ts = tw.isoToTimestamp(issue.created_at orelse "") orelse
            tw.formatTimestamp(std.Io.Timestamp.now(io, .real).toSeconds());
        const one = try arena.alloc(tw.Annotation, 1);
        one[0] = .{
            .entry = try arena.dupe(u8, &entry_ts),
            .description = try std.fmt.allocPrint(arena, "{s}{s}", .{ GH_PREFIX, snippet }),
        };
        fresh = one;
    }
    const merged = try tw.mergeAnnotations(arena, existing_anns, GH_PREFIX, fresh);
    const annotations: ?[]tw.Annotation = if (merged.len > 0 or existing_anns.len > 0) merged else null;

    // Due date from milestone
    var due_str: ?[]const u8 = null;
    defer if (due_str) |d| allocator.free(d);
    if (issue.milestone) |ms| {
        if (ms.due_on) |due_on| {
            // "YYYY-MM-DD" → "YYYYMMDDTHHmmssZ" (noon UTC)
            if (due_on.len >= 10) {
                due_str = try std.fmt.allocPrint(allocator, "{s}{s}{s}T120000Z", .{
                    due_on[0..4], due_on[5..7], due_on[8..10],
                });
            }
        }
    }

    const t = tw.Task{
        .uuid = existing_uuid,
        .description = issue.title,
        .project = project,
        .tags = if (tags_list.items.len > 0) tags_list.items else null,
        .due = due_str,
        .annotations = annotations,
        .source = "github",
        .source_id = source_id,
        .source_url = issue.html_url,
        .gh_repo = repo,
    };

    try tw.importer.emitOver(allocator, stdout, t, if (existing) |e| e.raw else null);
}

const HttpResult = struct {
    status: std.http.Status,
    body: []u8,
    link_next: ?[]u8 = null,
    rate_remaining: ?u32 = null,
};

fn httpGet(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    auth_header: []const u8,
) !HttpResult {
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .extra_headers = &.{
            .{ .name = "Authorization", .value = auth_header },
            .{ .name = "Accept", .value = "application/vnd.github+json" },
            .{ .name = "X-GitHub-Api-Version", .value = "2022-11-28" },
            .{ .name = "User-Agent", .value = "tw-gh/0.1.0" },
        },
    });
    defer req.deinit();
    try req.sendBodiless();

    var redirect_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);

    var link_next: ?[]u8 = null;
    var rate_remaining: ?u32 = null;
    var it = response.head.iterateHeaders();
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "link")) {
            link_next = try parseLinkNext(allocator, h.value);
        } else if (std.ascii.eqlIgnoreCase(h.name, "x-ratelimit-remaining")) {
            rate_remaining = std.fmt.parseInt(u32, std.mem.trim(u8, h.value, " "), 10) catch null;
        }
    }

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    var transfer_buf: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var decompress_buf: [64 * 1024]u8 = undefined;
    const body_reader = response.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
    _ = try body_reader.streamRemaining(&aw.writer);
    var body_list = aw.toArrayList();

    return .{
        .status = response.head.status,
        .body = body_list.toOwnedSlice(allocator) catch body_list.items,
        .link_next = link_next,
        .rate_remaining = rate_remaining,
    };
}

/// Parse the `rel="next"` URL from a Link header value.
fn parseLinkNext(allocator: std.mem.Allocator, link_header: []const u8) !?[]u8 {
    var it = std.mem.splitSequence(u8, link_header, ",");
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " ");
        if (std.mem.indexOf(u8, trimmed, "rel=\"next\"") == null) continue;
        const lt = std.mem.indexOf(u8, trimmed, "<") orelse continue;
        const gt = std.mem.indexOf(u8, trimmed, ">") orelse continue;
        if (gt <= lt + 1) continue;
        return try allocator.dupe(u8, trimmed[lt + 1 .. gt]);
    }
    return null;
}
