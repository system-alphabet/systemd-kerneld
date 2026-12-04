const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const Result = struct {
    status: []const u8 = "probe_failed",
    loaded: u64 = 0,
    installed: ?u64 = null,
    detail: []const u8 = "",
};

const CpuInfo = struct {
    vendor: []const u8 = "",
    family: u64 = 0,
    model: u64 = 0,
    stepping: u64 = 0,
};

fn parseCpuInfo(a: Allocator, roots: roots_mod.Roots) CpuInfo {
    var info: CpuInfo = .{};
    const path = roots.procPath(a, "cpuinfo") catch return info;
    const text = fs.readFileAlloc(a, path, 1024 * 1024) catch return info;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (std.mem.eql(u8, key, "vendor_id")) info.vendor = a.dupe(u8, value) catch "";
        if (std.mem.eql(u8, key, "cpu family")) info.family = std.fmt.parseInt(u64, value, 10) catch info.family;
        if (std.mem.eql(u8, key, "model")) info.model = std.fmt.parseInt(u64, value, 10) catch info.model;
        if (std.mem.eql(u8, key, "stepping")) info.stepping = std.fmt.parseInt(u64, value, 10) catch info.stepping;
    }
    return info;
}

fn loadedRevision(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) u64 {
    var max: u64 = 0;
    var found = false;
    const cpu_dir = roots.sysPath(a, "devices/system/cpu") catch return 0;
    const names = fs.listNames(a, cpu_dir) catch &.{};
    for (names) |name| {
        if (!std.mem.startsWith(u8, name, "cpu") or name.len <= 3) continue;
        if (!std.ascii.isDigit(name[3])) continue;
        const path = fs.join(a, &.{ cpu_dir, name, "microcode", "revision" }) catch continue;
        const value = fs.readU64File(a, path) catch continue;
        found = true;
        if (value > max) max = value;
    }
    if (!found) {
        const fallback = roots.sysPath(a, "devices/system/cpu/microcode/version") catch "";
        if (fallback.len > 0) {
            if (fs.readU64File(a, fallback) catch null) |value| {
                return value;
            }
        }
        errs.addReason("microcode.loaded", "capability_absent");
    }
    return max;
}

fn intelInstalledRevision(a: Allocator, roots: roots_mod.Roots, info: CpuInfo) ?u64 {
    _ = roots;
    const candidates: [3][]const u8 = .{
        "/lib/firmware/intel-ucode",
        "/usr/lib/firmware/intel-ucode",
        "/lib/firmware/updates/intel-ucode",
    };
    for (candidates) |dir| {
        if (!fs.isDir(dir)) continue;
        const file_name = std.fmt.allocPrint(a, "{x:0>2}-{x:0>2}-{x:0>2}", .{
            info.family & 0xff,
            info.model & 0xff,
            info.stepping & 0xff,
        }) catch return null;
        const path = fs.join(a, &.{ dir, file_name }) catch continue;
        const data = fs.readFileAlloc(a, path, 4096) catch continue;
        if (data.len < 48) continue;
        return std.mem.readInt(u32, data[4..][0..4], .little);
    }
    return null;
}

fn amdInstalledRevision(a: Allocator, info: CpuInfo) ?u64 {
    const dir = "/lib/firmware/amd-ucode";
    if (!fs.isDir(dir)) return null;
    const path = std.fmt.allocPrint(a, "{s}/microcode_amd_fam{x:0>2}h.bin", .{ dir, info.family & 0xff }) catch return null;
    const data = fs.readFileAlloc(a, path, 1024 * 1024) catch return null;
    if (data.len < 20) return null;
    // Container: 4 byte magic, 16 byte equivalence id, then (type, size) sections.
    var pos: usize = 20;
    var max: u64 = 0;
    while (pos + 8 <= data.len) {
        const section_type = std.mem.readInt(u32, data[pos..][0..4], .little);
        const size = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
        pos += 8;
        if (size == 0 or pos + size > data.len) break;
        if (section_type == 1 and size >= 48) {
            // AMD patch header: revision is the second 32-bit word of the patch.
            const revision = std.mem.readInt(u32, data[pos + 4 ..][0..4], .little);
            if (revision > max) max = revision;
        }
        pos += size;
    }
    return if (max > 0) max else null;
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) Result {
    var result: Result = .{};
    result.loaded = loadedRevision(a, roots, errs);
    if (result.loaded == 0) {
        result.status = "not_supported";
        result.detail = "The platform does not expose loaded microcode revisions.";
        return result;
    }

    const cpu = parseCpuInfo(a, roots);
    if (std.mem.indexOf(u8, cpu.vendor, "Intel") != null) {
        result.installed = intelInstalledRevision(a, roots, cpu);
    } else if (std.mem.indexOf(u8, cpu.vendor, "AMD") != null) {
        result.installed = amdInstalledRevision(a, cpu);
    }

    if (result.installed == null) {
        result.status = "capability_absent";
        result.detail = "The installed microcode revision could not be determined.";
        errs.addReason("microcode.installed", "capability_absent");
        return result;
    }

    const installed = result.installed.?;
    if (installed > result.loaded) {
        result.status = "updated_not_loaded";
        result.detail = "The installed microcode is newer than the loaded revision.";
    } else {
        result.status = "compatible";
        result.detail = "The loaded microcode is up to date.";
    }
    return result;
}
