const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const running_mod = @import("running.zig");
const hardware_mod = @import("hardware.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const PstoreRecord = struct {
    name: []const u8,
    current_boot: bool,
    summary: []const u8,
};

pub const Assessment = struct {
    level: []const u8 = "healthy",
    reasons: []const []const u8 = &.{},
    taint: []const []const u8 = &.{},
    crash_last_boot: []const u8 = "none",
    current_boot_crash: bool = false,
    pstore_records: []const PstoreRecord = &.{},
    kmsg_readable: bool = false,
};

const Severity = enum(u8) { healthy = 0, warning = 1, degraded = 2, critical = 3 };

fn raise(current: *Severity, next: Severity) void {
    if (@intFromEnum(next) > @intFromEnum(current.*)) current.* = next;
}

const Keywords = struct {
    panic: bool = false,
    bug: bool = false,
    oops: bool = false,
    warn: bool = false,
    hard_lockup: bool = false,
    soft_lockup: bool = false,
    hung_task: bool = false,
    rcu_stall: bool = false,

    fn scan(self: *Keywords, text: []const u8) void {
        if (std.mem.indexOf(u8, text, "Kernel panic") != null) self.panic = true;
        if (std.mem.indexOf(u8, text, "BUG:") != null) self.bug = true;
        if (std.mem.indexOf(u8, text, "Oops") != null) self.oops = true;
        if (std.mem.indexOf(u8, text, "WARNING:") != null or std.mem.indexOf(u8, text, "Warn") != null) self.warn = true;
        if (std.mem.indexOf(u8, text, "hard LOCKUP") != null or std.mem.indexOf(u8, text, "Hard LOCKUP") != null) self.hard_lockup = true;
        if (std.mem.indexOf(u8, text, "soft lockup") != null or std.mem.indexOf(u8, text, "softlockup") != null) self.soft_lockup = true;
        if (std.mem.indexOf(u8, text, "hung task") != null or std.mem.indexOf(u8, text, "hung_task") != null) self.hung_task = true;
        if (std.mem.indexOf(u8, text, "RCU stall") != null or std.mem.indexOf(u8, text, "rcu_sched detected stalls") != null) self.rcu_stall = true;
    }
};

fn readKmsg(a: Allocator, roots: roots_mod.Roots, errs: *errors.List, keywords: *Keywords) bool {
    const path = fs.join(a, &.{ roots.dev, "kmsg" }) catch return false;
    const fd = std.posix.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0) catch |err| {
        errs.add("health.kmsg", err);
        return false;
    };
    defer std.posix.close(fd);

    const buf = a.alloc(u8, 512 * 1024) catch return false;
    var total: usize = 0;
    while (total < buf.len) {
        const n = std.posix.read(fd, buf[total..]) catch |err| switch (err) {
            error.WouldBlock => break,
            else => break,
        };
        if (n == 0) break;
        total += n;
    }
    if (total == 0) return false;
    keywords.scan(buf[0..total]);
    return true;
}

fn classifyPstore(a: Allocator, content: []const u8) []const u8 {
    if (std.mem.indexOf(u8, content, "Kernel panic") != null) return "panic";
    if (std.mem.indexOf(u8, content, "BUG:") != null) return "bug";
    if (std.mem.indexOf(u8, content, "Oops") != null) return "oops";
    if (std.mem.indexOf(u8, content, "hard LOCKUP") != null) return "hard_lockup";
    if (std.mem.indexOf(u8, content, "soft lockup") != null) return "soft_lockup";
    if (std.mem.indexOf(u8, content, "WARNING:") != null) return "warning";
    _ = a;
    return "other";
}

pub fn probe(
    a: Allocator,
    roots: roots_mod.Roots,
    running: running_mod.Info,
    hardware: hardware_mod.Info,
    errs: *errors.List,
) Assessment {
    var result: Assessment = .{ .taint = running.taint };

    var severity: Severity = .healthy;
    var reasons: std.ArrayListUnmanaged([]const u8) = .{};

    const addReason = struct {
        fn add(list: *std.ArrayListUnmanaged([]const u8), allocator: Allocator, text: []const u8) void {
            const copy = std.fmt.allocPrint(allocator, "{s}", .{text}) catch return;
            list.append(allocator, copy) catch return;
        }
    }.add;

    if (running.taint.len > 0) {
        raise(&severity, .warning);
        const joined = std.mem.join(a, ", ", running.taint) catch "";
        addReason(&reasons, a, std.fmt.allocPrint(a, "Kernel taint: {s}.", .{joined}) catch "");
    }
    if (@import("taint.zig").has(running.taint_mask, "kernel_died")) {
        raise(&severity, .warning);
        addReason(&reasons, a, "The kernel reported a previous fatal condition.");
    }

    // pstore records, split by boot.
    {
        const dir = roots.sysPath(a, "fs/pstore") catch "";
        if (dir.len > 0 and fs.isDir(dir)) {
            var records: std.ArrayListUnmanaged(PstoreRecord) = .{};
            const names = fs.listNames(a, dir) catch &.{};
            for (names) |name| {
                const path = fs.join(a, &.{ dir, name }) catch continue;
                const content = fs.readFileAlloc(a, path, 4 * 1024 * 1024) catch |err| {
                    errs.add("health.pstore", err);
                    continue;
                };
                const mtime_ns = fs.mtimeNanos(path) catch 0;
                const mtime_usec: i64 = @intCast(@divTrunc(mtime_ns, 1000));
                const current = running.boot_time_usec > 0 and mtime_usec >= running.boot_time_usec;
                const category = classifyPstore(a, content);
                const summary = std.fmt.allocPrint(a, "A {s} record from {s} boot.", .{ category, if (current) "the current" else "a previous" }) catch "";
                records.append(a, .{ .name = name, .current_boot = current, .summary = summary }) catch {};
                if (current) {
                    if (std.mem.eql(u8, category, "panic") or std.mem.eql(u8, category, "bug") or std.mem.eql(u8, category, "hard_lockup")) {
                        raise(&severity, .critical);
                        result.current_boot_crash = true;
                        addReason(&reasons, a, std.fmt.allocPrint(a, "A {s} record was added for the current boot.", .{category}) catch "");
                    } else if (std.mem.eql(u8, category, "oops") or std.mem.eql(u8, category, "soft_lockup")) {
                        raise(&severity, .degraded);
                        addReason(&reasons, a, std.fmt.allocPrint(a, "A {s} record was added for the current boot.", .{category}) catch "");
                    } else if (std.mem.eql(u8, category, "warning")) {
                        raise(&severity, .warning);
                        addReason(&reasons, a, "A kernel warning was recorded for the current boot.");
                    }
                } else {
                    if (std.mem.eql(u8, category, "panic")) {
                        result.crash_last_boot = "Kernel panic recorded in pstore.";
                    } else if (std.mem.eql(u8, category, "oops")) {
                        if (std.mem.eql(u8, result.crash_last_boot, "none")) {
                            result.crash_last_boot = "Kernel oops recorded in pstore.";
                        }
                    }
                }
            }
            result.pstore_records = records.items;
        } else {
            errs.addReason("health.pstore", "capability_absent");
        }
    }

    // Kernel log ring buffer, when readable.
    {
        var keywords: Keywords = .{};
        result.kmsg_readable = readKmsg(a, roots, errs, &keywords);
        if (keywords.panic or keywords.bug or keywords.hard_lockup) {
            raise(&severity, .critical);
            if (keywords.panic) addReason(&reasons, a, "Kernel panic in the kernel log.");
            if (keywords.bug) addReason(&reasons, a, "Kernel BUG in the kernel log.");
            if (keywords.hard_lockup) addReason(&reasons, a, "Hard lockup in the kernel log.");
        }
        if (keywords.oops or keywords.soft_lockup or keywords.hung_task or keywords.rcu_stall) {
            raise(&severity, .degraded);
            if (keywords.oops) addReason(&reasons, a, "Kernel oops in the kernel log.");
            if (keywords.soft_lockup) addReason(&reasons, a, "Soft lockup in the kernel log.");
            if (keywords.hung_task) addReason(&reasons, a, "Hung task in the kernel log.");
            if (keywords.rcu_stall) addReason(&reasons, a, "RCU stall in the kernel log.");
        }
        if (keywords.warn) {
            raise(&severity, .warning);
            addReason(&reasons, a, "Kernel warning in the kernel log.");
        }
    }

    // Hardware error counters.
    if (hardware.ue_count > 0) {
        raise(&severity, .degraded);
        addReason(&reasons, a, std.fmt.allocPrint(a, "{d} uncorrected hardware memory errors.", .{hardware.ue_count}) catch "");
    }
    if (hardware.aer_fatal > 0) {
        raise(&severity, .degraded);
        addReason(&reasons, a, std.fmt.allocPrint(a, "{d} fatal PCIe errors.", .{hardware.aer_fatal}) catch "");
    }
    if (hardware.ce_count > 0 or hardware.aer_correctable > 0) {
        raise(&severity, .warning);
        addReason(&reasons, a, std.fmt.allocPrint(a, "{d} corrected memory errors and {d} correctable PCIe errors.", .{
            hardware.ce_count,
            hardware.aer_correctable,
        }) catch "");
    }

    result.level = switch (severity) {
        .healthy => "healthy",
        .warning => "warning",
        .degraded => "degraded",
        .critical => "critical",
    };
    result.reasons = reasons.items;
    return result;
}

pub fn toHealthState(a: Allocator, assessment: Assessment, recent_events: []const []const u8) iface.HealthState {
    _ = a;
    return .{
        .level = assessment.level,
        .reasons = assessment.reasons,
        .taint = assessment.taint,
        .recent_events = recent_events,
    };
}
