const std = @import("std");
const iface = @import("kernelInterface");
const identity = @import("../state/identity.zig");
const json = @import("../persist/json.zig");

pub const Allocator = std.mem.Allocator;

pub const file_name = "notify.json";

pub const State = struct {
    phase: []const u8 = "idle",
    running_key: []const u8 = "",
    boot_target_key: []const u8 = "",
    last_notified_usec: i64 = 0,
};

pub const Action = enum { none, notify, remind };

fn keyOf(a: Allocator, item: iface.KernelIdentity) ![]const u8 {
    if (item.build_id.len > 0) return a.dupe(u8, item.build_id);
    if (item.image_hash) |hash| return a.dupe(u8, hash);
    return a.dupe(u8, item.release);
}

/// Notification state machine:
/// idle -> notified_pending (one notification) -> idle after reboot.
/// A different (running, boot target) tuple starts a new episode. Reminders
/// are optional and rate limited.
pub fn decide(
    a: Allocator,
    state: *State,
    running: iface.KernelIdentity,
    boot_target: iface.KernelIdentity,
    now_usec: i64,
    reminders_enabled: bool,
    reminder_interval_hours: i64,
) !Action {
    if (identity.equals(running, boot_target)) {
        state.phase = "idle";
        state.running_key = "";
        state.boot_target_key = "";
        return .none;
    }

    const running_key = try keyOf(a, running);
    const target_key = try keyOf(a, boot_target);
    const same_tuple = std.mem.eql(u8, state.running_key, running_key) and
        std.mem.eql(u8, state.boot_target_key, target_key) and
        std.mem.eql(u8, state.phase, "notified_pending");

    if (!same_tuple) {
        state.phase = "notified_pending";
        state.running_key = running_key;
        state.boot_target_key = target_key;
        state.last_notified_usec = now_usec;
        return .notify;
    }

    if (reminders_enabled and reminder_interval_hours > 0) {
        const interval_usec = reminder_interval_hours * 60 * 60 * std.time.us_per_s;
        if (state.last_notified_usec == 0 or now_usec - state.last_notified_usec >= interval_usec) {
            state.last_notified_usec = now_usec;
            return .remind;
        }
    }
    return .none;
}

pub fn load(a: Allocator, state_dir: []const u8) !State {
    return (try json.readValue(State, a, state_dir, file_name)) orelse .{};
}

pub fn save(a: Allocator, state_dir: []const u8, state: State) !void {
    try json.writeValue(a, state_dir, file_name, state);
}

const testing = std.testing;

fn kernel(release: []const u8, build_id: []const u8) iface.KernelIdentity {
    return .{
        .release = release,
        .version = "",
        .build_id = build_id,
        .architecture = "x86_64",
        .image_hash = null,
        .image_path = "/boot/vmlinuz",
        .signature_status = null,
        .source = "test",
    };
}

test "notification deduplication state machine" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var state: State = .{};
    const running = kernel("6.8.0", "aaaa");
    const target = kernel("6.8.1", "bbbb");
    const hour = 60 * 60 * std.time.us_per_s;

    try testing.expectEqual(Action.notify, try decide(a, &state, running, target, 1000, true, 24));
    try testing.expectEqualStrings("notified_pending", state.phase);
    try testing.expectEqual(Action.none, try decide(a, &state, running, target, 2000, true, 24));
    try testing.expectEqual(Action.remind, try decide(a, &state, running, target, 1000 + 25 * hour, true, 24));

    // Reboot into the target: state resets.
    try testing.expectEqual(Action.none, try decide(a, &state, target, target, 5000, true, 24));
    try testing.expectEqualStrings("idle", state.phase);

    // Boot target reverts to the running kernel: reset without notification.
    try testing.expectEqual(Action.none, try decide(a, &state, running, running, 6000, true, 24));

    // A new tuple starts a new episode.
    const target2 = kernel("6.9.0", "cccc");
    try testing.expectEqual(Action.notify, try decide(a, &state, target, target2, 7000, true, 24));
}

test "reminders disabled suppresses repeat notifications" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var state: State = .{};
    const running = kernel("6.8.0", "aaaa");
    const target = kernel("6.8.1", "bbbb");
    const hour = 60 * 60 * std.time.us_per_s;

    try testing.expectEqual(Action.notify, try decide(a, &state, running, target, 0, false, 24));
    try testing.expectEqual(Action.none, try decide(a, &state, running, target, 100 * hour, false, 24));
}
