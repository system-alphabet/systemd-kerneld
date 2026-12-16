const std = @import("std");

/// A key/value pair used by the capability and security matrices. Values are
/// always explicit ("enabled", "unavailable", "not_applicable", ...), never a
/// bare "unknown".
pub const Pair = struct {
    key: []const u8,
    value: []const u8,
};

pub const List = struct {
    arena: std.mem.Allocator,
    items: std.ArrayListUnmanaged(Pair) = .{},

    pub fn init(arena: std.mem.Allocator) List {
        return .{ .arena = arena };
    }

    pub fn add(self: *List, key: []const u8, value: []const u8) void {
        self.items.append(self.arena, .{
            .key = self.arena.dupe(u8, key) catch return,
            .value = self.arena.dupe(u8, value) catch return,
        }) catch return;
    }

    pub fn addFmt(self: *List, key: []const u8, comptime fmt: []const u8, args: anytype) void {
        const value = std.fmt.allocPrint(self.arena, fmt, args) catch return;
        self.add(key, value);
    }

    pub fn get(self: *const List, key: []const u8) ?[]const u8 {
        for (self.items.items) |item| {
            if (std.mem.eql(u8, item.key, key)) return item.value;
        }
        return null;
    }

    pub fn slice(self: *const List) []const Pair {
        return self.items.items;
    }
};
