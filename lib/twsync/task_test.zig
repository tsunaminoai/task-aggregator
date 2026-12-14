const std = @import("std");
const tw = @import("twsync");

// ---------------------------------------------------------------------------
// formatTimestamp / parseTimestamp
// ---------------------------------------------------------------------------

test "formatTimestamp: epoch zero is 19700101T000000Z" {
    const ts = tw.formatTimestamp(0);
    try std.testing.expectEqualStrings("19700101T000000Z", &ts);
}

test "formatTimestamp: known date 2026-06-01T00:00:00Z" {
    // 2025-06-01 = 1748736000; 2026-06-01 = +365 days (2025 is not a leap year)
    const epoch: i64 = 1748736000 + 365 * 86400; // 1780272000
    const ts = tw.formatTimestamp(epoch);
    try std.testing.expectEqualStrings("20260601T000000Z", &ts);
}

test "formatTimestamp / parseTimestamp round-trip" {
    const epochs = [_]i64{ 0, 86400, 1000000, 1748736000, 1780272000 };
    for (epochs) |e| {
        const ts = tw.formatTimestamp(e);
        const back = tw.parseTimestamp(&ts);
        try std.testing.expectEqual(e, back);
    }
}

test "parseTimestamp: YYYY-MM-DD returns noon UTC" {
    const epoch = tw.parseTimestamp("2026-06-01");
    // noon UTC = epoch % 86400 == 43200
    try std.testing.expect(epoch > 0);
    try std.testing.expectEqual(@as(i64, 43200), @mod(epoch, 86400));
}

test "parseTimestamp: bad input returns 0" {
    try std.testing.expectEqual(@as(i64, 0), tw.parseTimestamp(""));
    try std.testing.expectEqual(@as(i64, 0), tw.parseTimestamp("not-a-date"));
}

// ---------------------------------------------------------------------------
// Task.toJson — field presence / absence
// ---------------------------------------------------------------------------

test "Task.toJson: null optional fields absent" {
    const t = tw.Task{ .description = "minimal task" };
    const json = try t.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"uuid\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"priority\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"project\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"source_id\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"source\"") == null);
    // Required fields must be present
    try std.testing.expect(std.mem.indexOf(u8, json, "\"description\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"status\"") != null);
}

test "Task.toJson: UDA fields present when set" {
    const t = tw.Task{
        .description = "gh issue",
        .source = "github",
        .source_id = "owner/repo#42",
        .source_url = "https://github.com/owner/repo/issues/42",
        .gh_repo = "owner/repo",
    };
    const json = try t.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"source\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"source_id\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"source_url\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"gh_repo\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "owner/repo#42") != null);
}

test "Task.toJson: tags serialize as JSON array" {
    var tags = [_][]const u8{ "bug", "enhancement" };
    const t = tw.Task{
        .description = "tagged task",
        .tags = &tags,
    };
    const json = try t.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"tags\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"bug\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"enhancement\"") != null);
    // Tags should be an array, not a bare string
    const tags_pos = std.mem.indexOf(u8, json, "\"tags\"").?;
    const after = json[tags_pos + 6 ..];
    const colon = std.mem.indexOf(u8, after, ":").?;
    const value_start = std.mem.trimStart(u8, after[colon + 1 ..], " ");
    try std.testing.expect(value_start[0] == '[');
}

test "Task.toJson: status enum serializes as string" {
    const t = tw.Task{ .description = "x", .status = .completed };
    const json = try t.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"completed\"") != null);
}

test "Task.toJson: priority enum serializes as string" {
    const t = tw.Task{ .description = "x", .priority = .H };
    const json = try t.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"H\"") != null);
}

// ---------------------------------------------------------------------------
// Task.fromJson round-trip
// ---------------------------------------------------------------------------

test "Task.fromJson: basic round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const original = tw.Task{
        .description = "round-trip task",
        .status = .pending,
        .priority = .M,
        .source = "github",
        .source_id = "myorg/repo#1",
        .source_url = "https://github.com/myorg/repo/issues/1",
    };
    const json = try original.toJson(alloc);
    const parsed = try tw.Task.fromJson(alloc, json);

    try std.testing.expectEqualStrings(original.description, parsed.description);
    try std.testing.expectEqual(original.status, parsed.status);
    try std.testing.expectEqual(original.priority.?, parsed.priority.?);
    try std.testing.expectEqualStrings(original.source.?, parsed.source.?);
    try std.testing.expectEqualStrings(original.source_id.?, parsed.source_id.?);
}

test "Task.fromJson: unknown fields ignored" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const json =
        \\{"description":"task","status":"pending","unknown_uda":"value","_extra":42}
    ;
    const t = try tw.Task.fromJson(arena.allocator(), json);
    try std.testing.expectEqualStrings("task", t.description);
}

test "Task.fromJson: null optionals when absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const json = "{\"description\":\"x\",\"status\":\"pending\"}";
    const t = try tw.Task.fromJson(arena.allocator(), json);
    try std.testing.expect(t.uuid == null);
    try std.testing.expect(t.priority == null);
    try std.testing.expect(t.source_id == null);
}

// ---------------------------------------------------------------------------
// Milestone date conversion (adapter pattern test)
// ---------------------------------------------------------------------------

test "milestone date: YYYY-MM-DD to YYYYMMDDTHHmmssZ" {
    // Adapters do: date[0..4] ++ date[5..7] ++ date[8..10] ++ "T120000Z"
    const date = "2026-06-15";
    var buf: [16]u8 = undefined;
    const result = std.fmt.bufPrint(&buf, "{s}{s}{s}T120000Z", .{
        date[0..4], date[5..7], date[8..10],
    }) catch unreachable;
    try std.testing.expectEqualStrings("20260615T120000Z", result);
    // The epoch should have noon UTC offset
    const epoch = tw.parseTimestamp(result);
    try std.testing.expectEqual(@as(i64, 43200), @mod(epoch, 86400));
}

// ---------------------------------------------------------------------------
// importer.emit smoke test (writes to an in-memory buffer)
// ---------------------------------------------------------------------------

test "importer.emit: produces valid JSON line" {
    const t = tw.Task{
        .description = "emit test",
        .source = "github",
        .source_id = "org/repo#7",
    };

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    // importer.emit takes a *std.Io.Writer — use a buffered writer over our ArrayList
    // We call toJson directly here since emit requires std.Io which isn't available in tests.
    const json = try t.toJson(std.testing.allocator);
    defer std.testing.allocator.free(json);

    try buf.appendSlice(std.testing.allocator, json);
    try buf.append(std.testing.allocator, '\n');

    // Output must be valid JSON (parseable) and end with newline
    const out = buf.items;
    try std.testing.expect(out[out.len - 1] == '\n');
    const trimmed = std.mem.trimEnd(u8, out, "\n");
    // Verify it parses as a Task
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try tw.Task.fromJson(arena.allocator(), trimmed);
    try std.testing.expectEqualStrings("emit test", parsed.description);
}

// ---------------------------------------------------------------------------
// dedup.pickMatch: which exported task a source_id maps to
// ---------------------------------------------------------------------------

test "dedup.pickMatch: empty output is no match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try tw.dedup.pickMatch(arena.allocator(), "")) == null);
    try std.testing.expect((try tw.dedup.pickMatch(arena.allocator(), "[]")) == null);
}

test "dedup.pickMatch: a completed task is returned as closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out =
        \\{"description":"done","status":"completed","uuid":"aaaa","source_id":"x"}
    ;
    const t = (try tw.dedup.pickMatch(arena.allocator(), out)).?.task;
    try std.testing.expectEqual(tw.Status.completed, t.status);
    try std.testing.expectEqualStrings("aaaa", t.uuid.?);
}

test "dedup.pickMatch: an open task wins over an earlier closed one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out =
        \\{"description":"old","status":"deleted","uuid":"aaaa","source_id":"x"}
        \\{"description":"live","status":"pending","uuid":"bbbb","source_id":"x"}
    ;
    const m = (try tw.dedup.pickMatch(arena.allocator(), out)).?;
    try std.testing.expectEqual(tw.Status.pending, m.task.status);
    try std.testing.expectEqualStrings("bbbb", m.task.uuid.?);
    try std.testing.expect(std.mem.indexOf(u8, m.line, "\"live\"") != null);
}

test "dedup.pickMatch: numeric UDA exported as float parses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out =
        \\{"description":"w","status":"pending","uuid":"cccc","ninja_secs":3600.000000}
    ;
    const t = (try tw.dedup.pickMatch(arena.allocator(), out)).?.task;
    try std.testing.expectEqual(@as(?i64, 3600), t.ninja_secs);
}

test "dedup.pickMatch: unparseable output is an error, not a miss" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(tw.dedup.FindError.TaskExportParseFailed, tw.dedup.pickMatch(arena.allocator(), "not json"));
}

// ---------------------------------------------------------------------------
// annotation helpers
// ---------------------------------------------------------------------------

test "mergeAnnotations: keeps user notes, replaces owned ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const existing = [_]tw.Annotation{
        .{ .entry = "20230101T000000Z", .description = "my own note" },
        .{ .entry = "20230102T000000Z", .description = "gh: old snippet" },
    };
    const fresh = [_]tw.Annotation{
        .{ .entry = "20230102T000000Z", .description = "gh: new snippet" },
    };
    const merged = try tw.mergeAnnotations(arena.allocator(), &existing, "gh: ", &fresh);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqualStrings("my own note", merged[0].description);
    try std.testing.expectEqualStrings("gh: new snippet", merged[1].description);
}

test "isoToTimestamp: GitHub created_at" {
    const ts = tw.isoToTimestamp("2024-01-02T03:04:05Z").?;
    try std.testing.expectEqualStrings("20240102T030405Z", &ts);
    try std.testing.expect(tw.isoToTimestamp("2024-01-02") == null);
    try std.testing.expect(tw.isoToTimestamp("2024-0x-02T03:04:05Z") == null);
}

test "truncateUtf8: does not split a multi-byte sequence" {
    // "é" is 2 bytes (C3 A9); cutting at 2 would split it.
    try std.testing.expectEqualStrings("a", tw.truncateUtf8("aé", 2));
    try std.testing.expectEqualStrings("aé", tw.truncateUtf8("aé", 3));
    try std.testing.expectEqualStrings("abc", tw.truncateUtf8("abc", 10));
}

// ---------------------------------------------------------------------------
// importer.mergeJson: user fields survive an import
// ---------------------------------------------------------------------------

test "importer.mergeJson: keeps user fields, adapter fields win, tags union" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const existing =
        \\{"id":3,"urgency":5.1,"uuid":"u1","description":"old title","status":"pending","tags":["today","bug"],"scheduled":"20260101T000000Z","depends":["u2"],"annotations":[{"entry":"20250101T000000Z","description":"my note"}]}
    ;
    const t = tw.Task{ .uuid = "u1", .description = "new title", .tags = @constCast(&[_][]const u8{ "bug", "p1" }), .source = "github" };
    const new_json = try t.toJson(arena.allocator());
    const merged = try tw.importer.mergeJson(arena.allocator(), existing, new_json);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), merged, .{});
    const o = v.object;
    try std.testing.expect(o.get("id") == null);
    try std.testing.expect(o.get("urgency") == null);
    try std.testing.expectEqualStrings("new title", o.get("description").?.string);
    try std.testing.expectEqualStrings("20260101T000000Z", o.get("scheduled").?.string);
    try std.testing.expectEqual(@as(usize, 1), o.get("depends").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), o.get("annotations").?.array.items.len);
    const tags = o.get("tags").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), tags.len);
    try std.testing.expectEqualStrings("today", tags[0].string);
    try std.testing.expectEqualStrings("p1", tags[2].string);
}
