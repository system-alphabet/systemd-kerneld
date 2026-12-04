const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");

pub const Allocator = std.mem.Allocator;

pub fn probe(a: Allocator, roots: roots_mod.Roots, list: *pair.List, errs: *errors.List) void {
    const power_dir = roots.sysPath(a, "power") catch return;
    if (!fs.isDir(power_dir)) {
        list.add("power.suspend", "unavailable");
        errs.addReason("capabilities.power", "capability_absent");
        return;
    }

    {
        const path = fs.join(a, &.{ power_dir, "state" }) catch "";
        if (path.len > 0) {
            if (fs.readTrimmed(a, path, 256) catch null) |states| {
                list.add("power.states", states);
            } else {
                list.add("power.states", "unavailable");
            }
        }
    }

    {
        const stats_dir = fs.join(a, &.{ power_dir, "suspend_stats" }) catch "";
        if (stats_dir.len > 0 and fs.isDir(stats_dir)) {
            list.add("power.suspend_stats", "available");
            const names = [_][]const u8{ "success", "fail", "last_failed_dev", "last_failed_errno", "last_failed_step" };
            for (names) |name| {
                const path = fs.join(a, &.{ stats_dir, name }) catch continue;
                const key = std.fmt.allocPrint(a, "power.suspend.{s}", .{name}) catch continue;
                if (fs.readTrimmed(a, path, 4096) catch null) |value| {
                    list.add(key, value);
                } else {
                    list.add(key, "unavailable");
                }
            }
        } else {
            list.add("power.suspend_stats", "unavailable");
            errs.addReason("capabilities.power.suspend_stats", "capability_absent");
        }
    }
}
