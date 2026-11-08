//! Microsoft Graph plumbing shared by tw-mstodo and tw-outlook-cal:
//! token file load/save, refresh with refresh-token rotation, and HTTP helpers
//! that treat non-2xx responses as errors instead of parsing their bodies.
//!
//! Allocator: callers pass a GeneralPurposeAllocator or arena. Every slice a
//! function returns is owned by the caller (free with `freeToken` / `allocator.free`).

const std = @import("std");

pub const GRAPH_BASE = "https://graph.microsoft.com/v1.0";
pub const SCOPES = "Tasks.ReadWrite+Calendars.Read+offline_access";

pub const TokenData = struct {
    access_token: []const u8,
    refresh_token: ?[]const u8 = null,
    token_type: []const u8 = "Bearer",
    expires_at: i64 = 0,
};

pub const Response = struct {
    status: u16,
    /// Caller frees with the allocator passed to `request`.
    body: []u8,
};

/// `MSTODO_TOKEN_FILE`, or `$HOME/.config/tw-mstodo/token.json`.
pub fn tokenFilePath(allocator: std.mem.Allocator, env: *std.process.Environ.Map) ![]u8 {
    if (env.get("MSTODO_TOKEN_FILE")) |p| return allocator.dupe(u8, p);
    const home = env.get("HOME") orelse "/tmp";
    return std.fmt.allocPrint(allocator, "{s}/.config/tw-mstodo/token.json", .{home});
}

pub fn loadToken(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !TokenData {
    const content = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024));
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

/// Writes the token with mode 0600, creating parent directories as needed.
pub fn saveToken(io: std.Io, allocator: std.mem.Allocator, path: []const u8, token: TokenData) !void {
    if (std.fs.path.dirname(path)) |dir_path| {
        try std.Io.Dir.cwd().createDirPath(io, dir_path);
    }

    const json = try std.json.Stringify.valueAlloc(allocator, token, .{});
    defer allocator.free(json);

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = json,
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
    });
}

pub fn freeToken(allocator: std.mem.Allocator, token: *TokenData) void {
    allocator.free(token.access_token);
    if (token.refresh_token) |r| allocator.free(r);
    allocator.free(token.token_type);
}

/// The refresh token to keep after a refresh. Microsoft usually rotates it, but
/// a response without one must not erase the saved one.
pub fn keptRefreshToken(old: ?[]const u8, returned: ?[]const u8) ?[]const u8 {
    return returned orelse old;
}

/// Refresh `token` in place. On failure the token is left unchanged.
pub fn refreshToken(
    allocator: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    client_id: []const u8,
    tenant_id: []const u8,
    token: *TokenData,
) !void {
    const refresh_tok = token.refresh_token orelse return error.NoRefreshToken;

    const url = try std.fmt.allocPrint(allocator, "https://login.microsoftonline.com/{s}/oauth2/v2.0/token", .{tenant_id});
    defer allocator.free(url);

    const payload = try std.fmt.allocPrint(
        allocator,
        "client_id={s}&refresh_token={s}&grant_type=refresh_token&scope={s}",
        .{ client_id, refresh_tok, SCOPES },
    );
    defer allocator.free(payload);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/x-www-form-urlencoded" }},
        .payload = payload,
        .response_writer = &aw.writer,
    });
    if (res.status.class() != .success) return error.TokenRefreshFailed;

    // Parse from the writer's buffer; aw.deinit (above) frees it.
    const body = aw.written();

    const TokenResp = struct {
        access_token: []const u8,
        refresh_token: ?[]const u8 = null,
        expires_in: ?i64 = null,
        token_type: ?[]const u8 = null,
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(TokenResp, arena.allocator(), body, .{
        .ignore_unknown_fields = true,
    }) catch return error.TokenRefreshFailed;

    // Duplicate everything we keep before freeing the old token.
    const new_access = try allocator.dupe(u8, parsed.access_token);
    errdefer allocator.free(new_access);
    const new_refresh = if (keptRefreshToken(token.refresh_token, parsed.refresh_token)) |r|
        try allocator.dupe(u8, r)
    else
        null;
    errdefer if (new_refresh) |r| allocator.free(r);
    const new_type = try allocator.dupe(u8, parsed.token_type orelse "Bearer");

    freeToken(allocator, token);
    token.* = .{
        .access_token = new_access,
        .refresh_token = new_refresh,
        .token_type = new_type,
        .expires_at = std.Io.Timestamp.now(io, .real).toSeconds() + (parsed.expires_in orelse 3600),
    };
}

/// Refresh when the access token expires within 60 seconds, then persist it.
pub fn ensureFresh(
    allocator: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    client_id: []const u8,
    tenant_id: []const u8,
    token_path: []const u8,
    token: *TokenData,
) !void {
    if (std.Io.Timestamp.now(io, .real).toSeconds() < token.expires_at - 60) return;
    try refreshToken(allocator, io, client, client_id, tenant_id, token);
    try saveToken(io, allocator, token_path, token.*);
}

/// One authenticated Graph request. The caller decides what a status means.
pub fn request(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    method: std.http.Method,
    url: []const u8,
    auth_header: []const u8,
    payload: ?[]const u8,
    extra: []const std.http.Header,
) !Response {
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    var headers_buf: [6]std.http.Header = undefined;
    var n: usize = 0;
    headers_buf[n] = .{ .name = "Authorization", .value = auth_header };
    n += 1;
    headers_buf[n] = .{ .name = "Accept", .value = "application/json" };
    n += 1;
    if (payload != null) {
        headers_buf[n] = .{ .name = "Content-Type", .value = "application/json" };
        n += 1;
    }
    if (n + extra.len > headers_buf.len) return error.TooManyHeaders;
    for (extra) |h| {
        headers_buf[n] = h;
        n += 1;
    }

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .extra_headers = headers_buf[0..n],
        .payload = payload,
        .response_writer = &aw.writer,
    });

    // Copy out: aw.deinit (above) frees the writer's buffer.
    return .{
        .status = @intFromEnum(res.status),
        .body = try allocator.dupe(u8, aw.written()),
    };
}

/// GET that fails on non-2xx. The status and a body excerpt go to `stderr`.
pub fn graphGet(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    auth_header: []const u8,
    stderr: *std.Io.Writer,
) ![]u8 {
    return graphGetWith(allocator, client, url, auth_header, &.{}, stderr);
}

/// `graphGet` with extra request headers (for example `Prefer`).
pub fn graphGetWith(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    auth_header: []const u8,
    extra: []const std.http.Header,
    stderr: *std.Io.Writer,
) ![]u8 {
    const resp = try request(allocator, client, .GET, url, auth_header, null, extra);
    // errdefer covers every error return below, including the status check.
    errdefer allocator.free(resp.body);
    if (resp.status < 200 or resp.status >= 300) {
        try reportStatus(stderr, resp.status, resp.body);
        return error.HttpStatus;
    }
    return resp.body;
}

pub fn reportStatus(stderr: *std.Io.Writer, status: u16, body: []const u8) !void {
    const excerpt = body[0..@min(body.len, 200)];
    try stderr.print("Graph returned HTTP {d}: {s}\n", .{ status, excerpt });
    try stderr.flush();
}

/// Device-flow poll errors: keep polling, slow down, or give up.
pub const PollAction = enum { pending, slow_down, fatal };

pub fn classifyPollError(code: []const u8) PollAction {
    if (std.mem.eql(u8, code, "authorization_pending")) return .pending;
    if (std.mem.eql(u8, code, "slow_down")) return .slow_down;
    return .fatal;
}

test "keptRefreshToken keeps the old one when none is returned" {
    try std.testing.expectEqualStrings("old", keptRefreshToken("old", null).?);
    try std.testing.expectEqualStrings("new", keptRefreshToken("old", "new").?);
    try std.testing.expectEqual(@as(?[]const u8, null), keptRefreshToken(null, null));
}

test "classifyPollError" {
    try std.testing.expectEqual(PollAction.pending, classifyPollError("authorization_pending"));
    try std.testing.expectEqual(PollAction.slow_down, classifyPollError("slow_down"));
    try std.testing.expectEqual(PollAction.fatal, classifyPollError("authorization_declined"));
    try std.testing.expectEqual(PollAction.fatal, classifyPollError("expired_token"));
}
