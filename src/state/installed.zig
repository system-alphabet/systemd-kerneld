const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const image = @import("image.zig");
const fs = @import("../util/fs.zig");
const version = @import("../util/version.zig");

pub const Allocator = std.mem.Allocator;

pub const Candidate = struct {
    path: []const u8,
    release_hint: []const u8,
    source: []const u8,
};

fn addCandidate(a: Allocator, list: *std.ArrayListUnmanaged(Candidate), path: []const u8, release_hint: []const u8, source: []const u8) !void {
    for (list.items) |item| {
        if (std.mem.eql(u8, item.path, path)) return;
    }
    try list.append(a, .{
        .path = try a.dupe(u8, path),
        .release_hint = try a.dupe(u8, release_hint),
        .source = source,
    });
}

fn bootNameHint(name: []const u8) []const u8 {
    var hint: []const u8 = "";
    if (name.len > "vmlinuz-".len and std.mem.startsWith(u8, name, "vmlinuz-")) {
        hint = name["vmlinuz-".len..];
    }
    if (name.len > "vmlinuz.".len and std.mem.startsWith(u8, name, "vmlinuz.")) {
        hint = name["vmlinuz.".len..];
    }
    // Distribution aliases such as `vmlinuz-linux-cachyos-bore` are not
    // release names. Only accept a hint that starts with a version digit;
    // otherwise the embedded version string is authoritative.
    if (hint.len == 0 or !std.ascii.isDigit(hint[0])) return "";
    return hint;
}

/// Discover every kernel image present on disk. `extra_paths` lets the caller
/// add kernels referenced by boot loader entries that do not follow the usual
/// naming conventions.
pub fn probe(
    a: Allocator,
    roots: roots_mod.Roots,
    arch: []const u8,
    extra_paths: []const []const u8,
    errs: *errors.List,
) ![]const iface.KernelIdentity {
    var candidates: std.ArrayListUnmanaged(Candidate) = .{};

    // Module trees provide authoritative release names.
    {
        const modules_root = try std.fs.path.resolve(a, &.{ roots.sys, "..", "usr", "lib", "modules" });
        const names = fs.listNames(a, modules_root) catch |err| blk: {
            errs.add("installed.modules", err);
            break :blk &.{};
        };
        for (names) |name| {
            const modules_dir = try fs.join(a, &.{ modules_root, name });
            if (!fs.isDir(modules_dir)) continue;
            const in_modules = try fs.join(a, &.{ modules_dir, "vmlinuz" });
            if (fs.exists(in_modules)) {
                try addCandidate(a, &candidates, in_modules, name, "modules");
                continue;
            }
            const in_boot = try roots.bootPath(a, try std.fmt.allocPrint(a, "vmlinuz-{s}", .{name}));
            if (fs.exists(in_boot)) {
                try addCandidate(a, &candidates, in_boot, name, "boot");
            }
        }
    }

    // Boot directory images.
    {
        const names = fs.listNames(a, roots.boot) catch |err| blk: {
            errs.add("installed.boot", err);
            break :blk &.{};
        };
        for (names) |name| {
            if (std.mem.startsWith(u8, name, "vmlinuz")) {
                const path = try roots.bootPath(a, name);
                try addCandidate(a, &candidates, path, bootNameHint(name), "boot");
            } else if (std.mem.startsWith(u8, name, "bzImage") or std.mem.startsWith(u8, name, "kernel-")) {
                const path = try roots.bootPath(a, name);
                try addCandidate(a, &candidates, path, "", "boot");
            }
        }
    }

    // Unified Kernel Images on the ESP.
    {
        const uki_dir = try roots.bootPath(a, "EFI/Linux");
        const names = fs.listNames(a, uki_dir) catch &.{};
        for (names) |name| {
            if (!std.mem.endsWith(u8, name, ".efi")) continue;
            const path = try fs.join(a, &.{ uki_dir, name });
            try addCandidate(a, &candidates, path, "", "uki");
        }
    }

    for (extra_paths) |path| {
        if (path.len == 0) continue;
        if (!fs.exists(path)) continue;
        try addCandidate(a, &candidates, path, "", "bls-entry");
    }

    var identities: std.ArrayListUnmanaged(iface.KernelIdentity) = .{};
    for (candidates.items) |candidate| {
        const identity = image.buildIdentity(a, candidate.path, candidate.release_hint, candidate.source, arch);
        if (identity.release.len == 0) {
            errs.addReason("installed.release", "data_inconsistent");
            continue;
        }
        try identities.append(a, identity);
    }

    if (identities.items.len == 0) {
        errs.addReason("installed", "data_absent");
    }

    std.mem.sort(iface.KernelIdentity, identities.items, {}, struct {
        fn lessThan(_: void, lhs: iface.KernelIdentity, rhs: iface.KernelIdentity) bool {
            return version.greaterThan(lhs.release, rhs.release);
        }
    }.lessThan);

    return identities.items;
}

pub fn findByRelease(installed: []const iface.KernelIdentity, release: []const u8) ?iface.KernelIdentity {
    for (installed) |item| {
        if (std.mem.eql(u8, item.release, release)) return item;
    }
    return null;
}

pub fn newest(installed: []const iface.KernelIdentity) ?iface.KernelIdentity {
    if (installed.len == 0) return null;
    return installed[0];
}

test "distribution kernel aliases are not release hints" {
    try std.testing.expectEqualStrings("", bootNameHint("vmlinuz-linux-cachyos-bore"));
    try std.testing.expectEqualStrings("", bootNameHint("vmlinuz"));
    try std.testing.expectEqualStrings("6.18.3", bootNameHint("vmlinuz-6.18.3"));
    try std.testing.expectEqualStrings("6.18.3", bootNameHint("vmlinuz.6.18.3"));
}
