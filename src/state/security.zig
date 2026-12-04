const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");

pub const Allocator = std.mem.Allocator;

pub const guid_secure_boot = "8be4df61-93ca-11d2-aa0d-00e098032b8c";

fn readSecureBoot(a: Allocator, roots: roots_mod.Roots, list: *pair.List, errs: *errors.List) void {
    const file_name = std.fmt.allocPrint(a, "SecureBoot-{s}", .{guid_secure_boot}) catch return;
    const path = fs.join(a, &.{ roots.efi_vars, file_name }) catch return;
    const data = fs.readFileAlloc(a, path, 64) catch |err| {
        list.add("secure_boot", "unavailable");
        errs.add("security.secure_boot", err);
        return;
    };
    if (data.len < 5) {
        list.add("secure_boot", "unavailable");
        errs.addReason("security.secure_boot", "data_inconsistent");
        return;
    }
    list.add("secure_boot", if (data[4] == 1) "enabled" else "disabled");
}

fn readLockdown(a: Allocator, roots: roots_mod.Roots, list: *pair.List, errs: *errors.List) void {
    const path = roots.sysPath(a, "kernel/security/lockdown") catch return;
    const text = fs.readTrimmed(a, path, 4096) catch |err| {
        list.add("lockdown", "unavailable");
        errs.add("security.lockdown", err);
        return;
    };
    if (std.mem.indexOfScalar(u8, text, '[')) |start| {
        if (std.mem.indexOfScalarPos(u8, text, start, ']')) |end| {
            list.add("lockdown", std.mem.trim(u8, text[start + 1 .. end], " \t"));
            return;
        }
    }
    list.add("lockdown", text);
}

fn readModuleSignature(a: Allocator, roots: roots_mod.Roots, list: *pair.List, errs: *errors.List) void {
    const path = roots.sysPath(a, "module/module/parameters/sig_enforce") catch return;
    const text = fs.readTrimmed(a, path, 16) catch |err| {
        list.add("module_signature_enforcement", "unavailable");
        errs.add("security.module_signature_enforcement", err);
        return;
    };
    if (std.mem.eql(u8, text, "Y") or std.mem.eql(u8, text, "1")) {
        list.add("module_signature_enforcement", "enforcing");
    } else {
        list.add("module_signature_enforcement", "permissive");
    }
}

fn readSysctl(a: Allocator, roots: roots_mod.Roots, leaf: []const u8, key: []const u8, list: *pair.List, errs: *errors.List) void {
    const path = roots.procPath(a, leaf) catch return;
    const text = fs.readTrimmed(a, path, 64) catch |err| {
        list.add(key, "unavailable");
        errs.add("security.sysctl", err);
        return;
    };
    list.add(key, text);
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) pair.List {
    var list = pair.List.init(a);
    readSecureBoot(a, roots, &list, errs);
    readLockdown(a, roots, &list, errs);
    readModuleSignature(a, roots, &list, errs);
    readSysctl(a, roots, "sys/kernel/kptr_restrict", "kptr_restrict", &list, errs);
    readSysctl(a, roots, "sys/kernel/dmesg_restrict", "dmesg_restrict", &list, errs);
    readSysctl(a, roots, "sys/kernel/perf_event_paranoid", "perf_event_paranoid", &list, errs);
    return list;
}

/// Human readable summary used by KernelState.security.
pub fn summaryLines(a: Allocator, pairs: []const pair.Pair) []const []const u8 {
    var lines: std.ArrayListUnmanaged([]const u8) = .{};
    for (pairs) |item| {
        const label = if (std.mem.eql(u8, item.key, "secure_boot"))
            "Secure Boot"
        else if (std.mem.eql(u8, item.key, "module_signature_enforcement"))
            "Module signature enforcement"
        else if (std.mem.eql(u8, item.key, "kptr_restrict"))
            "kptr_restrict"
        else if (std.mem.eql(u8, item.key, "dmesg_restrict"))
            "dmesg_restrict"
        else if (std.mem.eql(u8, item.key, "perf_event_paranoid"))
            "perf_event_paranoid"
        else
            "Lockdown";
        const line = std.fmt.allocPrint(a, "{s}: {s}", .{ label, item.value }) catch continue;
        lines.append(a, line) catch continue;
    }
    return lines.items;
}

pub fn value(pairs: []const pair.Pair, key: []const u8) ?[]const u8 {
    for (pairs) |item| {
        if (std.mem.eql(u8, item.key, key)) return item.value;
    }
    return null;
}
