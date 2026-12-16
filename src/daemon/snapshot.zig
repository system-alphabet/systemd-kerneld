const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("../state/roots.zig");
const errors = @import("../state/errors.zig");
const running_mod = @import("../state/running.zig");
const installed_mod = @import("../state/installed.zig");
const boot_mod = @import("../state/boot.zig");
const initramfs_mod = @import("../state/initramfs.zig");
const microcode_mod = @import("../state/microcode.zig");
const hardware_mod = @import("../state/hardware.zig");
const health_mod = @import("../state/health.zig");
const security_mod = @import("../state/security.zig");
const capabilities_mod = @import("../state/capabilities.zig");
const namespaces_mod = @import("../state/namespaces.zig");
const modules_mod = @import("../state/modules.zig");
const kexec_mod = @import("../state/kexec.zig");
const virtualization_mod = @import("../state/virtualization.zig");
const identity = @import("../state/identity.zig");
const pair = @import("../state/pair.zig");
const update = @import("../logic/update.zig");
const config_mod = @import("../logic/config.zig");
const history = @import("../persist/history.zig");
const boot_record = @import("../persist/boot_record.zig");

pub const Allocator = std.mem.Allocator;

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    state: iface.KernelState,
    errors: []const iface.DetectionError,
    boot_source: []const u8,
    boot_entry_id: []const u8,
    default_entry_id: []const u8,
    capabilities: pair.List,
    security: pair.List,
    microcode: microcode_mod.Result,
    running: running_mod.Info,
    health: health_mod.Assessment,
    hardware: hardware_mod.Info,
    virtualization: virtualization_mod.Info,
    installed: []const iface.KernelIdentity,
    boot_target: iface.KernelIdentity,
    namespaces: []const iface.Namespace,
    modules: []const iface.KernelModule,
    parameters: []const iface.KernelParameter,
    kexec: kexec_mod.Info,

    pub fn destroy(self: *Snapshot, gpa: Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }
};

pub const Options = struct {
    service_interval_ms: ?u64 = null,
    boot_record: ?*const boot_record.Record = null,
};

pub fn collect(gpa: Allocator, roots: roots_mod.Roots, config: config_mod.Config, options: Options) !*Snapshot {
    const self = try gpa.create(Snapshot);
    self.arena = std.heap.ArenaAllocator.init(gpa);
    errdefer {
        self.arena.deinit();
        gpa.destroy(self);
    }
    const a = self.arena.allocator();

    var errs = errors.List.init(a);

    var virt_list = pair.List.init(a);
    const virt = virtualization_mod.probe(a, roots, &virt_list, &errs);

    const running = running_mod.probe(a, roots, &errs);

    const entries = boot_mod.loadEntries(a, roots, &errs) catch |err| blk: {
        errs.add("boot.entries", err);
        break :blk &.{};
    };

    var extra_paths: std.ArrayListUnmanaged([]const u8) = .{};
    for (entries) |entry| {
        if (entry.linux.len == 0) continue;
        const path = roots.resolveGuestPath(a, entry.linux) catch continue;
        extra_paths.append(a, path) catch continue;
    }

    const installed = installed_mod.probe(a, roots, running.architecture, extra_paths.items, &errs) catch |err| blk: {
        errs.add("installed", err);
        break :blk &.{};
    };

    const selection = boot_mod.select(a, roots, &errs);
    const boot_target = boot_mod.resolveTarget(a, roots, entries, selection, installed, running.identity, running.architecture, &errs);
    const target_entry = boot_mod.find(entries, selection.entry_id);
    const default_selection = boot_mod.selectDefault(a, roots);

    const record_opt = options.boot_record;
    const default_changed = if (record_opt) |record|
        (record.default_entry.len > 0 and default_selection.entry_id.len > 0 and
            !std.mem.eql(u8, record.default_entry, default_selection.entry_id))
    else
        false;

    const initramfs = initramfs_mod.probe(a, roots, target_entry, boot_target, &errs);
    const microcode = microcode_mod.probe(a, roots, &errs);
    const hardware = hardware_mod.probe(a, roots, &errs);

    const recent_events = blk: {
        const events = history.recent(a, roots.state_dir, 5) catch &.{};
        break :blk history.summaryStrings(a, events) catch &.{};
    };

    const health = health_mod.probe(a, roots, running, hardware, &errs);
    const security = security_mod.probe(a, roots, &errs);

    const capabilities = capabilities_mod.collect(a, roots, .{
        .hardware = hardware,
        .installed = installed,
        .release = running.identity.release,
        .service_interval_ms = options.service_interval_ms,
    }, &errs);
    const namespaces = namespaces_mod.probe(a, roots, &errs);
    const loaded_modules = modules_mod.probeLoaded(a, roots, &errs);
    const parameters = modules_mod.probeParameters(a, roots, &errs);
    const kexec = kexec_mod.probe(a, roots, &errs);

    const removed = update.runningRemoved(installed, running.identity);
    const newer = update.newerInstalled(installed, running.identity);

    const update_input: update.Input = .{
        .running = running.identity,
        .boot_target = boot_target,
        .installed = installed,
        .initramfs_status = initramfs.status,
        .microcode_status = microcode.status,
        .default_changed = default_changed,
    };
    const update_result = update.evaluate(a, update_input) catch |err| blk: {
        errs.add("reboot", err);
        break :blk update.Result{};
    };
    const reboot = try update.buildState(a, update_input, update_result);

    const violations = config_mod.violations(a, config, security.slice(), running.taint, microcode.loaded) catch &.{};

    self.state = .{
        .running = running.identity,
        .boot_target = boot_target,
        .installed = installed,
        .default_changed = default_changed,
        .running_removed_from_disk = removed,
        .newer_installed = newer,
        .reboot = reboot,
        .initramfs = initramfs.status,
        .microcode = microcode.status,
        .health = health_mod.toHealthState(a, health, recent_events),
        .security = security_mod.summaryLines(a, security.slice()),
        .crash_last_boot = health.crash_last_boot,
        .policy_violations = violations,
    };
    self.errors = errs.slice();
    self.boot_source = selection.source;
    self.boot_entry_id = selection.entry_id;
    self.default_entry_id = default_selection.entry_id;
    self.capabilities = capabilities;
    self.security = security;
    self.microcode = microcode;
    self.running = running;
    self.health = health;
    self.hardware = hardware;
    self.virtualization = virt;
    self.installed = installed;
    self.boot_target = boot_target;
    self.namespaces = namespaces;
    self.modules = loaded_modules;
    self.parameters = parameters;
    self.kexec = kexec;
    return self;
}

pub fn capabilityMap(a: Allocator, snapshot: *const Snapshot) !std.StringHashMapUnmanaged([]const u8) {
    return capabilities_mod.toMap(a, snapshot.capabilities);
}

pub fn securityMap(a: Allocator, snapshot: *const Snapshot) !std.StringHashMapUnmanaged([]const u8) {
    var map: std.StringHashMapUnmanaged([]const u8) = .{};
    for (snapshot.security.slice()) |item| {
        try map.put(a, item.key, item.value);
    }
    return map;
}

pub fn installedSignature(a: Allocator, installed: []const iface.KernelIdentity) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .{};
    for (installed) |item| {
        const part = try std.fmt.allocPrint(a, "{s}:{s};", .{ item.release, identity.shortId(item) });
        try out.appendSlice(a, part);
    }
    return out.items;
}

pub fn securitySignature(a: Allocator, security: []const pair.Pair) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .{};
    for (security) |item| {
        try out.appendSlice(a, item.key);
        try out.appendSlice(a, "=");
        try out.appendSlice(a, item.value);
        try out.appendSlice(a, ";");
    }
    return out.items;
}
