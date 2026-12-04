const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");

pub const Allocator = std.mem.Allocator;

pub fn countList(text: []const u8) u64 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return 0;
    var total: u64 = 0;
    var it = std.mem.splitScalar(u8, trimmed, ',');
    while (it.next()) |part| {
        if (std.mem.indexOfScalar(u8, part, '-')) |dash| {
            const start = std.fmt.parseInt(u64, std.mem.trim(u8, part[0..dash], " "), 10) catch continue;
            const end = std.fmt.parseInt(u64, std.mem.trim(u8, part[dash + 1 ..], " "), 10) catch continue;
            if (end >= start) total += end - start + 1;
        } else {
            _ = std.fmt.parseInt(u64, std.mem.trim(u8, part, " "), 10) catch continue;
            total += 1;
        }
    }
    return total;
}

fn classifyVulnerability(text: []const u8) []const u8 {
    if (std.mem.indexOf(u8, text, "Not affected") != null) return "not_affected";
    if (std.mem.startsWith(u8, text, "Vulnerable")) return "vulnerable";
    if (std.mem.startsWith(u8, text, "Mitigation")) return "mitigated";
    if (std.mem.startsWith(u8, text, "Unknown")) return "not_supported";
    return "probe_failed";
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, list: *pair.List, errs: *errors.List) void {
    const cpu_dir = roots.sysPath(a, "devices/system/cpu") catch return;

    if (fs.readTrimmed(a, fs.join(a, &.{ cpu_dir, "online" }) catch "", 4096) catch null) |online| {
        list.addFmt("cpu.online", "{d}", .{countList(online)});
    }
    if (fs.readTrimmed(a, fs.join(a, &.{ cpu_dir, "present" }) catch "", 4096) catch null) |present| {
        list.addFmt("cpu.present", "{d}", .{countList(present)});
    }

    {
        const governor_path = fs.join(a, &.{ cpu_dir, "cpu0/cpufreq/scaling_governor" }) catch "";
        if (governor_path.len > 0) {
            if (fs.readTrimmed(a, governor_path, 64) catch null) |governor| {
                list.add("cpu.governor", governor);
            } else {
                list.add("cpu.governor", "unavailable");
                errs.addReason("capabilities.cpu.governor", "capability_absent");
            }
        }
    }

    {
        const vuln_dir = fs.join(a, &.{ cpu_dir, "vulnerabilities" }) catch "";
        if (vuln_dir.len > 0 and fs.isDir(vuln_dir)) {
            const names = fs.listNames(a, vuln_dir) catch &.{};
            for (names) |name| {
                const path = fs.join(a, &.{ vuln_dir, name }) catch continue;
                const text = fs.readTrimmed(a, path, 4096) catch |err| {
                    errs.add("capabilities.cpu.vulnerabilities", err);
                    continue;
                };
                const state = classifyVulnerability(text);
                const key = std.fmt.allocPrint(a, "cpu.vulnerabilities.{s}", .{name}) catch continue;
                list.add(key, state);
                if (std.mem.eql(u8, state, "not_supported")) {
                    errs.addReason("capabilities.cpu.vulnerabilities", "capability_absent");
                }
            }
        } else {
            list.add("cpu.vulnerabilities", "unavailable");
            errs.addReason("capabilities.cpu.vulnerabilities", "capability_absent");
        }
    }
}
