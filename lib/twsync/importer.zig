const std = @import("std");
const task = @import("task.zig");

/// Write a Task as a single line of JSON to writer.
/// Does NOT invoke `task import` — the caller pipes stdout to it.
///
/// For a task that already exists use `emitOver`: `task import` replaces the
/// whole task, so emitting only the adapter's fields wipes the user's tags,
/// scheduled date, dependencies and notes.
pub fn emit(allocator: std.mem.Allocator, writer: *std.Io.Writer, t: task.Task) !void {
    const json = try t.toJson(allocator);
    defer allocator.free(json);
    try writer.writeAll(json);
    try writer.writeByte('\n');
}

/// Emit `t` laid over an existing task's exported JSON (`existing_raw`, from
/// `dedup.Existing.raw`). With no existing task this is `emit`.
pub fn emitOver(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    t: task.Task,
    existing_raw: ?[]const u8,
) !void {
    const raw = existing_raw orelse return emit(allocator, writer, t);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const new_json = try t.toJson(arena.allocator());
    const merged = try mergeJson(arena.allocator(), raw, new_json);
    try writer.writeAll(merged);
    try writer.writeByte('\n');
}

/// Keys `task export` emits that are computed, not stored. Import must not get them.
const computed_keys = [_][]const u8{ "id", "urgency" };

/// Merge the adapter's JSON object over an existing task's exported object.
/// Every field the adapter sets wins, except `tags`, which become the union
/// (existing first). Fields the adapter does not set keep their existing value,
/// so the user's own edits survive. Allocations go into `arena`.
pub fn mergeJson(arena: std.mem.Allocator, existing_raw: []const u8, new_json: []const u8) ![]u8 {
    var base = try std.json.parseFromSliceLeaky(std.json.Value, arena, existing_raw, .{});
    const over = try std.json.parseFromSliceLeaky(std.json.Value, arena, new_json, .{});
    if (base != .object or over != .object) return error.NotAnObject;

    for (computed_keys) |k| _ = base.object.orderedRemove(k);

    var it = over.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const val = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "tags")) {
            if (base.object.get("tags")) |old| {
                if (old == .array and val == .array) {
                    var tags = old.array;
                    for (val.array.items) |nt| {
                        if (nt != .string) continue;
                        const have = for (tags.items) |ot| {
                            if (ot == .string and std.mem.eql(u8, ot.string, nt.string)) break true;
                        } else false;
                        if (!have) try tags.append(nt);
                    }
                    try base.object.put(arena, "tags", .{ .array = tags });
                    continue;
                }
            }
        }
        try base.object.put(arena, key, val);
    }
    return std.json.Stringify.valueAlloc(arena, base, .{});
}
