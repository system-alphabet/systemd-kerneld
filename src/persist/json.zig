const std = @import("std");
const fs = @import("../util/fs.zig");
const errs = @import("../util/errors.zig");

pub const Allocator = std.mem.Allocator;

pub fn writeValue(a: Allocator, dir: []const u8, name: []const u8, value: anytype) !void {
    try fs.ensureDir(dir);
    const path = try fs.join(a, &.{ dir, name });
    const text = try std.json.stringifyAlloc(a, value, .{ .whitespace = .indent_2 });
    try fs.writeAtomic(path, text, 0o600);
}

pub fn readValue(comptime T: type, a: Allocator, dir: []const u8, name: []const u8) !?T {
    const path = try fs.join(a, &.{ dir, name });
    const text = fs.readFileAlloc(a, path, 256 * 1024) catch |err| {
        if (err == error.data_absent) return null;
        return err;
    };
    const parsed = std.json.parseFromSlice(T, a, text, .{ .ignore_unknown_fields = true }) catch {
        _ = errs;
        return error.data_inconsistent;
    };
    return parsed.value;
}
