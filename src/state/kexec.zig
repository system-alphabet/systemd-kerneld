const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const Info = struct {
    kexec_loaded: bool = false,
    crash_loaded: bool = false,
    crash_size: i64 = 0,
    load_disabled: bool = false,
    crashkernel: []const u8 = "",
};

fn readFlag(a: Allocator, path: []const u8, field: []const u8, errs: *errors.List) bool {
    const text = fs.readTrimmed(a, path, 64) catch |err| {
        errs.add(field, err);
        return false;
    };
    return std.mem.eql(u8, text, "1") or std.mem.eql(u8, text, "Y") or std.mem.eql(u8, text, "y");
}

/// Extract the value of the `crashkernel=` boot parameter from a command line.
pub fn parseCrashkernel(a: Allocator, cmdline: []const u8) []const u8 {
    var value: []const u8 = "";
    var tokens = std.mem.tokenizeAny(u8, cmdline, " \t\r\n");
    while (tokens.next()) |token| {
        if (std.mem.startsWith(u8, token, "crashkernel=")) {
            value = a.dupe(u8, token["crashkernel=".len..]) catch continue;
        }
    }
    return value;
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) Info {
    var info: Info = .{};

    if (roots.sysPath(a, "kernel/kexec_loaded")) |path| {
        info.kexec_loaded = readFlag(a, path, "kexec.loaded", errs);
    } else |_| {}

    if (roots.sysPath(a, "kernel/kexec_crash_loaded")) |path| {
        info.crash_loaded = readFlag(a, path, "kexec.crash_loaded", errs);
    } else |_| {}

    if (roots.sysPath(a, "kernel/kexec_crash_size")) |path| {
        info.crash_size = fs.readIntFile(a, path) catch |err| blk: {
            errs.add("kexec.crash_size", err);
            break :blk 0;
        };
    } else |_| {}

    if (roots.procPath(a, "sys/kernel/kexec_load_disabled")) |path| {
        info.load_disabled = readFlag(a, path, "kexec.load_disabled", errs);
    } else |_| {}

    if (roots.procPath(a, "cmdline")) |path| {
        if (fs.readFileAlloc(a, path, 64 * 1024)) |text| {
            info.crashkernel = parseCrashkernel(a, text);
        } else |err| {
            errs.add("kexec.cmdline", err);
        }
    } else |_| {}

    return info;
}

const testing = std.testing;

test "crashkernel parameter is extracted from the command line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("256M", parseCrashkernel(a, "root=/dev/sda1 crashkernel=256M ro"));
    try testing.expectEqualStrings("", parseCrashkernel(a, "root=/dev/sda1 ro"));
}
