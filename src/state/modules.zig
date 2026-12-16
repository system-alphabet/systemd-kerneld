const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");
const image = @import("image.zig");

pub const Allocator = std.mem.Allocator;

fn findModuleFile(a: Allocator, roots: roots_mod.Roots, release: []const u8, errs: *errors.List) ?[]const u8 {
    const dir_path = std.fs.path.join(a, &.{ roots.sys, "..", "usr", "lib", "modules", release, "kernel" }) catch return null;
    var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch |err| {
        errs.add("modules.vermagic", err);
        return null;
    };
    defer dir.close();

    var walker = dir.walk(a) catch return null;
    defer walker.deinit();
    var seen: usize = 0;
    while (walker.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        seen += 1;
        if (seen > 512) break;
        if (!std.mem.endsWith(u8, entry.basename, ".ko")) continue;
        const full = std.fs.path.join(a, &.{ dir_path, entry.path }) catch continue;
        return full;
    }
    return null;
}

fn readVermagic(a: Allocator, roots: roots_mod.Roots, release: []const u8, errs: *errors.List) []const u8 {
    const module_path = findModuleFile(a, roots, release, errs) orelse return "";
    const modinfo = image.elfSection(a, module_path, ".modinfo") orelse return "";
    var lines = std.mem.splitScalar(u8, modinfo, '\x00');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "vermagic=")) {
            return a.dupe(u8, line["vermagic=".len..]) catch "";
        }
    }
    return "";
}

fn parseDependencies(a: Allocator, text: []const u8) []const []const u8 {
    if (text.len == 0 or std.mem.eql(u8, text, "-")) return &.{};
    var deps: std.ArrayListUnmanaged([]const u8) = .{};
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |dep| {
        const trimmed = std.mem.trim(u8, dep, " \t\r\n");
        if (trimmed.len == 0) continue;
        deps.append(a, a.dupe(u8, trimmed) catch continue) catch continue;
    }
    return deps.items;
}

fn parseModuleLine(a: Allocator, line: []const u8) ?iface.KernelModule {
    var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const name = fields.next() orelse return null;
    const size_text = fields.next() orelse return null;
    const refcount_text = fields.next() orelse return null;
    const deps_text = fields.next() orelse return null;
    const state = fields.next() orelse return null;
    _ = fields.next(); // module address

    const size = std.fmt.parseInt(i64, size_text, 10) catch 0;
    const refcount = std.fmt.parseInt(i64, refcount_text, 10) catch 0;
    return .{
        .name = a.dupe(u8, name) catch return null,
        .size = size,
        .refcount = refcount,
        .dependencies = parseDependencies(a, deps_text),
        .state = a.dupe(u8, state) catch return null,
        .tainted = false,
    };
}

/// Parse the contents of `/proc/modules` into structured module entries.
pub fn parseLoaded(a: Allocator, text: []const u8) []iface.KernelModule {
    var modules: std.ArrayListUnmanaged(iface.KernelModule) = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const parsed = parseModuleLine(a, trimmed) orelse continue;
        modules.append(a, parsed) catch continue;
    }
    std.mem.sort(iface.KernelModule, modules.items, {}, struct {
        fn lessThan(_: void, lhs: iface.KernelModule, rhs: iface.KernelModule) bool {
            return std.mem.lessThan(u8, lhs.name, rhs.name);
        }
    }.lessThan);
    return modules.items;
}

fn moduleTainted(a: Allocator, roots: roots_mod.Roots, name: []const u8) bool {
    const leaf = std.fmt.allocPrint(a, "module/{s}/taint", .{name}) catch return false;
    const path = roots.sysPath(a, leaf) catch return false;
    const value = fs.readTrimmed(a, path, 64) catch return false;
    return value.len > 0;
}

/// Loaded modules from `/proc/modules`, enriched with the sysfs taint flag.
pub fn probeLoaded(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) []const iface.KernelModule {
    const path = roots.procPath(a, "modules") catch return &.{};
    const text = fs.readFileAlloc(a, path, 4 * 1024 * 1024) catch |err| {
        errs.add("modules", err);
        return &.{};
    };
    const list = parseLoaded(a, text);
    for (list) |*item| {
        item.tainted = moduleTainted(a, roots, item.name);
    }
    return list;
}

fn appendCmdlineParams(a: Allocator, text: []const u8, out: *std.ArrayListUnmanaged(iface.KernelParameter)) void {
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "--")) continue;
        var name = token;
        var value: []const u8 = "";
        if (std.mem.indexOfScalar(u8, token, '=')) |eq| {
            name = token[0..eq];
            value = token[eq + 1 ..];
        }
        if (name.len == 0) continue;
        out.append(a, .{
            .name = a.dupe(u8, name) catch continue,
            .value = a.dupe(u8, value) catch continue,
            .scope = "cmdline",
            .module = "",
        }) catch continue;
    }
}

/// Read a sysfs parameter file without aborting the daemon on unusual errnos
/// that the std reader treats as unreachable (for example EINVAL on some
/// driver attributes).
fn readParameterValue(a: Allocator, path: []const u8) ?[]const u8 {
    const fd = std.posix.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0) catch return null;
    defer std.posix.close(fd);
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const rc = std.os.linux.read(fd, buf[len..].ptr, buf.len - len);
        const errno = std.os.linux.E.init(rc);
        if (errno == .INTR) continue;
        if (errno != .SUCCESS) {
            if (len == 0) return null;
            break;
        }
        const got: usize = @intCast(rc);
        if (got == 0) break;
        len += got;
    }
    const trimmed = std.mem.trim(u8, buf[0..len], " \t\r\n");
    return a.dupe(u8, trimmed) catch null;
}

/// Kernel command-line parameters from `/proc/cmdline` followed by module
/// parameters from `/sys/module/<name>/parameters`.
pub fn probeParameters(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) []const iface.KernelParameter {
    var out: std.ArrayListUnmanaged(iface.KernelParameter) = .{};

    if (roots.procPath(a, "cmdline")) |path| {
        if (fs.readFileAlloc(a, path, 64 * 1024)) |text| {
            appendCmdlineParams(a, text, &out);
        } else |err| {
            errs.add("params.cmdline", err);
        }
    } else |_| {}

    if (roots.sysPath(a, "module")) |module_dir| {
        const module_names_raw = fs.listNames(a, module_dir) catch &.{};
        var module_names_buf: std.ArrayListUnmanaged([]const u8) = .{};
        module_names_buf.appendSlice(a, module_names_raw) catch {};
        const module_names = module_names_buf.items;
        std.mem.sort([]const u8, module_names, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.lessThan);
        for (module_names) |module_name| {
            const leaf = std.fmt.allocPrint(a, "module/{s}/parameters", .{module_name}) catch continue;
            const params_dir = roots.sysPath(a, leaf) catch continue;
            const param_names_raw = fs.listNames(a, params_dir) catch continue;
            var param_names_buf: std.ArrayListUnmanaged([]const u8) = .{};
            param_names_buf.appendSlice(a, param_names_raw) catch continue;
            const param_names = param_names_buf.items;
            std.mem.sort([]const u8, param_names, {}, struct {
                fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                    return std.mem.lessThan(u8, lhs, rhs);
                }
            }.lessThan);
            for (param_names) |param_name| {
                const param_path = fs.join(a, &.{ params_dir, param_name }) catch continue;
                const value = readParameterValue(a, param_path) orelse continue;
                out.append(a, .{
                    .name = a.dupe(u8, param_name) catch continue,
                    .value = value,
                    .scope = "module",
                    .module = a.dupe(u8, module_name) catch continue,
                }) catch continue;
            }
        }
    } else |_| {}

    return out.items;
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, release: []const u8, list: *pair.List, errs: *errors.List) void {
    {
        const path = roots.procPath(a, "modules") catch "";
        if (path.len > 0) {
            if (fs.readFileAlloc(a, path, 4 * 1024 * 1024) catch null) |text| {
                var count: u64 = 0;
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |line| {
                    if (std.mem.trim(u8, line, " \t\r").len > 0) count += 1;
                }
                list.addFmt("modules.loaded", "{d}", .{count});
            } else {
                list.add("modules.loaded", "unavailable");
                errs.addReason("capabilities.modules", "capability_absent");
            }
        }
    }

    {
        const mod_dir = roots.sysPath(a, "module") catch "";
        var tainted: std.ArrayListUnmanaged([]const u8) = .{};
        if (mod_dir.len > 0) {
            const names = fs.listNames(a, mod_dir) catch &.{};
            for (names) |name| {
                const path = fs.join(a, &.{ mod_dir, name, "taint" }) catch continue;
                const value = fs.readTrimmed(a, path, 64) catch continue;
                if (value.len > 0) {
                    tainted.append(a, name) catch continue;
                }
            }
        }
        list.addFmt("modules.tainted_count", "{d}", .{tainted.items.len});
        if (tainted.items.len > 0) {
            const joined = std.mem.join(a, ",", tainted.items) catch "";
            list.add("modules.tainted_names", joined);
        }
    }

    {
        const vermagic = readVermagic(a, roots, release, errs);
        if (vermagic.len > 0) {
            list.add("modules.vermagic", vermagic);
        } else {
            list.add("modules.vermagic", "unavailable");
            errs.addReason("capabilities.modules.vermagic", "capability_absent");
        }
    }
}
