const std = @import("std");
const iface = @import("kernelInterface");
const identity = @import("../state/identity.zig");
const version = @import("../util/version.zig");

pub const Allocator = std.mem.Allocator;

pub const Input = struct {
    running: iface.KernelIdentity,
    boot_target: iface.KernelIdentity,
    installed: []const iface.KernelIdentity,
    initramfs_status: []const u8 = "compatible",
    microcode_status: []const u8 = "compatible",
    default_changed: bool = false,
    default_change_is_required: bool = false,
};

pub const Result = struct {
    required: bool = false,
    severity: []const u8 = "none",
    reasons: []const []const u8 = &.{},
};

const severity_none: u8 = 0;
const severity_advised: u8 = 1;
const severity_required: u8 = 2;

pub fn newerInstalled(installed: []const iface.KernelIdentity, running: iface.KernelIdentity) bool {
    for (installed) |item| {
        if (identity.equals(item, running)) continue;
        if (version.greaterThan(item.release, running.release)) return true;
    }
    return false;
}

pub fn runningRemoved(installed: []const iface.KernelIdentity, running: iface.KernelIdentity) bool {
    return identity.findInstalled(installed, running) == null;
}

/// Aggregate the independent reboot-required signals. The result is always
/// recomputed from current state; "reboot required" is never persisted.
pub fn evaluate(a: Allocator, input: Input) !Result {
    var severity: u8 = severity_none;
    var reasons: std.ArrayListUnmanaged([]const u8) = .{};

    const same_as_target = identity.equals(input.running, input.boot_target);
    if (!same_as_target) {
        severity = severity_required;
        if (!identity.sameRelease(input.running, input.boot_target)) {
            try reasons.append(a, try std.fmt.allocPrint(
                a,
                "The running kernel {s} is not the next boot target {s}.",
                .{ input.running.release, input.boot_target.release },
            ));
        } else {
            try reasons.append(a, try std.fmt.allocPrint(
                a,
                "The boot target is kernel {s} with a different image identity than the running kernel.",
                .{input.boot_target.release},
            ));
        }
    }

    if (runningRemoved(input.installed, input.running)) {
        severity = severity_required;
        try reasons.append(a, try std.fmt.allocPrint(
            a,
            "Running kernel {s} is no longer present on disk.",
            .{input.running.release},
        ));
    }

    if (input.default_changed) {
        if (input.default_change_is_required) {
            severity = severity_required;
            try reasons.append(a, "The default boot entry changed since this boot and policy requires a reboot.");
        } else {
            if (severity < severity_advised) severity = severity_advised;
            try reasons.append(a, "The default boot entry changed since this boot.");
        }
    }

    if (std.mem.eql(u8, input.initramfs_status, "newer_than_kernel")) {
        if (severity < severity_advised) severity = severity_advised;
        try reasons.append(a, "The initramfs for the boot target is newer than its kernel image.");
    }

    if (std.mem.eql(u8, input.microcode_status, "updated_not_loaded")) {
        severity = severity_required;
        try reasons.append(a, "A newer microcode revision is installed but not loaded.");
    }

    if (identity.sameRelease(input.running, input.boot_target) and
        input.running.image_hash != null and input.boot_target.image_hash != null and
        !std.mem.eql(u8, input.running.image_hash.?, input.boot_target.image_hash.?))
    {
        severity = severity_required;
        try reasons.append(a, "The kernel image was replaced without a version change.");
    }

    const severity_name: []const u8 = switch (severity) {
        severity_required => "required",
        severity_advised => "advised",
        else => "none",
    };

    return .{
        .required = severity == severity_required,
        .severity = severity_name,
        .reasons = reasons.items,
    };
}

pub fn buildState(a: Allocator, input: Input, result: Result) !iface.RebootRequired {
    _ = a;
    return .{
        .required = result.required,
        .severity = result.severity,
        .reasons = result.reasons,
        .running = input.running,
        .boot_target = input.boot_target,
    };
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

test "reboot severity aggregation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const running = kernel("6.8.0", "aaaa");
    const target = kernel("6.8.1", "bbbb");
    const installed = [_]iface.KernelIdentity{ running, target };

    const r = try evaluate(a, .{
        .running = running,
        .boot_target = target,
        .installed = &installed,
    });
    try testing.expect(r.required);
    try testing.expectEqualStrings("required", r.severity);
    try testing.expect(r.reasons.len >= 1);
}

test "reboot not required when running is the boot target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const running = kernel("6.8.0", "aaaa");
    const installed = [_]iface.KernelIdentity{running};

    const r = try evaluate(a, .{
        .running = running,
        .boot_target = running,
        .installed = &installed,
    });
    try testing.expect(!r.required);
    try testing.expectEqualStrings("none", r.severity);
    try testing.expectEqual(@as(usize, 0), r.reasons.len);
}

test "advised severity for initramfs newer and changed default" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const running = kernel("6.8.0", "aaaa");
    const installed = [_]iface.KernelIdentity{running};

    const r = try evaluate(a, .{
        .running = running,
        .boot_target = running,
        .installed = &installed,
        .initramfs_status = "newer_than_kernel",
        .default_changed = true,
    });
    try testing.expect(!r.required);
    try testing.expectEqualStrings("advised", r.severity);
    try testing.expectEqual(@as(usize, 2), r.reasons.len);
}

test "microcode forces required severity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const running = kernel("6.8.0", "aaaa");
    const installed = [_]iface.KernelIdentity{running};

    const r = try evaluate(a, .{
        .running = running,
        .boot_target = running,
        .installed = &installed,
        .microcode_status = "updated_not_loaded",
    });
    try testing.expect(r.required);
    try testing.expectEqualStrings("required", r.severity);
}

test "newer installed kernel alone does not require a reboot" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const running = kernel("6.8.0", "aaaa");
    const newer = kernel("6.9.0", "bbbb");
    const installed = [_]iface.KernelIdentity{ running, newer };

    const r = try evaluate(a, .{
        .running = running,
        .boot_target = running,
        .installed = &installed,
    });
    try testing.expect(!r.required);
    try testing.expect(newerInstalled(&installed, running));
}
