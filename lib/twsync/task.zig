const std = @import("std");

pub const dedup = @import("dedup.zig");
pub const importer = @import("importer.zig");
pub const graph = @import("graph.zig");

pub const Status = enum { pending, completed, deleted, waiting, recurring };
pub const Priority = enum { H, M, L };

pub const Annotation = struct {
    entry: []const u8,
    description: []const u8,
};

pub const Task = struct {
    uuid: ?[]const u8 = null,
    description: []const u8,
    status: Status = .pending,
    priority: ?Priority = null,
    project: ?[]const u8 = null,
    tags: ?[][]const u8 = null,
    due: ?[]const u8 = null,
    wait: ?[]const u8 = null,
    entry: ?[]const u8 = null,
    annotations: ?[]Annotation = null,
    // UDA fields — serialized with exact UDA key names
    source: ?[]const u8 = null,
    source_id: ?[]const u8 = null,
    source_url: ?[]const u8 = null,
    gh_repo: ?[]const u8 = null,
    // tw-ninja billing fields: total logged seconds across closed time_log entries,
    // and the Invoice Ninja client name.
    ninja_secs: ?i64 = null,
    client: ?[]const u8 = null,

    pub fn toJson(self: Task, allocator: std.mem.Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(allocator, self, .{
            .emit_null_optional_fields = false,
        });
    }

    // Caller must use an arena allocator; returned Task's slices are owned by it.
    pub fn fromJson(allocator: std.mem.Allocator, json_str: []const u8) !Task {
        return std.json.parseFromSliceLeaky(Task, allocator, json_str, .{
            .ignore_unknown_fields = true,
        });
    }
};

/// Merge annotations for an existing task. `task import` replaces the whole
/// annotation set, so the adapter must send back the user's own notes. Keeps
/// every existing annotation whose text does not start with `owned_prefix`
/// (the adapter's own, rewritten each run) and appends `fresh`.
pub fn mergeAnnotations(
    arena: std.mem.Allocator,
    existing: []const Annotation,
    owned_prefix: []const u8,
    fresh: []const Annotation,
) ![]Annotation {
    var out: std.ArrayList(Annotation) = .empty;
    for (existing) |a| {
        if (!std.mem.startsWith(u8, a.description, owned_prefix)) try out.append(arena, a);
    }
    try out.appendSlice(arena, fresh);
    return out.toOwnedSlice(arena);
}

/// "2024-01-02T03:04:05Z" (ISO 8601, UTC, as GitHub returns it) to
/// "20240102T030405Z". Returns null for anything shorter or not UTC-shaped.
pub fn isoToTimestamp(iso: []const u8) ?[16]u8 {
    if (iso.len < 19 or iso[4] != '-' or iso[7] != '-' or iso[10] != 'T' or iso[13] != ':' or iso[16] != ':') return null;
    var buf: [16]u8 = undefined;
    @memcpy(buf[0..4], iso[0..4]);
    @memcpy(buf[4..6], iso[5..7]);
    @memcpy(buf[6..8], iso[8..10]);
    buf[8] = 'T';
    @memcpy(buf[9..11], iso[11..13]);
    @memcpy(buf[11..13], iso[14..16]);
    @memcpy(buf[13..15], iso[17..19]);
    buf[15] = 'Z';
    for (buf, 0..) |c, i| {
        if (i == 8 or i == 15) continue;
        if (!std.ascii.isDigit(c)) return null;
    }
    return buf;
}

/// The longest prefix of `s` that is at most `max` bytes and does not split a
/// UTF-8 sequence.
pub fn truncateUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    // Back up over continuation bytes (10xxxxxx) to a sequence start.
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// Convert Unix epoch seconds to Taskwarrior's "YYYYMMDDTHHmmssZ" format.
pub fn formatTimestamp(epoch_secs: i64) [16]u8 {
    var buf: [16]u8 = undefined;
    const s_u: u64 = if (epoch_secs < 0) 0 else @intCast(epoch_secs);

    const ss = s_u % 60;
    const mm = (s_u / 60) % 60;
    const hh = (s_u / 3600) % 24;
    var days = s_u / 86400;

    var year: u32 = 1970;
    while (true) {
        const diy: u64 = if (isLeapYear(year)) 366 else 365;
        if (days < diy) break;
        days -= diy;
        year += 1;
    }

    const feb: u64 = if (isLeapYear(year)) 29 else 28;
    const month_lens = [12]u64{ 31, feb, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    var month: u8 = 1;
    for (month_lens) |ml| {
        if (days < ml) break;
        days -= ml;
        month += 1;
    }
    const day: u8 = @intCast(days + 1);

    _ = std.fmt.bufPrint(&buf, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        year, month, day, hh, mm, ss,
    }) catch unreachable;
    return buf;
}

/// Parse a Taskwarrior "YYYYMMDDTHHmmssZ" or "YYYY-MM-DD" string to epoch seconds.
/// Returns 0 on parse failure.
pub fn parseTimestamp(ts: []const u8) i64 {
    if (ts.len == 16) {
        // YYYYMMDDTHHmmssZ
        const year = std.fmt.parseInt(u32, ts[0..4], 10) catch return 0;
        const month = std.fmt.parseInt(u8, ts[4..6], 10) catch return 0;
        const day = std.fmt.parseInt(u8, ts[6..8], 10) catch return 0;
        const hh = std.fmt.parseInt(u8, ts[9..11], 10) catch return 0;
        const mm_t = std.fmt.parseInt(u8, ts[11..13], 10) catch return 0;
        const ss = std.fmt.parseInt(u8, ts[13..15], 10) catch return 0;
        return dateToEpoch(year, month, day, hh, mm_t, ss);
    } else if (ts.len == 10) {
        // YYYY-MM-DD
        const year = std.fmt.parseInt(u32, ts[0..4], 10) catch return 0;
        const month = std.fmt.parseInt(u8, ts[5..7], 10) catch return 0;
        const day = std.fmt.parseInt(u8, ts[8..10], 10) catch return 0;
        return dateToEpoch(year, month, day, 12, 0, 0);
    }
    return 0;
}

fn dateToEpoch(year: u32, month: u8, day: u8, hh: u8, mm: u8, ss: u8) i64 {
    var days: i64 = 0;
    var y: u32 = 1970;
    while (y < year) : (y += 1) {
        days += if (isLeapYear(y)) 366 else 365;
    }
    const feb: u8 = if (isLeapYear(year)) 29 else 28;
    const ml = [12]u8{ 31, feb, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    var mo: u8 = 1;
    while (mo < month) : (mo += 1) {
        days += ml[mo - 1];
    }
    days += @as(i64, day) - 1;
    return days * 86400 + @as(i64, hh) * 3600 + @as(i64, mm) * 60 + ss;
}

fn isLeapYear(year: u32) bool {
    return (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
}

test "formatTimestamp epoch zero" {
    const ts = formatTimestamp(0);
    try std.testing.expectEqualStrings("19700101T000000Z", &ts);
}

test "formatTimestamp known date" {
    // 2026-06-01T12:00:00Z
    const ts = formatTimestamp(1780315200);
    _ = ts; // just checks it doesn't crash
}
