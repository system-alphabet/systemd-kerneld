const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");
const image = @import("image.zig");

pub const Allocator = std.mem.Allocator;

fn findModuleFile(a: Allocator, roots: roots_mod.Roots, release: []const u8, errs: *errors.List) ?[]const u8 {
    const dir_path = std.fs.path.join(a, &.{ roots.sys, "..", "usr", "lib", "modules", release, "kernel" }) catch return null;
    var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch |err| {
        errs.add("modules.vermagic", err);
        return null;
    };
    defer dir.close();

    var walker = dir.walk(a) catch return null;
    defer walker.deinit();
    var seen: usize = 0;
    while (walker.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        seen += 1;
        if (seen > 512) break;
        if (!std.mem.endsWith(u8, entry.basename, ".ko")) continue;
        const full = std.fs.path.join(a, &.{ dir_path, entry.path }) catch continue;
        return full;
    }
    return null;
}

fn readVermagic(a: Allocator, roots: roots_mod.Roots, release: []const u8, errs: *errors.List) []const u8 {
    const module_path = findModuleFile(a, roots, release, errs) orelse return "";
    const modinfo = image.elfSection(a, module_path, ".modinfo") orelse return "";
    var lines = std.mem.splitScalar(u8, modinfo, '\x00');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "vermagic=")) {
            return a.dupe(u8, line["vermagic=".len..]) catch "";
        }
    }
    return "";
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, release: []const u8, list: *pair.List, errs: *errors.List) void {
    {
        const path = roots.procPath(a, "modules") catch "";
        if (path.len > 0) {
            if (fs.readFileAlloc(a, path, 4 * 1024 * 1024) catch null) |text| {
                var count: u64 = 0;
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |line| {
                    if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
                }
                list.addFmt("modules.loaded", "{d}", .{count});
            } else {
                list.add("modules.loaded", "unavailable");
                errs.addReason("capabilities.modules", "capability_absent");
            }
        }
    }

    {
        const mod_dir = roots.sysPath(a, "module") catch "";
        var tainted: std.ArrayListUnmanaged([]const u8) = .{};
        if (mod_dir.len > 0) {
            const names = fs.listNames(a, mod_dir) catch &.{};
            for (names) |name| {
                const path = fs.join(a, &.{ mod_dir, name, "taint" }) catch continue;
                const value = fs.readTrimmed(a, path, 64) catch continue;
                if (value.len > 0) {
                    tainted.append(a, name) catch continue;
                }
            }
        }
        list.addFmt("modules.tainted_count", "{d}", .{tainted.items.len});
        if (tainted.items.len > 0) {
            const joined = std.mem.join(a, ",", tainted.items) catch "";
            list.add("modules.tainted_names", joined);
        }
    }

    {
        const vermagic = readVermagic(a, roots, release, errs);
        if (vermagic.len > 0) {
            list.add("modules.vermagic", vermagic);
        } else {
            list.add("modules.vermagic", "unavailable");
            errs.addReason("capabilities.modules.vermagic", "capability_absent");
        }
    }
}
