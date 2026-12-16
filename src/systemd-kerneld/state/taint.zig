const std = @import("std");

pub const Flag = struct {
    bit: u6,
    letter: u8,
    name: []const u8,
    description: []const u8,
};

/// Linux kernel taint flags, following Documentation/admin-guide/tainted-kernels.rst.
pub const flags = [_]Flag{
    .{ .bit = 0, .letter = 'P', .name = "proprietary_module", .description = "A proprietary module was loaded." },
    .{ .bit = 1, .letter = 'F', .name = "forced_module_load", .description = "A module was force loaded." },
    .{ .bit = 2, .letter = 'S', .name = "smp_unsupported", .description = "SMP kernel running on an unsupported CPU." },
    .{ .bit = 3, .letter = 'R', .name = "forced_module_unload", .description = "A module was force unloaded." },
    .{ .bit = 4, .letter = 'M', .name = "machine_check", .description = "A machine check exception occurred." },
    .{ .bit = 5, .letter = 'B', .name = "bad_page", .description = "A bad page was detected." },
    .{ .bit = 6, .letter = 'U', .name = "user_requested", .description = "The user requested a taint." },
    .{ .bit = 7, .letter = 'D', .name = "kernel_died", .description = "The kernel died recently." },
    .{ .bit = 8, .letter = 'A', .name = "acpi_override", .description = "An ACPI table was overridden." },
    .{ .bit = 9, .letter = 'W', .name = "kernel_warning", .description = "A kernel warning was issued." },
    .{ .bit = 10, .letter = 'C', .name = "staging_driver", .description = "A staging driver was loaded." },
    .{ .bit = 11, .letter = 'I', .name = "workaround_applied", .description = "A kernel workaround was applied." },
    .{ .bit = 12, .letter = 'O', .name = "out_of_tree_module", .description = "An out-of-tree module was loaded." },
    .{ .bit = 13, .letter = 'E', .name = "unsigned_module", .description = "An unsigned module was loaded." },
    .{ .bit = 14, .letter = 'L', .name = "soft_lockup", .description = "A soft CPU lockup occurred." },
    .{ .bit = 15, .letter = 'K', .name = "live_patch", .description = "A live patch was applied." },
    .{ .bit = 16, .letter = 'X', .name = "auxiliary", .description = "An auxiliary taint was set." },
    .{ .bit = 17, .letter = 'T', .name = "struct_randomization", .description = "The kernel was built with struct randomization." },
    .{ .bit = 18, .letter = 'N', .name = "test", .description = "A test taint was requested." },
};

pub fn decode(a: std.mem.Allocator, mask: u64) ![]const []const u8 {
    var result: std.ArrayListUnmanaged([]const u8) = .{};
    for (flags) |flag| {
        if (mask & (@as(u64, 1) << flag.bit) != 0) {
            try result.append(a, try a.dupe(u8, flag.name));
        }
    }
    return result.items;
}

pub fn letters(a: std.mem.Allocator, mask: u64) ![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .{};
    for (flags) |flag| {
        if (mask & (@as(u64, 1) << flag.bit) != 0) {
            try buf.append(a, flag.letter);
        }
    }
    return buf.items;
}

pub fn describe(a: std.mem.Allocator, mask: u64) ![]const u8 {
    if (mask == 0) return "none";
    const decoded = try decode(a, mask);
    return std.mem.join(a, ", ", decoded);
}

pub fn has(mask: u64, name: []const u8) bool {
    for (flags) |flag| {
        if (std.mem.eql(u8, flag.name, name)) {
            return mask & (@as(u64, 1) << flag.bit) != 0;
        }
    }
    return false;
}

const testing = std.testing;

test "taint bit decoding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const decoded = try decode(a, 0);
        try testing.expectEqual(@as(usize, 0), decoded.len);
    }
    {
        // proprietary module (P) + unsigned module (E) + warning (W)
        const mask: u64 = (1 << 0) | (1 << 13) | (1 << 9);
        const decoded = try decode(a, mask);
        try testing.expectEqual(@as(usize, 3), decoded.len);
        try testing.expectEqualStrings("proprietary_module", decoded[0]);
        try testing.expectEqualStrings("kernel_warning", decoded[1]);
        try testing.expectEqualStrings("unsigned_module", decoded[2]);
        try testing.expect(has(mask, "unsigned_module"));
        try testing.expect(!has(mask, "out_of_tree_module"));
    }
    {
        const text = try describe(a, 1 << 4);
        try testing.expectEqualStrings("machine_check", text);
    }
}

test "taint letters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text = try letters(arena.allocator(), (1 << 0) | (1 << 7) | (1 << 13));
    try testing.expectEqualStrings("PDE", text);
}
