const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const image = @import("image.zig");
const installed_mod = @import("installed.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const loader_guid = "4a67b082-0a4c-41cf-b6c7-440b29bb8c4f";

pub const Entry = struct {
    id: []const u8,
    title: []const u8,
    version: []const u8,
    linux: []const u8,
    initrd: []const []const u8,
    options: []const u8,
    conf_path: []const u8,
};

pub const Selection = struct {
    entry_id: []const u8 = "",
    source: []const u8 = "unrecognized",
    efi_reason: ?[]const u8 = null,
};

fn parseKeyValue(line: []const u8) ?struct { key: []const u8, value: []const u8 } {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] == '#') return null;
    const space = std.mem.indexOfAny(u8, trimmed, " \t") orelse return .{ .key = trimmed, .value = "" };
    const value = std.mem.trim(u8, trimmed[space..], " \t");
    const unquoted = if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"')
        value[1 .. value.len - 1]
    else
        value;
    return .{ .key = trimmed[0..space], .value = unquoted };
}

pub fn parseEntry(a: Allocator, path: []const u8, id: []const u8) !Entry {
    const text = try fs.readFileAlloc(a, path, 1024 * 1024);
    var entry: Entry = .{
        .id = try a.dupe(u8, id),
        .title = "",
        .version = "",
        .linux = "",
        .initrd = &.{},
        .options = "",
        .conf_path = try a.dupe(u8, path),
    };
    var initrd: std.ArrayListUnmanaged([]const u8) = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const pair = parseKeyValue(line) orelse continue;
        if (std.mem.eql(u8, pair.key, "title")) {
            entry.title = try a.dupe(u8, pair.value);
        } else if (std.mem.eql(u8, pair.key, "version")) {
            entry.version = try a.dupe(u8, pair.value);
        } else if (std.mem.eql(u8, pair.key, "linux") or std.mem.eql(u8, pair.key, "efi")) {
            if (entry.linux.len == 0) entry.linux = try a.dupe(u8, pair.value);
        } else if (std.mem.eql(u8, pair.key, "initrd")) {
            try initrd.append(a, try a.dupe(u8, pair.value));
        } else if (std.mem.eql(u8, pair.key, "options")) {
            entry.options = try a.dupe(u8, pair.value);
        }
    }
    entry.initrd = initrd.items;
    if (entry.version.len == 0 and entry.linux.len > 0) {
        const base = std.fs.path.basename(entry.linux);
        if (std.mem.lastIndexOfScalar(u8, base, '-')) |dash| {
            if (dash + 1 < base.len) entry.version = try a.dupe(u8, base[dash + 1 ..]);
        }
    }
    return entry;
}

pub fn loadEntries(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) ![]const Entry {
    const dir = try roots.bootPath(a, "loader/entries");
    const names = fs.listNames(a, dir) catch |err| blk: {
        if (err != error.data_absent) errs.add("boot.entries", err);
        break :blk &.{};
    };
    var entries: std.ArrayListUnmanaged(Entry) = .{};
    for (names) |name| {
        if (!std.mem.endsWith(u8, name, ".conf")) continue;
        const id = name[0 .. name.len - ".conf".len];
        const path = try fs.join(a, &.{ dir, name });
        const entry = parseEntry(a, path, id) catch |err| {
            errs.add("boot.entries", err);
            continue;
        };
        try entries.append(a, entry);
    }
    return entries.items;
}

fn decodeUtf16(a: Allocator, data: []const u8) ![]const u8 {
    if (data.len % 2 != 0) return error.data_inconsistent;
    var out: std.ArrayListUnmanaged(u8) = .{};
    var i: usize = 0;
    var units: [2]u16 = undefined;
    while (i < data.len) : (i += 2) {
        units[0] = std.mem.readInt(u16, data[i..][0..2], .little);
        if (units[0] == 0) break;
        if (units[0] >= 0xD800 and units[0] <= 0xDBFF and i + 4 <= data.len) {
            units[1] = std.mem.readInt(u16, data[i + 2 ..][0..2], .little);
            if (units[1] >= 0xDC00 and units[1] <= 0xDFFF) {
                const buf: [2]u16 = .{ units[0], units[1] };
                var utf8_buf: [4]u8 = undefined;
                const n = std.unicode.utf16LeToUtf8(&utf8_buf, &buf) catch return error.data_inconsistent;
                try out.appendSlice(a, utf8_buf[0..n]);
                i += 2;
                continue;
            }
        }
        var utf8_buf: [4]u8 = undefined;
        const n = std.unicode.utf16LeToUtf8(&utf8_buf, units[0..1]) catch return error.data_inconsistent;
        try out.appendSlice(a, utf8_buf[0..n]);
    }
    return out.items;
}

pub fn readEfiVariable(a: Allocator, roots: roots_mod.Roots, name: []const u8) !?[]const u8 {
    const file_name = try std.fmt.allocPrint(a, "{s}-{s}", .{ name, loader_guid });
    const path = try fs.join(a, &.{ roots.efi_vars, file_name });
    const data = fs.readFileAlloc(a, path, 64 * 1024) catch |err| {
        if (err == error.data_absent) return null;
        return err;
    };
    if (data.len <= 4) return null;
    const value = try decodeUtf16(a, data[4..]);
    if (value.len == 0) return null;
    return value;
}

fn loaderConfDefault(a: Allocator, roots: roots_mod.Roots) !?[]const u8 {
    const path = try roots.bootPath(a, "loader/loader.conf");
    const text = fs.readFileAlloc(a, path, 256 * 1024) catch |err| {
        if (err == error.data_absent) return null;
        return err;
    };
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const pair = parseKeyValue(line) orelse continue;
        if (std.mem.eql(u8, pair.key, "default")) {
            if (std.mem.eql(u8, pair.value, "@saved")) return null;
            return try a.dupe(u8, pair.value);
        }
    }
    return null;
}

pub fn select(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) Selection {
    var efi_reason: ?[]const u8 = null;
    if (!fs.isDir(roots.efi_vars)) {
        efi_reason = "not_applicable_in_environment";
    }

    if (efi_reason == null) {
        const one_shot = readEfiVariable(a, roots, "LoaderEntryOneShot") catch |err| blk: {
            efi_reason = @import("../util/errors.zig").forError(err);
            break :blk null;
        };
        if (one_shot) |value| {
            return .{ .entry_id = value, .source = "efi:LoaderEntryOneShot" };
        }
        const preferred = readEfiVariable(a, roots, "LoaderEntryPreferred") catch |err| blk: {
            efi_reason = @import("../util/errors.zig").forError(err);
            break :blk null;
        };
        if (preferred) |value| {
            return .{ .entry_id = value, .source = "efi:LoaderEntryPreferred" };
        }
        const default = readEfiVariable(a, roots, "LoaderEntryDefault") catch |err| blk: {
            efi_reason = @import("../util/errors.zig").forError(err);
            break :blk null;
        };
        if (default) |value| {
            return .{ .entry_id = value, .source = "efi:LoaderEntryDefault" };
        }
    }

    const conf_default = loaderConfDefault(a, roots) catch |err| blk: {
        errs.add("boot.loader_conf", err);
        break :blk null;
    };
    if (conf_default) |value| {
        return .{ .entry_id = value, .source = "loader.conf", .efi_reason = efi_reason };
    }

    errs.addReason("boot_target", "bootloader_unrecognized");
    return .{ .entry_id = "", .source = "unrecognized", .efi_reason = efi_reason orelse "bootloader_unrecognized" };
}

/// Resolve the plain default entry, ignoring one-shot overrides. Used to
/// detect whether the default boot entry changed since the last boot.
pub fn selectDefault(a: Allocator, roots: roots_mod.Roots) Selection {
    if (fs.isDir(roots.efi_vars)) {
        const preferred = readEfiVariable(a, roots, "LoaderEntryPreferred") catch null;
        if (preferred) |value| return .{ .entry_id = value, .source = "efi:LoaderEntryPreferred" };
        const default = readEfiVariable(a, roots, "LoaderEntryDefault") catch null;
        if (default) |value| return .{ .entry_id = value, .source = "efi:LoaderEntryDefault" };
    }
    const conf_default = loaderConfDefault(a, roots) catch null;
    if (conf_default) |value| return .{ .entry_id = value, .source = "loader.conf" };
    return .{};
}

pub fn find(entries: []const Entry, id: []const u8) ?Entry {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry;
    }
    return null;
}

fn tryInstalledMatch(installed: []const iface.KernelIdentity, id: []const u8) ?iface.KernelIdentity {
    if (installed_mod.findByRelease(installed, id)) |item| return item;
    if (std.mem.startsWith(u8, id, "auto-")) {
        const release = id["auto-".len..];
        if (installed_mod.findByRelease(installed, release)) |item| return item;
        for (installed) |item| {
            if (std.mem.startsWith(u8, item.release, release)) return item;
        }
    }
    return null;
}

const testing = std.testing;

fn writeFixture(dir: std.fs.Dir, sub_path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |parent| try dir.makePath(parent);
    try dir.writeFile(.{ .sub_path = sub_path, .data = data });
}

fn efiVariableData(a: Allocator, value: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .{};
    try out.appendSlice(a, &.{ 0, 0, 0, 0 });
    for (value) |byte| {
        try out.append(a, byte);
        try out.append(a, 0);
    }
    try out.appendSlice(a, &.{ 0, 0 });
    return out.items;
}

fn writeEfiVariable(a: Allocator, dir: std.fs.Dir, name: []const u8, value: []const u8) !void {
    const data = try efiVariableData(a, value);
    const path = try std.fmt.allocPrint(a, "sys/firmware/efi/efivars/{s}-{s}", .{ name, loader_guid });
    try writeFixture(dir, path, data);
}

test "efi loader entry priority and loader.conf fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");

    try writeFixture(tmp.dir, "boot/loader/entries/one.conf", "title One\nlinux /boot/vmlinuz-one\n");
    try writeFixture(tmp.dir, "boot/loader/entries/pref.conf", "title Preferred\nlinux /boot/vmlinuz-pref\n");
    try writeFixture(tmp.dir, "boot/loader/entries/def.conf", "title Default\nlinux /boot/vmlinuz-def\n");
    try writeFixture(tmp.dir, "boot/loader/loader.conf", "default def.conf\n");
    try tmp.dir.makePath("sys/firmware/efi/efivars");

    const roots: roots_mod.Roots = .{
        .boot = try std.fs.path.join(a, &.{ root, "boot" }),
        .efi_vars = try std.fs.path.join(a, &.{ root, "sys/firmware/efi/efivars" }),
    };

    try writeEfiVariable(a, tmp.dir, "LoaderEntryDefault", "def.conf");
    try writeEfiVariable(a, tmp.dir, "LoaderEntryPreferred", "pref.conf");
    try writeEfiVariable(a, tmp.dir, "LoaderEntryOneShot", "one.conf");

    var errs = errors.List.init(a);
    var selection = select(a, roots, &errs);
    try testing.expectEqualStrings("one.conf", selection.entry_id);
    try testing.expectEqualStrings("efi:LoaderEntryOneShot", selection.source);

    const one_shot_path = try std.fmt.allocPrint(a, "sys/firmware/efi/efivars/LoaderEntryOneShot-{s}", .{loader_guid});
    try tmp.dir.deleteFile(one_shot_path);
    errs = errors.List.init(a);
    selection = select(a, roots, &errs);
    try testing.expectEqualStrings("pref.conf", selection.entry_id);
    try testing.expectEqualStrings("efi:LoaderEntryPreferred", selection.source);

    const preferred_path = try std.fmt.allocPrint(a, "sys/firmware/efi/efivars/LoaderEntryPreferred-{s}", .{loader_guid});
    try tmp.dir.deleteFile(preferred_path);
    errs = errors.List.init(a);
    selection = select(a, roots, &errs);
    try testing.expectEqualStrings("def.conf", selection.entry_id);
    try testing.expectEqualStrings("efi:LoaderEntryDefault", selection.source);

    // Without EFI variables, the loader.conf default is the fallback.
    try tmp.dir.deleteTree("sys");
    errs = errors.List.init(a);
    selection = select(a, roots, &errs);
    try testing.expectEqualStrings("def.conf", selection.entry_id);
    try testing.expectEqualStrings("loader.conf", selection.source);

    // Without any configuration, the target is never guessed.
    try tmp.dir.deleteFile("boot/loader/loader.conf");
    errs = errors.List.init(a);
    selection = select(a, roots, &errs);
    try testing.expectEqualStrings("", selection.entry_id);
    try testing.expectEqualStrings("unrecognized", selection.source);
    try testing.expectEqual(@as(usize, 1), errs.slice().len);
    try testing.expectEqualStrings("bootloader_unrecognized", errs.slice()[0].reason);
}

pub fn resolveTarget(
    a: Allocator,
    roots: roots_mod.Roots,
    entries: []const Entry,
    selection: Selection,
    installed: []const iface.KernelIdentity,
    running: iface.KernelIdentity,
    arch: []const u8,
    errs: *errors.List,
) iface.KernelIdentity {
    if (selection.entry_id.len > 0) {
        if (find(entries, selection.entry_id)) |entry| {
            if (entry.linux.len > 0) {
                const path = roots.resolveGuestPath(a, entry.linux) catch "";
                if (path.len > 0 and fs.exists(path)) {
                    var identity = image.buildIdentity(a, path, entry.version, "bls-entry", arch);
                    if (identity.release.len == 0 and entry.version.len > 0) {
                        identity.release = a.dupe(u8, entry.version) catch "";
                    }
                    return identity;
                }
                errs.addReason("boot_target.image", "data_absent");
                return .{
                    .release = a.dupe(u8, entry.version) catch "",
                    .version = "",
                    .build_id = "",
                    .architecture = a.dupe(u8, arch) catch "",
                    .image_hash = null,
                    .image_path = a.dupe(u8, path) catch "",
                    .signature_status = null,
                    .source = "bls-entry",
                };
            }
        }
        if (tryInstalledMatch(installed, selection.entry_id)) |identity| {
            return identity;
        }
        errs.addReason("boot_target.entry", "data_absent");
    }

    // Unrecognized loader: never guess a different kernel. Report the running
    // kernel and let the detection error explain the situation.
    var fallback = running;
    fallback.source = "unrecognized";
    return fallback;
}
