const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");

pub const Allocator = std.mem.Allocator;

/// Hardware/kernel watchdog state. The systemd service watchdog is reported
/// separately as `watchdog.service_interval_ms`; the two must never be
/// conflated.
pub fn probe(a: Allocator, roots: roots_mod.Roots, service_interval_ms: ?u64, list: *pair.List, errs: *errors.List) void {
    if (service_interval_ms) |interval| {
        list.addFmt("watchdog.service_interval_ms", "{d}", .{interval});
    }

    const class_dir = roots.sysPath(a, "class/watchdog") catch return;
    const names = fs.listNames(a, class_dir) catch &.{};
    var found: u64 = 0;
    for (names) |name| {
        if (!std.mem.startsWith(u8, name, "watchdog")) continue;
        found += 1;
        if (found > 1) continue;
        const dir = fs.join(a, &.{ class_dir, name }) catch continue;
        const files = [_][]const u8{ "identity", "timeout", "pretimeout", "state", "bootstatus", "options" };
        const keys = [_][]const u8{ "watchdog.identity", "watchdog.timeout", "watchdog.pretimeout", "watchdog.state", "watchdog.bootstatus", "watchdog.options" };
        for (files, keys) |file, key| {
            const path = fs.join(a, &.{ dir, file }) catch continue;
            if (fs.readTrimmed(a, path, 4096) catch null) |value| {
                list.add(key, value);
            }
        }
    }
    list.addFmt("watchdog.count", "{d}", .{found});

    if (found == 0) {
        list.add("watchdog.count", "0");
        list.add("watchdog.hardware", "unavailable");
        errs.addReason("capabilities.watchdog", "capability_absent");
    } else {
        list.add("watchdog.hardware", "available");
    }

    {
        const device = fs.join(a, &.{ roots.dev, "watchdog" }) catch "";
        if (device.len > 0) {
            list.add("watchdog.device", if (fs.exists(device)) "present" else "absent");
        }
    }
}
