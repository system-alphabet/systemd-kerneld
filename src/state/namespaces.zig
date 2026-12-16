const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const allowed_kinds = [_][]const u8{
    "cgroup",
    "ipc",
    "mnt",
    "net",
    "pid",
    "time",
    "user",
    "uts",
};

pub fn isAllowedKind(kind: []const u8) bool {
    for (allowed_kinds) |allowed| {
        if (std.mem.eql(u8, kind, allowed)) return true;
    }
    return false;
}

const Group = struct {
    kind: []const u8,
    inode: i64,
    pids: std.ArrayListUnmanaged(i64) = .{},
};

fn parseInode(text: []const u8) ?i64 {
    if (std.mem.indexOfScalar(u8, text, '[')) |start| {
        if (std.mem.indexOfScalarPos(u8, text, start, ']')) |end| {
            const digits = text[start + 1 .. end];
            if (digits.len > 0) return std.fmt.parseInt(i64, digits, 10) catch null;
        }
    }
    if (std.mem.indexOfScalar(u8, text, ':')) |colon| {
        const digits = std.mem.trim(u8, text[colon + 1 ..], " \t\r\n");
        if (digits.len > 0) return std.fmt.parseInt(i64, digits, 10) catch null;
    }
    return null;
}

fn readNamespaceTarget(a: Allocator, path: []const u8) ?[]const u8 {
    var buf: [256]u8 = undefined;
    if (std.fs.cwd().readLink(path, &buf)) |target| {
        return a.dupe(u8, target) catch null;
    } else |_| {}
    return fs.readTrimmed(a, path, 128) catch null;
}

/// Group every process namespace visible through `proc` by kind and inode.
/// Processes that disappear while scanning are ignored; only a failure to
/// enumerate `proc` itself is reported as a detection error.
pub fn probe(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) []const iface.Namespace {
    const proc_names = fs.listNames(a, roots.proc) catch |err| {
        errs.add("namespaces", err);
        return &.{};
    };

    var groups: std.ArrayListUnmanaged(Group) = .{};
    var index: std.StringHashMapUnmanaged(usize) = .{};

    for (proc_names) |name| {
        const pid = std.fmt.parseInt(i64, name, 10) catch continue;
        const ns_leaf = std.fmt.allocPrint(a, "{s}/ns", .{name}) catch continue;
        const ns_dir = roots.procPath(a, ns_leaf) catch continue;
        const entries = fs.listNames(a, ns_dir) catch continue;
        for (entries) |kind| {
            if (!isAllowedKind(kind)) continue;
            const path = fs.join(a, &.{ ns_dir, kind }) catch continue;
            const target = readNamespaceTarget(a, path) orelse continue;
            const inode = parseInode(target) orelse continue;
            const key = std.fmt.allocPrint(a, "{s}:{d}", .{ kind, inode }) catch continue;
            const gop = index.getOrPut(a, key) catch continue;
            if (!gop.found_existing) {
                gop.value_ptr.* = groups.items.len;
                groups.append(a, .{
                    .kind = a.dupe(u8, kind) catch continue,
                    .inode = inode,
                }) catch continue;
            }
            const group = &groups.items[gop.value_ptr.*];
            if (group.pids.items.len == 0 or group.pids.items[group.pids.items.len - 1] != pid) {
                group.pids.append(a, pid) catch continue;
            }
        }
    }

    const out = a.alloc(iface.Namespace, groups.items.len) catch return &.{};
    for (groups.items, 0..) |*group, i| {
        std.mem.sort(i64, group.pids.items, {}, std.sort.asc(i64));
        const id = std.fmt.allocPrint(a, "{s}:[{d}]", .{ group.kind, group.inode }) catch "";
        out[i] = .{
            .kind = group.kind,
            .inode = group.inode,
            .id = id,
            .processes = group.pids.items,
        };
    }
    std.mem.sort(iface.Namespace, out, {}, struct {
        fn lessThan(_: void, lhs: iface.Namespace, rhs: iface.Namespace) bool {
            const order = std.mem.order(u8, lhs.kind, rhs.kind);
            if (order != .eq) return order == .lt;
            return lhs.inode < rhs.inode;
        }
    }.lessThan);
    return out;
}
