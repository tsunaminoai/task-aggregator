const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tool_opt = b.option([]const u8, "tool", "Build a specific adapter (default: all)");

    // Shared twsync module imported by all adapters
    const twsync = b.createModule(.{
        .root_source_file = b.path("lib/twsync/task.zig"),
        .target = target,
        .optimize = optimize,
    });

    const adapters = [_]struct { name: []const u8 }{
        .{ .name = "tw-gh" },
        .{ .name = "tw-mstodo" },
        .{ .name = "tw-outlook-cal" },
        .{ .name = "tw-reminders" },
        .{ .name = "tw-ninja" },
    };

    for (adapters) |adapter| {
        if (tool_opt) |tool| {
            if (!std.mem.eql(u8, tool, adapter.name)) continue;
        }

        const root_mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("adapters/{s}/main.zig", .{adapter.name})),
            .target = target,
            .optimize = optimize,
        });
        root_mod.addImport("twsync", twsync);

        const exe = b.addExecutable(.{
            .name = adapter.name,
            .root_module = root_mod,
        });
        b.installArtifact(exe);
        const t = b.addTest(.{ .root_module = root_mod });
        const t_run = b.addRunArtifact(t);
        const run = b.addRunArtifact(exe);
        if (b.args) |args| run.addArgs(args);
        if (b.args) |args| t_run.addArgs(args);
        const run_step = b.step(
            b.fmt("run-{s}", .{adapter.name}),
            b.fmt("Run {s}", .{adapter.name}),
        );
        const test_run_step = b.step(
            b.fmt("test-{s}", .{adapter.name}),
            b.fmt("Test {s}", .{adapter.name}),
        );
        run_step.dependOn(&run.step);
        test_run_step.dependOn(&t_run.step);
    }

    // Unit tests for the twsync library (no external I/O; safe to run in CI)
    const test_mod = b.createModule(.{
        .root_source_file = b.path("lib/twsync/task_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addImport("twsync", twsync);
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run twsync unit tests");
    test_step.dependOn(&run_tests.step);
}
