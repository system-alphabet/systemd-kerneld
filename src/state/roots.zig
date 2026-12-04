const std = @import("std");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

/// Filesystem roots used by every probe. Tests point these at fixtures; the
/// daemon fills them from the environment (see `fromEnv`).
pub const Roots = struct {
    proc: []const u8 = "/proc",
    sys: []const u8 = "/sys",
    boot: []const u8 = "/boot",
    efi_vars: []const u8 = "/sys/firmware/efi/efivars",
    run: []const u8 = "/run",
    state_dir: []const u8 = "/var/lib/systemd-kerneld",
    dev: []const u8 = "/dev",
    root: []const u8 = "/",

    pub fn fromEnv(a: Allocator) !Roots {
        var roots: Roots = .{};
        if (std.posix.getenv("KERNELD_PROC_ROOT")) |v| roots.proc = try a.dupe(u8, v);
        if (std.posix.getenv("KERNELD_SYS_ROOT")) |v| roots.sys = try a.dupe(u8, v);
        if (std.posix.getenv("KERNELD_BOOT_ROOT")) |v| roots.boot = try a.dupe(u8, v);
        if (std.posix.getenv("KERNELD_EFIVARS_ROOT")) |v| roots.efi_vars = try a.dupe(u8, v);
        if (std.posix.getenv("KERNELD_RUN_ROOT")) |v| roots.run = try a.dupe(u8, v);
        if (std.posix.getenv("KERNELD_STATE_DIR")) |v| roots.state_dir = try a.dupe(u8, v);
        if (std.posix.getenv("KERNELD_DEV_ROOT")) |v| roots.dev = try a.dupe(u8, v);
        if (std.posix.getenv("KERNELD_ROOT")) |v| roots.root = try a.dupe(u8, v);
        return roots;
    }

    pub fn procPath(self: Roots, a: Allocator, leaf: []const u8) ![]u8 {
        return fs.join(a, &.{ self.proc, leaf });
    }

    pub fn sysPath(self: Roots, a: Allocator, leaf: []const u8) ![]u8 {
        return fs.join(a, &.{ self.sys, leaf });
    }

    pub fn bootPath(self: Roots, a: Allocator, leaf: []const u8) ![]u8 {
        return fs.join(a, &.{ self.boot, leaf });
    }

    pub fn statePath(self: Roots, a: Allocator, leaf: []const u8) ![]u8 {
        return fs.join(a, &.{ self.state_dir, leaf });
    }

    pub fn devPath(self: Roots, a: Allocator, leaf: []const u8) ![]u8 {
        return fs.join(a, &.{ self.dev, leaf });
    }

    /// Resolve a path from a boot loader entry. Absolute paths are used as-is
    /// except for the `/boot` prefix, which is redirected to the fixture root.
    pub fn resolveGuestPath(self: Roots, a: Allocator, path: []const u8) ![]u8 {
        if (std.fs.path.isAbsolute(path)) {
            if (std.mem.startsWith(u8, path, "/boot/")) {
                return fs.join(a, &.{ self.boot, path["/boot/".len..] });
            }
            return a.dupe(u8, path);
        }
        return fs.join(a, &.{ self.boot, path });
    }
};

test "roots env overrides are optional" {
    const a = std.testing.allocator;
    const r = try Roots.fromEnv(a);
    defer {
        if (!std.mem.eql(u8, r.proc, "/proc")) a.free(r.proc);
    }
}
