const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const Info = struct {
    edac_present: bool = false,
    ce_count: u64 = 0,
    ue_count: u64 = 0,
    aer_present: bool = false,
    aer_correctable: u64 = 0,
    aer_fatal: u64 = 0,
    mce_reported: bool = false,
};

fn parseTotal(a: Allocator, path: []const u8, needle: []const u8) u64 {
    const text = fs.readFileAlloc(a, path, 256 * 1024) catch return 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, needle)) continue;
        const value = std.mem.trim(u8, trimmed[needle.len..], " \t");
        return std.fmt.parseInt(u64, value, 0) catch 0;
    }
    return 0;
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) Info {
    var info: Info = .{};

    // EDAC memory controller counters.
    {
        const dir = roots.sysPath(a, "devices/system/edac/mc") catch "";
        if (dir.len > 0 and fs.isDir(dir)) {
            info.edac_present = true;
            const names = fs.listNames(a, dir) catch &.{};
            for (names) |name| {
                if (!std.mem.startsWith(u8, name, "mc")) continue;
                const ce_path = fs.join(a, &.{ dir, name, "ce_count" }) catch continue;
                const ue_path = fs.join(a, &.{ dir, name, "ue_count" }) catch continue;
                info.ce_count += fs.readU64File(a, ce_path) catch 0;
                info.ue_count += fs.readU64File(a, ue_path) catch 0;
            }
        } else {
            errs.addReason("hardware.edac", "capability_absent");
        }
    }

    // PCIe Advanced Error Reporting counters.
    {
        const dir = roots.sysPath(a, "bus/pci/devices") catch "";
        if (dir.len > 0 and fs.isDir(dir)) {
            const names = fs.listNames(a, dir) catch &.{};
            for (names) |name| {
                const corr = fs.join(a, &.{ dir, name, "aer_dev_correctable" }) catch continue;
                const fatal = fs.join(a, &.{ dir, name, "aer_dev_fatal" }) catch continue;
                if (fs.exists(corr)) {
                    info.aer_present = true;
                    info.aer_correctable += parseTotal(a, corr, "TOTAL");
                }
                if (fs.exists(fatal)) {
                    info.aer_present = true;
                    info.aer_fatal += parseTotal(a, fatal, "TOTAL");
                }
            }
            if (!info.aer_present) errs.addReason("hardware.aer", "capability_absent");
        } else {
            errs.addReason("hardware.aer", "capability_absent");
        }
    }

    // Presence of firmware error record tables. The kernel does not expose MCE
    // records directly, so this is only a capability signal.
    {
        const tables = roots.sysPath(a, "firmware/acpi/tables") catch "";
        if (tables.len > 0 and fs.isDir(tables)) {
            const bert = roots.sysPath(a, "firmware/acpi/tables/BERT") catch "";
            const hest = roots.sysPath(a, "firmware/acpi/tables/HEST") catch "";
            info.mce_reported = (bert.len > 0 and fs.exists(bert)) or (hest.len > 0 and fs.exists(hest));
        }
    }

    return info;
}
