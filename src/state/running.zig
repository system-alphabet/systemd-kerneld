const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const image = @import("image.zig");
const taint = @import("taint.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const Info = struct {
    identity: iface.KernelIdentity,
    cmdline: []const u8,
    taint_mask: u64,
    taint: []const []const u8,
    boot_time_usec: i64,
    architecture: []const u8,
};

pub fn bootTimeUsec(a: Allocator, roots: roots_mod.Roots) !i64 {
    const path = try roots.procPath(a, "stat");
    const text = try fs.readFileAlloc(a, path, 256 * 1024);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "btime ")) {
            const sec = std.fmt.parseInt(i64, std.mem.trim(u8, line["btime ".len..], " \t\r"), 10) catch
                return error.data_inconsistent;
            return sec * std.time.us_per_s;
        }
    }
    return error.data_absent;
}

fn candidateImages(a: Allocator, roots: roots_mod.Roots, release: []const u8, cmdline: []const u8) ![]const []const u8 {
    var list: std.ArrayListUnmanaged([]const u8) = .{};

    if (std.mem.indexOf(u8, cmdline, "BOOT_IMAGE=")) |idx| {
        const rest = cmdline[idx + "BOOT_IMAGE=".len ..];
        const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
        const raw = rest[0..end];
        try list.append(a, try roots.resolveGuestPath(a, raw));
        const boot_joined = try fs.join(a, &.{ roots.boot, std.mem.trimLeft(u8, raw, "/") });
        try list.append(a, boot_joined);
        // Boot loaders on btrfs record BOOT_IMAGE with subvolume paths such as
        // `@/@Systems/ArchLinux/boot/vmlinuz-linux-cachyos-bore`; only the file
        // name is meaningful outside that subvolume layout.
        if (std.fs.path.basename(raw).len > 0) {
            try list.append(a, try roots.bootPath(a, std.fs.path.basename(raw)));
        }
    }

    try list.append(a, try roots.bootPath(a, try std.fmt.allocPrint(a, "vmlinuz-{s}", .{release})));
    try list.append(a, try roots.bootPath(a, "vmlinuz"));
    try list.append(a, try std.fs.path.resolve(a, &.{ roots.sys, "..", "usr", "lib", "modules", release, "vmlinuz" }));
    return list.items;
}

fn readRunningBuildId(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) []const u8 {
    const path = roots.sysPath(a, "kernel/notes") catch return "";
    const data = fs.readFileAlloc(a, path, 128 * 1024) catch |err| {
        errs.add("running.build_id", err);
        return "";
    };
    const id = image.parseNotes(a, data) catch null;
    return id orelse "";
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) Info {
    const uts = std.posix.uname();
    const release = std.mem.sliceTo(&uts.release, 0);
    const arch = std.mem.sliceTo(&uts.machine, 0);

    var version: []const u8 = "";
    {
        const path = roots.procPath(a, "version") catch "";
        if (path.len > 0) {
            version = fs.readTrimmed(a, path, 64 * 1024) catch |err| blk: {
                errs.add("running.version", err);
                break :blk "";
            };
        }
    }

    var cmdline: []const u8 = "";
    {
        const path = roots.procPath(a, "cmdline") catch "";
        if (path.len > 0) {
            cmdline = fs.readTrimmed(a, path, 64 * 1024) catch |err| blk: {
                errs.add("running.cmdline", err);
                break :blk "";
            };
        }
    }

    var image_path: []const u8 = "";
    const candidates = candidateImages(a, roots, release, cmdline) catch &.{};
    for (candidates) |candidate| {
        if (candidate.len > 0 and fs.exists(candidate)) {
            image_path = std.fs.realpathAlloc(a, candidate) catch candidate;
            break;
        }
    }

    var build_id = readRunningBuildId(a, roots, errs);
    var image_version: []const u8 = "";
    var image_hash: ?[]const u8 = null;
    var signature: ?[]const u8 = null;
    if (image_path.len > 0) {
        const info = image.inspect(a, image_path, release);
        if (info.build_id.len > 0 and build_id.len == 0) build_id = info.build_id;
        image_version = info.version;
        image_hash = info.image_hash;
        signature = info.signature_status;
        if (signature == null) {
            errs.addReason("running.signature_status", "not_supported");
        }
        if (image_hash == null) {
            errs.addReason("running.image_hash", "data_absent");
        }
    } else {
        errs.addReason("running.image_path", "data_absent");
        errs.addReason("running.image_hash", "data_absent");
    }

    if (build_id.len == 0) {
        errs.addReason("running.build_id", "data_absent");
    }
    if (version.len == 0 and image_version.len > 0) version = image_version;

    var taint_mask: u64 = 0;
    {
        const path = roots.procPath(a, "sys/kernel/tainted") catch "";
        if (path.len > 0) {
            taint_mask = fs.readU64File(a, path) catch |err| blk: {
                errs.add("running.taint", err);
                break :blk 0;
            };
        }
    }
    const taint_names = taint.decode(a, taint_mask) catch &.{};

    const boot_time = bootTimeUsec(a, roots) catch 0;

    return .{
        .identity = .{
            .release = a.dupe(u8, release) catch "",
            .version = a.dupe(u8, version) catch "",
            .build_id = a.dupe(u8, build_id) catch "",
            .architecture = a.dupe(u8, arch) catch "",
            .image_hash = if (image_hash) |h| a.dupe(u8, h) catch null else null,
            .image_path = a.dupe(u8, image_path) catch "",
            .signature_status = if (signature) |s| a.dupe(u8, s) catch null else null,
            .source = "uname",
        },
        .cmdline = a.dupe(u8, cmdline) catch "",
        .taint_mask = taint_mask,
        .taint = taint_names,
        .boot_time_usec = boot_time,
        .architecture = a.dupe(u8, arch) catch "",
    };
}

test "boot image basename candidate follows btrfs subvolume paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const roots: roots_mod.Roots = .{};
    const cmdline = "BOOT_IMAGE=/@/@Systems/ArchLinux/boot/vmlinuz-linux-cachyos-bore root=/dev/sda2";
    const candidates = try candidateImages(a, roots, "7.3.6-1-cachyos-bore", cmdline);

    try std.testing.expectEqualStrings("/@/@Systems/ArchLinux/boot/vmlinuz-linux-cachyos-bore", candidates[0]);
    try std.testing.expectEqualStrings("/boot/@/@Systems/ArchLinux/boot/vmlinuz-linux-cachyos-bore", candidates[1]);
    try std.testing.expectEqualStrings("/boot/vmlinuz-linux-cachyos-bore", candidates[2]);
    try std.testing.expectEqualStrings("/boot/vmlinuz-7.3.6-1-cachyos-bore", candidates[3]);
    try std.testing.expectEqualStrings("/boot/vmlinuz", candidates[4]);
    try std.testing.expectEqualStrings("/usr/lib/modules/7.3.6-1-cachyos-bore/vmlinuz", candidates[5]);
}
