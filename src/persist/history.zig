const std = @import("std");
const iface = @import("kernelInterface");
const fs = @import("../util/fs.zig");
const time_util = @import("../util/time.zig");

pub const Allocator = std.mem.Allocator;

pub const file_name = "history.jsonl";
const max_history_bytes = 16 * 1024 * 1024;

pub fn append(a: Allocator, state_dir: []const u8, event: iface.Event) !void {
    try fs.ensureDir(state_dir);
    const path = try fs.join(a, &.{ state_dir, file_name });
    const line = try std.json.stringifyAlloc(a, event, .{});
    const file = std.fs.cwd().createFile(path, .{ .truncate = false }) catch |err| return @import("../util/errors.zig").fromFsError(err);
    defer file.close();
    file.seekFromEnd(0) catch {};
    try file.writeAll(line);
    try file.writeAll("\n");
}

fn readAll(a: Allocator, state_dir: []const u8) ![]const u8 {
    const path = try fs.join(a, &.{ state_dir, file_name });
    return fs.readFileAlloc(a, path, max_history_bytes) catch |err| {
        if (err == error.data_absent) return "";
        return err;
    };
}

pub fn recent(a: Allocator, state_dir: []const u8, limit: usize) ![]iface.Event {
    const text = try readAll(a, state_dir);
    if (text.len == 0) return &.{};
    var lines: std.ArrayListUnmanaged([]const u8) = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        try lines.append(a, line);
    }
    const start = if (lines.items.len > limit) lines.items.len - limit else 0;
    var result: std.ArrayListUnmanaged(iface.Event) = .{};
    for (lines.items[start..]) |line| {
        const parsed = std.json.parseFromSlice(iface.Event, a, line, .{ .ignore_unknown_fields = true }) catch continue;
        try result.append(a, parsed.value);
    }
    return result.items;
}

pub fn summaryStrings(a: Allocator, events: []const iface.Event) ![]const []const u8 {
    var result: std.ArrayListUnmanaged([]const u8) = .{};
    for (events) |event| {
        try result.append(a, try std.fmt.allocPrint(a, "{s} [{s}] {s}: {s}", .{
            try formatStamp(a, event.timestamp_usec),
            event.severity,
            event.kind,
            event.summary,
        }));
    }
    return result.items;
}

fn formatStamp(a: Allocator, usec: i64) ![]const u8 {
    var buf: [32]u8 = undefined;
    return a.dupe(u8, time_util.formatUsec(&buf, usec));
}

/// Boot-oriented history: boot, crash, fallback and reboot events only.
pub fn bootRecords(a: Allocator, state_dir: []const u8, limit: usize) ![]const []const u8 {
    const events = try recent(a, state_dir, 4096);
    var result: std.ArrayListUnmanaged([]const u8) = .{};
    var count: usize = 0;
    var index = events.len;
    while (index > 0 and count < limit) {
        index -= 1;
        const event = events[index];
        const is_boot_kind = std.mem.eql(u8, event.kind, "kernel_booted") or
            std.mem.eql(u8, event.kind, "kernel_crash") or
            std.mem.eql(u8, event.kind, "fallback") or
            std.mem.eql(u8, event.kind, "reboot_completed");
        if (!is_boot_kind) continue;
        try result.append(a, try std.fmt.allocPrint(a, "{s} {s} ({s}): {s}", .{
            try formatStamp(a, event.timestamp_usec),
            event.kind,
            event.kernel_release,
            event.summary,
        }));
        count += 1;
    }
    return result.items;
}

const testing = std.testing;

test "history append and tail" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");

    var i: i64 = 0;
    while (i < 5) : (i += 1) {
        try append(a, dir, .{
            .timestamp_usec = i,
            .kind = "kernel_booted",
            .severity = "info",
            .summary = try std.fmt.allocPrint(a, "boot {d}", .{i}),
            .kernel_release = "6.8.0",
        });
    }
    const events = try recent(a, dir, 2);
    try testing.expectEqual(@as(usize, 2), events.len);
    try testing.expectEqual(@as(i64, 3), events[0].timestamp_usec);
    try testing.expectEqual(@as(i64, 4), events[1].timestamp_usec);

    const records = try bootRecords(a, dir, 10);
    try testing.expectEqual(@as(usize, 5), records.len);
}
