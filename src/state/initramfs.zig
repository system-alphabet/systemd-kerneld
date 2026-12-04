const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const boot = @import("boot.zig");
const fs = @import("../util/fs.zig");
const version = @import("../util/version.zig");

pub const Allocator = std.mem.Allocator;

pub const Result = struct {
    status: []const u8 = "probe_failed",
    detail: []const u8 = "",
    paths: []const []const u8 = &.{},
    fingerprint: []const u8 = "",
};

fn tokenMatchesRelease(token: []const u8, release: []const u8) bool {
    if (std.mem.eql(u8, token, release)) return true;
    if (std.mem.startsWith(u8, release, token)) return true;
    if (std.mem.startsWith(u8, token, release)) return true;
    return false;
}

/// Probe the initramfs referenced by the boot target entry. Status values:
/// compatible, missing, mismatched, newer_than_kernel, probe_failed.
pub fn probe(
    a: Allocator,
    roots: roots_mod.Roots,
    entry: ?boot.Entry,
    target: iface.KernelIdentity,
    errs: *errors.List,
) Result {
    var result: Result = .{};

    if (entry == null) {
        result.status = "probe_failed";
        result.detail = "No boot loader entry could be resolved.";
        errs.addReason("initramfs", "data_absent");
        return result;
    }
    const resolved_entry = entry.?;

    if (resolved_entry.initrd.len == 0) {
        // Unified kernel images embed the initramfs.
        if (std.mem.endsWith(u8, target.image_path, ".efi")) {
            result.status = "compatible";
            result.detail = "The initramfs is embedded in the unified kernel image.";
            return result;
        }
        result.status = "missing";
        result.detail = "The boot loader entry does not reference an initramfs.";
        errs.addReason("initramfs", "data_absent");
        return result;
    }

    var resolved: std.ArrayListUnmanaged([]const u8) = .{};
    var existing: usize = 0;
    for (resolved_entry.initrd) |raw| {
        const path = roots.resolveGuestPath(a, raw) catch continue;
        resolved.append(a, path) catch continue;
        if (fs.exists(path)) existing += 1;
    }
    result.paths = resolved.items;

    if (existing == 0) {
        result.status = "missing";
        result.detail = "The referenced initramfs files are missing.";
        errs.addReason("initramfs.files", "data_absent");
        return result;
    }

    for (result.paths) |path| {
        if (!fs.exists(path)) continue;
        const base = std.fs.path.basename(path);
        if (version.releaseToken(base)) |token| {
            if (!tokenMatchesRelease(token, target.release)) {
                result.status = "mismatched";
                result.detail = "The initramfs release does not match the boot target kernel release.";
                return result;
            }
        }
    }

    // Content identity of the first initramfs, used for persistence.
    for (result.paths) |path| {
        if (!fs.exists(path)) continue;
        if (fs.imageFingerprint(a, path)) |fingerprint| {
            result.fingerprint = fingerprint;
        } else |_| {}
        break;
    }

    var newer = false;
    const kernel_mtime = if (target.image_path.len > 0) (fs.mtimeNanos(target.image_path) catch null) else null;
    if (kernel_mtime) |kmt| {
        for (result.paths) |path| {
            const imt = fs.mtimeNanos(path) catch continue;
            if (imt > kmt) newer = true;
        }
    }

    if (newer) {
        result.status = "newer_than_kernel";
        result.detail = "The initramfs was regenerated after the kernel image.";
        return result;
    }

    result.status = "compatible";
    result.detail = "The initramfs matches the boot target.";
    return result;
}

const testing = std.testing;

fn writeFixture(dir: std.fs.Dir, sub_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |parent| try dir.makePath(parent);
    try dir.writeFile(.{ .sub_path = sub_path, .data = data });
}

test "initramfs status from fixture entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    const boot_dir = try std.fs.path.join(a, &.{ root, "boot" });
    try tmp.dir.makePath("boot");
    try writeFixture(tmp.dir, "boot/vmlinuz-6.18.3", "kernel-image");
    try writeFixture(tmp.dir, "boot/initramfs-6.18.3.img", "initramfs-data");
    {
        // Make the kernel newer than the initramfs for the baseline case.
        const kernel = try std.fs.openFileAbsolute(try std.fs.path.join(a, &.{ boot_dir, "vmlinuz-6.18.3" }), .{});
        defer kernel.close();
        const future = std.time.nanoTimestamp() + 10 * std.time.ns_per_s;
        try kernel.updateTimes(1, @intCast(future));
    }

    const kernel_path = try std.fs.path.join(a, &.{ boot_dir, "vmlinuz-6.18.3" });
    const initrd_path = try std.fs.path.join(a, &.{ boot_dir, "initramfs-6.18.3.img" });
    const roots: roots_mod.Roots = .{ .boot = boot_dir };

    const target: iface.KernelIdentity = .{
        .release = "6.18.3",
        .version = "6.18.3",
        .build_id = "buildid",
        .architecture = "x86_64",
        .image_hash = null,
        .image_path = kernel_path,
        .signature_status = null,
        .source = "test",
    };
    const entry: boot.Entry = .{
        .id = "test.conf",
        .title = "Test kernel",
        .version = "6.18.3",
        .linux = "/boot/vmlinuz-6.18.3",
        .initrd = &.{"/boot/initramfs-6.18.3.img"},
        .options = "",
        .conf_path = "",
    };

    var errs = errors.List.init(a);
    var result = probe(a, roots, entry, target, &errs);
    try testing.expectEqualStrings("compatible", result.status);

    // A reference to an image that does not exist is reported as missing.
    const missing_entry: boot.Entry = .{
        .id = entry.id,
        .title = entry.title,
        .version = entry.version,
        .linux = entry.linux,
        .initrd = &.{"/boot/initramfs-6.18.2.img"},
        .options = "",
        .conf_path = "",
    };
    errs = errors.List.init(a);
    result = probe(a, roots, missing_entry, target, &errs);
    try testing.expectEqualStrings("missing", result.status);

    // A release mismatch between the entry and the target is detected.
    const mismatch_target: iface.KernelIdentity = .{
        .release = "6.18.2",
        .version = "6.18.2",
        .build_id = "other",
        .architecture = "x86_64",
        .image_hash = null,
        .image_path = kernel_path,
        .signature_status = null,
        .source = "test",
    };
    errs = errors.List.init(a);
    result = probe(a, roots, entry, mismatch_target, &errs);
    try testing.expectEqualStrings("mismatched", result.status);

    // A regenerated initramfs is newer than the kernel image.
    const kernel_file = try std.fs.openFileAbsolute(kernel_path, .{});
    defer kernel_file.close();
    try kernel_file.updateTimes(1, 1);
    errs = errors.List.init(a);
    result = probe(a, roots, entry, target, &errs);
    try testing.expectEqualStrings("newer_than_kernel", result.status);

    // Without a resolved loader entry the probe is explicit about the failure.
    errs = errors.List.init(a);
    result = probe(a, roots, null, target, &errs);
    try testing.expectEqualStrings("probe_failed", result.status);
    try testing.expectEqualStrings("data_absent", errs.slice()[0].reason);

    // Verify the referenced path exists so the fixture itself is meaningful.
    try testing.expect(fs.exists(initrd_path));
}
