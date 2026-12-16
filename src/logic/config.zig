const std = @import("std");
const pair = @import("../state/pair.zig");

pub const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kerneld);

/// Administrator configuration read from `/etc/systemd/kerneld.conf` and its
/// `kerneld.conf.d` drop-ins. It only affects reporting and whether
/// notifications are delivered; it never modifies system state.
pub const Config = struct {
    notify: Notify = .{},
    require: Require = .{},
    forbid_taint_reasons: []const []const u8 = &.{},

    pub const Notify = struct {
        enabled: bool = true,
        all_users: bool = true,
        include_users: []const []const u8 = &.{},
        exclude_users: []const []const u8 = &.{},
        reminder_interval_hours: i64 = 24,
        health_warning: bool = true,
    };

    pub const Require = struct {
        secure_boot: bool = false,
        module_signature_enforcement: bool = false,
        minimum_microcode_revision: i64 = 0,
    };
};

pub const default_path = "/etc/systemd/kerneld.conf";
pub const path_env = "SYSTEMD_KERNELD_CONFIG";

/// Load the configuration from the path in SYSTEMD_KERNELD_CONFIG, or from the
/// default system path. A missing main file or drop-in directory is not an
/// error; the built-in defaults stay in effect.
pub fn load(a: Allocator) Config {
    const path = std.posix.getenv(path_env) orelse default_path;
    return loadFrom(a, path);
}

/// Load and merge a main configuration file with `<path>.d/*.conf` drop-ins.
/// The main file is applied first, then drop-ins in lexicographic order.
pub fn loadFrom(a: Allocator, path: []const u8) Config {
    var builder: Builder = .{};
    applyFile(a, path, &builder);
    applyDropIns(a, path, &builder);
    return builder.finish(a);
}

const Builder = struct {
    config: Config = .{},
    include_users: std.ArrayListUnmanaged([]const u8) = .{},
    exclude_users: std.ArrayListUnmanaged([]const u8) = .{},
    forbid_reasons: std.ArrayListUnmanaged([]const u8) = .{},

    fn finish(self: *Builder, a: Allocator) Config {
        self.config.notify.include_users = dedupe(a, self.include_users.items);
        self.config.notify.exclude_users = dedupe(a, self.exclude_users.items);
        self.config.forbid_taint_reasons = dedupe(a, self.forbid_reasons.items);
        return self.config;
    }
};

fn applyFile(a: Allocator, path: []const u8, builder: *Builder) void {
    const text = std.fs.cwd().readFileAlloc(a, path, 1024 * 1024) catch return;
    applyText(a, text, builder);
}

fn applyDropIns(a: Allocator, path: []const u8, builder: *Builder) void {
    const dir_path = std.fmt.allocPrint(a, "{s}.d", .{path}) catch return;
    var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch return;
    defer dir.close();

    var names: std.ArrayListUnmanaged([]const u8) = .{};
    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".conf")) continue;
        names.append(a, a.dupe(u8, entry.name) catch continue) catch continue;
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    for (names.items) |name| {
        const full = std.fs.path.join(a, &.{ dir_path, name }) catch continue;
        applyFile(a, full, builder);
    }
}

fn applyText(a: Allocator, text: []const u8, builder: *Builder) void {
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            section = std.mem.trim(u8, line[1..end], " \t");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        applyKey(a, section, key, value, builder);
    }
}

fn applyKey(a: Allocator, section: []const u8, key: []const u8, value: []const u8, builder: *Builder) void {
    const config = &builder.config;
    if (std.mem.eql(u8, section, "Notify")) {
        if (std.mem.eql(u8, key, "Enabled")) {
            config.notify.enabled = parseBool(value) orelse config.notify.enabled;
        } else if (std.mem.eql(u8, key, "AllUsers")) {
            config.notify.all_users = parseBool(value) orelse config.notify.all_users;
        } else if (std.mem.eql(u8, key, "IncludeUsers")) {
            appendList(a, &builder.include_users, value);
        } else if (std.mem.eql(u8, key, "ExcludeUsers")) {
            appendList(a, &builder.exclude_users, value);
        } else if (std.mem.eql(u8, key, "ReminderIntervalHours")) {
            config.notify.reminder_interval_hours = parseNonNegative(value) orelse config.notify.reminder_interval_hours;
        } else if (std.mem.eql(u8, key, "HealthWarning")) {
            config.notify.health_warning = parseBool(value) orelse config.notify.health_warning;
        }
    } else if (std.mem.eql(u8, section, "Require")) {
        if (std.mem.eql(u8, key, "SecureBoot")) {
            config.require.secure_boot = parseBool(value) orelse config.require.secure_boot;
        } else if (std.mem.eql(u8, key, "ModuleSignatureEnforcement")) {
            config.require.module_signature_enforcement = parseBool(value) orelse config.require.module_signature_enforcement;
        } else if (std.mem.eql(u8, key, "MinimumMicrocodeRevision")) {
            config.require.minimum_microcode_revision = parseNonNegative(value) orelse config.require.minimum_microcode_revision;
        }
    } else if (std.mem.eql(u8, section, "Taint")) {
        if (std.mem.eql(u8, key, "ForbidReasons")) {
            appendList(a, &builder.forbid_reasons, value);
        }
    }
}

fn appendList(a: Allocator, list: *std.ArrayListUnmanaged([]const u8), value: []const u8) void {
    if (value.len == 0) return;
    list.append(a, value) catch {};
}

fn parseBool(value: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(value, "1") or
        std.ascii.eqlIgnoreCase(value, "yes") or
        std.ascii.eqlIgnoreCase(value, "true") or
        std.ascii.eqlIgnoreCase(value, "on"))
    {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(value, "0") or
        std.ascii.eqlIgnoreCase(value, "no") or
        std.ascii.eqlIgnoreCase(value, "false") or
        std.ascii.eqlIgnoreCase(value, "off"))
    {
        return false;
    }
    log.warn("Ignoring invalid boolean value \"{s}\" in kerneld.conf.", .{value});
    return null;
}

fn parseNonNegative(value: []const u8) ?i64 {
    const parsed = std.fmt.parseInt(i64, value, 10) catch {
        log.warn("Ignoring invalid integer value \"{s}\" in kerneld.conf.", .{value});
        return null;
    };
    if (parsed < 0) {
        log.warn("Ignoring negative value \"{s}\" in kerneld.conf.", .{value});
        return null;
    }
    return parsed;
}

fn dedupe(a: Allocator, items: []const []const u8) []const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .{};
    for (items) |item| {
        var seen = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, item)) {
                seen = true;
                break;
            }
        }
        if (!seen) out.append(a, item) catch {};
    }
    return out.items;
}

fn contains(list: []const []const u8, value: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, value)) return true;
    }
    return false;
}

pub fn userAllowed(config: Config, user: []const u8) bool {
    if (!config.notify.enabled) return false;
    if (contains(config.notify.exclude_users, user)) return false;
    if (config.notify.all_users) return true;
    return contains(config.notify.include_users, user);
}

pub fn violations(
    a: Allocator,
    config: Config,
    security: []const pair.Pair,
    taint: []const []const u8,
    loaded_microcode: u64,
) ![]const []const u8 {
    var result: std.ArrayListUnmanaged([]const u8) = .{};

    const secure_boot = blk: {
        for (security) |item| {
            if (std.mem.eql(u8, item.key, "secure_boot")) break :blk item.value;
        }
        break :blk "unavailable";
    };
    if (config.require.secure_boot and !std.mem.eql(u8, secure_boot, "enabled")) {
        try result.append(a, "Secure Boot is required by policy but is not enabled.");
    }

    const module_sig = blk: {
        for (security) |item| {
            if (std.mem.eql(u8, item.key, "module_signature_enforcement")) break :blk item.value;
        }
        break :blk "unavailable";
    };
    if (config.require.module_signature_enforcement and !std.mem.eql(u8, module_sig, "enforcing")) {
        try result.append(a, "Module signature enforcement is required by policy but is not enforcing.");
    }

    if (config.require.minimum_microcode_revision > 0) {
        const minimum: u64 = @intCast(config.require.minimum_microcode_revision);
        if (loaded_microcode < minimum) {
            try result.append(a, try std.fmt.allocPrint(
                a,
                "Loaded microcode revision 0x{x} is below the required minimum 0x{x}.",
                .{ loaded_microcode, minimum },
            ));
        }
    }

    for (config.forbid_taint_reasons) |forbidden| {
        for (taint) |actual| {
            if (std.mem.eql(u8, forbidden, actual)) {
                try result.append(a, try std.fmt.allocPrint(
                    a,
                    "The kernel has the forbidden taint reason {s}.",
                    .{forbidden},
                ));
            }
        }
    }

    return result.items;
}

const testing = std.testing;

test "configuration merges main file and drop-ins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    const main_path = try std.fs.path.join(a, &.{ root, "kerneld.conf" });

    try tmp.dir.writeFile(.{ .sub_path = "kerneld.conf", .data = 
        \\# comment
        \\[Notify]
        \\Enabled=no
        \\IncludeUsers=alice
        \\IncludeUsers=bob
        \\ReminderIntervalHours=12
        \\[Require]
        \\SecureBoot=yes
        \\MinimumMicrocodeRevision=26
        \\[Taint]
        \\ForbidReasons=proprietary_module
        \\
    });
    try tmp.dir.makePath("kerneld.conf.d");
    try tmp.dir.writeFile(.{ .sub_path = "kerneld.conf.d/10-extra.conf", .data = 
        \\[Notify]
        \\IncludeUsers=alice
        \\IncludeUsers=carol
        \\
    });
    try tmp.dir.writeFile(.{ .sub_path = "kerneld.conf.d/20-later.conf", .data = 
        \\[Notify]
        \\Enabled=on
        \\ExcludeUsers=root
        \\HealthWarning=no
        \\
    });

    const config = loadFrom(a, main_path);
    try testing.expect(config.notify.enabled);
    try testing.expect(config.notify.all_users);
    try testing.expectEqual(@as(i64, 12), config.notify.reminder_interval_hours);
    try testing.expectEqual(@as(usize, 3), config.notify.include_users.len);
    try testing.expectEqualStrings("alice", config.notify.include_users[0]);
    try testing.expectEqualStrings("bob", config.notify.include_users[1]);
    try testing.expectEqualStrings("carol", config.notify.include_users[2]);
    try testing.expectEqual(@as(usize, 1), config.notify.exclude_users.len);
    try testing.expectEqualStrings("root", config.notify.exclude_users[0]);
    try testing.expect(!config.notify.health_warning);
    try testing.expect(config.require.secure_boot);
    try testing.expectEqual(@as(i64, 26), config.require.minimum_microcode_revision);
    try testing.expectEqual(@as(usize, 1), config.forbid_taint_reasons.len);
    try testing.expectEqualStrings("proprietary_module", config.forbid_taint_reasons[0]);
}

test "boolean values accept systemd spellings" {
    try testing.expect(parseBool("1").?);
    try testing.expect(parseBool("Yes").?);
    try testing.expect(parseBool("TRUE").?);
    try testing.expect(parseBool("on").?);
    try testing.expect(!parseBool("0").?);
    try testing.expect(!parseBool("No").?);
    try testing.expect(!parseBool("false").?);
    try testing.expect(!parseBool("OFF").?);
    try testing.expect(parseBool("maybe") == null);
}

test "configuration violations are reported, not enforced" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const config: Config = .{
        .require = .{
            .secure_boot = true,
            .module_signature_enforcement = true,
            .minimum_microcode_revision = 0x1a,
        },
        .forbid_taint_reasons = &.{"proprietary_module"},
    };
    const security = [_]pair.Pair{
        .{ .key = "secure_boot", .value = "disabled" },
        .{ .key = "module_signature_enforcement", .value = "permissive" },
    };
    const taint = [_][]const u8{"proprietary_module"};
    const result = try violations(a, config, &security, &taint, 0x10);
    try testing.expectEqual(@as(usize, 4), result.len);
}
