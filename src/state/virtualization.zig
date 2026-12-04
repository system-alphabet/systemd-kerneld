const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");

pub const Allocator = std.mem.Allocator;

pub const Info = struct {
    hypervisor: []const u8 = "none",
    product: []const u8 = "",
    container: bool = false,
    container_runtime: []const u8 = "",
};

fn readFirstLine(a: Allocator, roots: roots_mod.Roots, leaf: []const u8) []const u8 {
    const path = roots.sysPath(a, leaf) catch return "";
    return fs.readTrimmed(a, path, 4096) catch "";
}

fn detectContainer(a: Allocator, roots: roots_mod.Roots) struct { container: bool, runtime: []const u8 } {
    {
        const path = std.fs.path.join(a, &.{ roots.root, ".dockerenv" }) catch "";
        if (path.len > 0 and fs.exists(path)) return .{ .container = true, .runtime = "docker" };
    }
    {
        const path = std.fs.path.join(a, &.{ roots.run, ".containerenv" }) catch "";
        if (path.len > 0 and fs.exists(path)) return .{ .container = true, .runtime = "podman" };
    }
    inline for (.{ "docker", "kubepods", "lxc", "podman", "systemd-nspawn", "containerd" }) |needle| {
        const path = roots.procPath(a, "1/cgroup") catch "";
        if (path.len > 0) {
            if (fs.readFileAlloc(a, path, 64 * 1024) catch null) |text| {
                if (std.mem.indexOf(u8, text, needle) != null) {
                    return .{ .container = true, .runtime = needle };
                }
            }
        }
        const self_path = roots.procPath(a, "self/cgroup") catch "";
        if (self_path.len > 0 and path.len > 0 and !std.mem.eql(u8, path, self_path)) {
            if (fs.readFileAlloc(a, self_path, 64 * 1024) catch null) |text| {
                if (std.mem.indexOf(u8, text, needle) != null) {
                    return .{ .container = true, .runtime = needle };
                }
            }
        }
    }
    return .{ .container = false, .runtime = "" };
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, list: *pair.List, errs: *errors.List) Info {
    var info: Info = .{};
    const hypervisor_type = readFirstLine(a, roots, "hypervisor/type");
    info.product = readFirstLine(a, roots, "class/dmi/id/product_name");

    if (hypervisor_type.len > 0) {
        info.hypervisor = hypervisor_type;
    } else if (std.mem.indexOf(u8, info.product, "KVM") != null) {
        info.hypervisor = "kvm";
    } else if (std.mem.indexOf(u8, info.product, "VirtualBox") != null) {
        info.hypervisor = "virtualbox";
    } else if (std.mem.indexOf(u8, info.product, "VMware") != null) {
        info.hypervisor = "vmware";
    } else if (std.mem.indexOf(u8, info.product, "QEMU") != null) {
        info.hypervisor = "qemu";
    }

    const container = detectContainer(a, roots);
    info.container = container.container;
    info.container_runtime = container.runtime;

    list.add("virtualization.hypervisor", info.hypervisor);
    list.add("virtualization.product", if (info.product.len > 0) info.product else "unavailable");
    list.add("environment.container", if (info.container) "yes" else "no");
    if (info.container) {
        list.add("environment.container_runtime", info.container_runtime);
        errs.addReason("environment", "container_restricted");
    }
    if (info.hypervisor.len > 0 and !std.mem.eql(u8, info.hypervisor, "none")) {
        errs.addReason("environment.hypervisor", "virtualization_restricted");
    }
    return info;
}
