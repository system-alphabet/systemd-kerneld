const std = @import("std");
const iface = @import("kernelInterface");
const reasons = @import("../util/errors.zig");

/// Accumulates detection failures while the snapshot is being built. The
/// backing allocator is the snapshot arena, so failures cannot leak.
pub const List = struct {
    arena: std.mem.Allocator,
    items: std.ArrayListUnmanaged(iface.DetectionError) = .{},

    pub fn init(arena: std.mem.Allocator) List {
        return .{ .arena = arena };
    }

    pub fn add(self: *List, field: []const u8, err: anyerror) void {
        self.addReason(field, reasons.forError(err));
    }

    pub fn addReason(self: *List, field: []const u8, reason: []const u8) void {
        self.items.append(self.arena, .{
            .field = self.arena.dupe(u8, field) catch return,
            .reason = self.arena.dupe(u8, reason) catch return,
        }) catch return;
    }

    pub fn slice(self: *List) []const iface.DetectionError {
        return self.items.items;
    }
};

test "error list records known reasons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var list = List.init(arena.allocator());
    list.add("running.build_id", error.data_absent);
    list.add("running.image_hash", error.not_supported);
    try std.testing.expectEqual(@as(usize, 2), list.slice().len);
    try std.testing.expectEqualStrings("data_absent", list.slice()[0].reason);
}
