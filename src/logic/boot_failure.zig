const std = @import("std");
const iface = @import("kernelInterface");
const boot_record = @import("../persist/boot_record.zig");
const version = @import("../util/version.zig");

pub const Allocator = std.mem.Allocator;

pub const Finding = struct {
    fallback: bool = false,
    summary: []const u8 = "",
};

/// Correlate the previous boot with the current one. A fallback is reported
/// when the previous boot ended in a crash and the kernel that is running now
/// is older than the kernel that failed.
pub fn evaluate(
    a: Allocator,
    record: boot_record.Record,
    running: iface.KernelIdentity,
    crash_last_boot: []const u8,
) !Finding {
    const previous_crashed = record.last_crash_detected or
        std.mem.eql(u8, record.last_boot_outcome, "kernel_crash") or
        !std.mem.eql(u8, crash_last_boot, "none");
    if (!previous_crashed) return .{};
    if (record.last_boot_release.len == 0) return .{};
    if (!version.greaterThan(record.last_boot_release, running.release)) return .{};

    return .{
        .fallback = true,
        .summary = try std.fmt.allocPrint(
            a,
            "Boot fallback detected: kernel {s} failed and the older kernel {s} is running.",
            .{ record.last_boot_release, running.release },
        ),
    };
}

pub fn formatBootRecord(a: Allocator, release: []const u8, build_id: []const u8, outcome: []const u8, timestamp_usec: i64) ![]const u8 {
    var buf: [32]u8 = undefined;
    const stamp = try a.dupe(u8, @import("../util/time.zig").formatUsec(&buf, timestamp_usec));
    const id = if (build_id.len >= 8) build_id[0..8] else if (build_id.len > 0) build_id else "unidentified";
    return std.fmt.allocPrint(a, "{s} {s} ({s}) {s}", .{ stamp, release, id, outcome });
}

const testing = std.testing;

test "fallback detection requires a crash and an older running kernel" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var record: boot_record.Record = .{
        .last_boot_release = "6.9.0",
        .last_boot_build_id = "cccc",
        .last_boot_outcome = "kernel_crash",
        .last_crash_detected = true,
    };
    const running = iface.KernelIdentity{
        .release = "6.8.0",
        .version = "",
        .build_id = "aaaa",
        .architecture = "x86_64",
        .image_hash = null,
        .image_path = "/boot/vmlinuz",
        .signature_status = null,
        .source = "test",
    };

    const finding = try evaluate(a, record, running, "kernel panic recorded in pstore");
    try testing.expect(finding.fallback);

    record.last_boot_outcome = "normal_shutdown";
    record.last_crash_detected = false;
    const clean = try evaluate(a, record, running, "none");
    try testing.expect(!clean.fallback);

    const newer = iface.KernelIdentity{
        .release = "6.10.0",
        .version = "",
        .build_id = "dddd",
        .architecture = "x86_64",
        .image_hash = null,
        .image_path = "/boot/vmlinuz",
        .signature_status = null,
        .source = "test",
    };
    const no_fallback = try evaluate(a, record, newer, "kernel panic recorded in pstore");
    try testing.expect(!no_fallback.fallback);
}
