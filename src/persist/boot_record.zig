const std = @import("std");
const json = @import("json.zig");

pub const Allocator = std.mem.Allocator;

pub const file_name = "boot.json";

pub const Record = struct {
    last_boot_release: []const u8 = "",
    last_boot_build_id: []const u8 = "",
    last_boot_outcome: []const u8 = "unknown_shutdown",
    last_shutdown_time_usec: i64 = 0,
    last_crash_detected: bool = false,
    boot_count_since_update: i64 = 0,
    boot_entry: []const u8 = "",
    default_entry: []const u8 = "",
    taint_baseline: u64 = 0,
    initramfs_fingerprint: []const u8 = "",
    boot_time_usec: i64 = 0,
    clean_shutdown: bool = false,
};

pub fn load(a: Allocator, state_dir: []const u8) !Record {
    return (try json.readValue(Record, a, state_dir, file_name)) orelse .{};
}

pub fn save(a: Allocator, state_dir: []const u8, record: Record) !void {
    try json.writeValue(a, state_dir, file_name, record);
}

pub fn outcomeFor(clean_shutdown: bool, crash_detected: bool) []const u8 {
    if (crash_detected) return "kernel_crash";
    if (clean_shutdown) return "normal_shutdown";
    return "unknown_shutdown";
}

const testing = std.testing;

test "boot record round trip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(a, ".");

    const record: Record = .{
        .last_boot_release = "6.8.0",
        .last_boot_build_id = "abcdef",
        .last_boot_outcome = "normal_shutdown",
        .boot_count_since_update = 3,
    };
    try save(a, dir, record);
    const loaded = try load(a, dir);
    try testing.expectEqualStrings(record.last_boot_release, loaded.last_boot_release);
    try testing.expectEqual(record.boot_count_since_update, loaded.boot_count_since_update);
    try testing.expectEqualStrings("normal_shutdown", outcomeFor(true, false));
    try testing.expectEqualStrings("kernel_crash", outcomeFor(false, true));
    try testing.expectEqualStrings("unknown_shutdown", outcomeFor(false, false));
}
