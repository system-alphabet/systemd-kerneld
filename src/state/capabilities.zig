const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");
const hardware_mod = @import("hardware.zig");
const cpu = @import("cpu.zig");
const memory = @import("memory.zig");
const modules = @import("modules.zig");
const power = @import("power.zig");
const watchdog = @import("watchdog.zig");
const virtualization = @import("virtualization.zig");

pub const Allocator = std.mem.Allocator;

fn hasLsm(a: Allocator, roots: roots_mod.Roots, needle: []const u8) bool {
    const path = roots.sysPath(a, "kernel/security/lsm") catch return false;
    const text = fs.readTrimmed(a, path, 4096) catch return false;
    return std.mem.indexOf(u8, text, needle) != null;
}

pub const Context = struct {
    hardware: hardware_mod.Info,
    installed: []const iface.KernelIdentity,
    release: []const u8 = "",
    service_interval_ms: ?u64 = null,
};

/// Build the full capability matrix. Missing kernel interfaces are reported as
/// `capability_absent` rather than as an "unknown" value.
pub fn collect(
    a: Allocator,
    roots: roots_mod.Roots,
    ctx: Context,
    errs: *errors.List,
) pair.List {
    var list = pair.List.init(a);

    {
        const path = roots.procPath(a, "sys/kernel/unprivileged_bpf_disabled") catch "";
        if (path.len > 0 and fs.exists(path)) {
            list.add("bpf", "available");
        } else {
            list.add("bpf", "unavailable");
            errs.addReason("capabilities.bpf", "capability_absent");
        }
    }

    {
        const path = roots.sysPath(a, "kernel/btf/vmlinux") catch "";
        list.add("btf", if (path.len > 0 and fs.exists(path)) "available" else "unavailable");
        if (path.len == 0 or !fs.exists(path)) {
            errs.addReason("capabilities.btf", "capability_absent");
        }
    }

    {
        const device = roots.devPath(a, "kvm") catch "";
        const module_path = roots.sysPath(a, "module/kvm") catch "";
        const available = (device.len > 0 and fs.exists(device)) or (module_path.len > 0 and fs.isDir(module_path));
        list.add("kvm", if (available) "available" else "unavailable");
        if (!available) errs.addReason("capabilities.kvm", "capability_absent");
    }

    {
        const dir = roots.sysPath(a, "class/iommu") catch "";
        const names = if (dir.len > 0) (fs.listNames(a, dir) catch &.{}) else &.{};
        list.add("iommu", if (names.len > 0) "enabled" else "disabled");
        if (dir.len == 0 or !fs.isDir(dir)) {
            errs.addReason("capabilities.iommu", "capability_absent");
        }
    }

    {
        list.add("landlock", if (hasLsm(a, roots, "landlock")) "enabled" else "disabled");
    }

    {
        const dir = roots.sysPath(a, "kernel/livepatch") catch "";
        const present = dir.len > 0 and fs.isDir(dir);
        list.add("livepatch", if (present) "available" else "unavailable");
        if (!present) errs.addReason("capabilities.livepatch", "capability_absent");
    }

    {
        const path = roots.sysPath(a, "kernel/kexec_loaded") catch "";
        const present = path.len > 0 and fs.exists(path);
        list.add("kexec", if (present) "available" else "unavailable");
        if (!present) errs.addReason("capabilities.kexec", "capability_absent");
    }

    list.add("edac", if (ctx.hardware.edac_present) "available" else "unavailable");
    list.add("aer", if (ctx.hardware.aer_present) "available" else "unavailable");
    list.add("mce", if (ctx.hardware.mce_reported) "firmware_reporting" else "unavailable");

    {
        const dir = roots.sysPath(a, "fs/pstore") catch "";
        list.add("pstore", if (dir.len > 0 and fs.isDir(dir)) "available" else "unavailable");
    }

    {
        list.add("efivarfs", if (fs.isDir(roots.efi_vars)) "available" else "unavailable");
    }

    {
        var uki: u64 = 0;
        for (ctx.installed) |item| {
            if (std.mem.endsWith(u8, item.image_path, ".efi")) uki += 1;
        }
        list.addFmt("uki", "{d} installed", .{uki});
    }

    {
        var tools: std.ArrayListUnmanaged([]const u8) = .{};
        const tool_paths = [_][]const u8{ "/usr/bin/dracut", "/usr/bin/mkinitcpio", "/usr/bin/update-initramfs", "/usr/sbin/update-initramfs" };
        for (tool_paths) |tool| {
            if (fs.exists(tool)) {
                tools.append(a, std.fs.path.basename(tool)) catch continue;
            }
        }
        if (tools.items.len > 0) {
            list.add("initramfs_tools", std.mem.join(a, ",", tools.items) catch "unavailable");
        } else {
            list.add("initramfs_tools", "unavailable");
        }
    }

    cpu.probe(a, roots, &list, errs);
    memory.probe(a, roots, &list, errs);
    modules.probe(a, roots, ctx.release, &list, errs);
    power.probe(a, roots, &list, errs);
    watchdog.probe(a, roots, ctx.service_interval_ms, &list, errs);
    _ = virtualization.probe(a, roots, &list, errs);

    return list;
}

pub fn toMap(a: Allocator, list: pair.List) !std.StringHashMapUnmanaged([]const u8) {
    var map: std.StringHashMapUnmanaged([]const u8) = .{};
    for (list.items.items) |item| {
        try map.put(a, item.key, item.value);
    }
    return map;
}
