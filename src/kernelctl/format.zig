const std = @import("std");
const iface = @import("kernelInterface");
const style = @import("lib").style;
const time_util = @import("lib").time;

pub const Allocator = std.mem.Allocator;

const Builder = struct {
    a: Allocator,
    painter: style.Painter,
    buf: std.ArrayListUnmanaged(u8) = .{},

    fn add(self: *Builder, text: []const u8) !void {
        try self.buf.appendSlice(self.a, text);
    }

    fn line(self: *Builder, emoji: ?[]const u8, label: []const u8, value: []const u8) !void {
        if (self.painter.options.emoji) {
            try self.buf.appendSlice(self.a, emoji orelse "  ");
            try self.buf.appendSlice(self.a, "  ");
        }
        try self.buf.writer(self.a).print("{s:<15} : {s}\n", .{ label, value });
    }

    fn detail(self: *Builder, indent: []const u8, label: []const u8, value: []const u8) !void {
        try self.buf.writer(self.a).print("{s}{s:<15} : {s}\n", .{ indent, label, value });
    }

    fn done(self: *Builder) []const u8 {
        return self.buf.items;
    }
};

fn shortId(identity: iface.KernelIdentity) []const u8 {
    if (identity.build_id.len >= 8) return identity.build_id[0..8];
    if (identity.build_id.len > 0) return identity.build_id;
    if (identity.image_hash) |hash| {
        if (hash.len >= 15) return hash[7..15];
    }
    return "unidentified";
}

fn identityText(a: Allocator, painter: style.Painter, identity: iface.KernelIdentity) ![]const u8 {
    const release = try painter.green(a, if (identity.release.len > 0) identity.release else "not_available");
    const build = try std.fmt.allocPrint(a, "(build {s})", .{shortId(identity)});
    const dim_build = try painter.dim(a, build);
    return std.fmt.allocPrint(a, "{s} {s}", .{ release, dim_build });
}

fn initramfsText(painter: style.Painter, a: Allocator, status: []const u8) ![]const u8 {
    if (std.mem.eql(u8, status, "compatible")) return painter.green(a, "compatible");
    if (std.mem.eql(u8, status, "missing")) return painter.red(a, "missing");
    if (std.mem.eql(u8, status, "mismatched")) return painter.red(a, "mismatched");
    if (std.mem.eql(u8, status, "newer_than_kernel")) return painter.yellow(a, "newer than kernel");
    if (std.mem.eql(u8, status, "probe_failed")) return painter.yellow(a, "probe failed");
    return painter.yellow(a, status);
}

fn microcodeText(painter: style.Painter, a: Allocator, status: []const u8) ![]const u8 {
    if (std.mem.eql(u8, status, "compatible")) return painter.green(a, "loaded and current");
    if (std.mem.eql(u8, status, "updated_not_loaded")) return painter.yellow(a, "updated but not loaded");
    if (std.mem.eql(u8, status, "not_supported")) return painter.dim(a, "not supported by this platform");
    if (std.mem.eql(u8, status, "capability_absent")) return painter.yellow(a, "installed revision not detectable");
    return painter.yellow(a, status);
}

fn rebootText(a: Allocator, painter: style.Painter, reboot: iface.RebootRequired) ![]const u8 {
    if (std.mem.eql(u8, reboot.severity, "required")) {
        const label = try painter.boldRed(a, "REQUIRED");
        const reason = if (reboot.reasons.len > 0) reboot.reasons[0] else "A reboot is required.";
        return std.fmt.allocPrint(a, "{s} — {s}", .{ label, reason });
    }
    if (std.mem.eql(u8, reboot.severity, "advised")) {
        const label = try painter.boldYellow(a, "ADVISED");
        const reason = if (reboot.reasons.len > 0) reboot.reasons[0] else "A reboot is advised.";
        return std.fmt.allocPrint(a, "{s} — {s}", .{ label, reason });
    }
    return painter.dimGreen(a, "none");
}

fn recommendation(a: Allocator, state: iface.KernelState) ![]const u8 {
    if (std.mem.eql(u8, state.reboot.severity, "required")) {
        if (!std.mem.eql(u8, state.running.release, state.boot_target.release)) {
            return std.fmt.allocPrint(a, "Reboot to activate kernel {s}.", .{state.boot_target.release});
        }
        if (state.running_removed_from_disk) {
            return "Reboot to leave the kernel that was removed from disk.";
        }
        if (std.mem.eql(u8, state.microcode, "updated_not_loaded")) {
            return "Reboot to load the installed microcode.";
        }
        return "Reboot to activate the pending kernel changes.";
    }
    if (std.mem.eql(u8, state.reboot.severity, "advised")) {
        return "Schedule a reboot to apply pending kernel changes.";
    }
    if (state.newer_installed and std.mem.eql(u8, state.running.release, state.boot_target.release)) {
        return "A newer kernel is installed but is not the boot target.";
    }
    return "No action required.";
}

fn securitySummary(a: Allocator, painter: style.Painter, lines: []const []const u8) ![]const u8 {
    if (lines.len == 0) return painter.dim(a, "No security data.");
    var out: std.ArrayListUnmanaged(u8) = .{};
    for (lines, 0..) |line, index| {
        if (index > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, line);
    }
    return out.items;
}

pub const CardExtras = struct {
    last_boot: []const u8 = "No previous boot record.",
    /// none | normal | unknown | crash
    last_boot_level: []const u8 = "none",
};

pub fn statusCard(
    a: Allocator,
    painter: style.Painter,
    state: iface.KernelState,
    errors: []const iface.DetectionError,
    extras: CardExtras,
) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };

    try b.line(style.Emoji.running, "Running kernel", try identityText(a, painter, state.running));

    {
        var text = try identityText(a, painter, state.boot_target);
        if (!std.mem.eql(u8, state.running.release, state.boot_target.release) or
            !std.mem.eql(u8, shortId(state.running), shortId(state.boot_target)))
        {
            const note = try painter.dim(a, "  ← different");
            text = try std.fmt.allocPrint(a, "{s}{s}", .{ text, note });
        }
        // Boot target uses cyan when it matches the running kernel, yellow otherwise.
        if (std.mem.eql(u8, shortId(state.running), shortId(state.boot_target))) {
            const boot = try painter.cyan(a, state.boot_target.release);
            const build = try painter.dim(a, try std.fmt.allocPrint(a, "(build {s})", .{shortId(state.boot_target)}));
            text = try std.fmt.allocPrint(a, "{s} {s}", .{ boot, build });
        }
        try b.line(style.Emoji.boot_target, "Boot target", text);
    }

    try b.line(style.Emoji.reboot, "Reboot", try rebootText(a, painter, state.reboot));
    try b.line(style.Emoji.initramfs, "Initramfs", try initramfsText(painter, a, state.initramfs));
    try b.line(style.Emoji.microcode, "Microcode", try microcodeText(painter, a, state.microcode));
    try b.line(style.Emoji.health, "Health", try style.healthStyle(painter, a, state.health.level));
    try b.line(style.Emoji.security, "Security", try securitySummary(a, painter, state.security));

    {
        const value = if (std.mem.eql(u8, extras.last_boot_level, "crash"))
            try painter.red(a, extras.last_boot)
        else if (std.mem.eql(u8, extras.last_boot_level, "unknown"))
            try painter.yellow(a, extras.last_boot)
        else if (std.mem.eql(u8, extras.last_boot_level, "normal"))
            try painter.green(a, extras.last_boot)
        else
            try painter.dim(a, extras.last_boot);
        try b.line(style.Emoji.history, "Last boot", value);
    }

    {
        const crash = if (std.mem.eql(u8, state.crash_last_boot, "none"))
            try painter.dim(a, "none")
        else
            try painter.red(a, state.crash_last_boot);
        try b.line(style.Emoji.crash, "Last crash", crash);
    }

    {
        const advice = try recommendation(a, state);
        const colored = if (std.mem.eql(u8, state.reboot.severity, "required"))
            try painter.boldYellow(a, advice)
        else if (std.mem.eql(u8, state.reboot.severity, "advised"))
            try painter.yellow(a, advice)
        else
            try painter.dim(a, advice);
        try b.line(style.Emoji.recommendation, "Recommendation", colored);
    }

    if (state.policy_violations.len > 0) {
        var out: std.ArrayListUnmanaged(u8) = .{};
        for (state.policy_violations, 0..) |violation, index| {
            if (index > 0) try out.appendSlice(a, "; ");
            try out.appendSlice(a, violation);
        }
        try b.line(style.Emoji.warning, "Policy", try painter.yellow(a, out.items));
    }

    if (errors.len > 0) {
        try b.add("\n");
        try b.add(try painter.dim(a, "Detection notes:"));
        try b.add("\n");
        for (errors) |detection_error| {
            const field = try painter.dim(a, detection_error.field);
            const reason = try painter.yellow(a, detection_error.reason);
            try b.add(try std.fmt.allocPrint(a, "  {s:<28} {s}\n", .{ field, reason }));
        }
    }

    return b.done();
}

pub fn identityBlock(a: Allocator, painter: style.Painter, emoji_label: []const u8, label: []const u8, identity: iface.KernelIdentity, detail_indent: []const u8) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    try b.line(emoji_label, label, try identityText(a, painter, identity));
    try b.detail(detail_indent, "Version", if (identity.version.len > 0) identity.version else "not available");
    try b.detail(detail_indent, "Build ID", try painter.dim(a, if (identity.build_id.len > 0) identity.build_id else "not available"));
    try b.detail(detail_indent, "Image", if (identity.image_path.len > 0) identity.image_path else "not available");
    try b.detail(detail_indent, "Image hash", if (identity.image_hash) |hash| hash else "not available");
    try b.detail(detail_indent, "Signature", if (identity.signature_status) |status| status else "Not supported for this image format.");
    try b.detail(detail_indent, "Architecture", identity.architecture);
    try b.detail(detail_indent, "Source", identity.source);
    return b.done();
}

pub fn installedBlock(a: Allocator, painter: style.Painter, installed: []const iface.KernelIdentity) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    if (installed.len == 0) {
        try b.add("No kernel images found on disk.\n");
        return b.done();
    }
    try b.add(try painter.bold(a, "Installed kernels:"));
    try b.add("\n");
    for (installed, 0..) |identity, index| {
        const release = try painter.green(a, identity.release);
        const build = try painter.dim(a, try std.fmt.allocPrint(a, "(build {s})", .{shortId(identity)}));
        try b.add(try std.fmt.allocPrint(a, "  {d:>2}. {s} {s}\n", .{ index + 1, release, build }));
        try b.add(try std.fmt.allocPrint(a, "      {s}\n", .{identity.image_path}));
    }
    return b.done();
}

pub fn rebootBlock(a: Allocator, painter: style.Painter, reboot: iface.RebootRequired) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    const severity = try style.severityStyle(painter, a, reboot.severity);
    try b.add(try std.fmt.allocPrint(a, "Reboot required : {s}\n", .{severity}));
    try b.add(try std.fmt.allocPrint(a, "Running kernel  : {s}\n", .{reboot.running.release}));
    try b.add(try std.fmt.allocPrint(a, "Boot target     : {s}\n", .{reboot.boot_target.release}));
    if (reboot.reasons.len > 0) {
        try b.add("\nReasons:\n");
        for (reboot.reasons) |reason| {
            try b.add(try std.fmt.allocPrint(a, "  - {s}\n", .{reason}));
        }
    } else {
        try b.add("\nNo reboot is required right now.\n");
    }
    return b.done();
}

pub fn healthBlock(a: Allocator, painter: style.Painter, health: iface.HealthState) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    try b.add(try std.fmt.allocPrint(a, "Health : {s}\n", .{try style.healthStyle(painter, a, health.level)}));

    if (health.taint.len > 0) {
        try b.add("\nTaint flags:\n");
        for (health.taint) |flag| {
            try b.add(try std.fmt.allocPrint(a, "  - {s}\n", .{flag}));
        }
    }

    if (health.reasons.len > 0) {
        try b.add("\nReasons:\n");
        for (health.reasons) |reason| {
            try b.add(try std.fmt.allocPrint(a, "  - {s}\n", .{reason}));
        }
    } else {
        try b.add("\nNo health problems were detected.\n");
    }

    if (health.recent_events.len > 0) {
        try b.add("\nRecent events:\n");
        for (health.recent_events) |event| {
            try b.add(try std.fmt.allocPrint(a, "  - {s}\n", .{event}));
        }
    }
    return b.done();
}

const PairEntry = struct { key: []const u8, value: []const u8 };

fn sortedPairs(a: Allocator, map: std.StringHashMapUnmanaged([]const u8)) ![]const PairEntry {
    var entries: std.ArrayListUnmanaged(PairEntry) = .{};
    var it = map.iterator();
    while (it.next()) |entry| {
        try entries.append(a, .{ .key = entry.key_ptr.*, .value = entry.value_ptr.* });
    }
    std.mem.sort(PairEntry, entries.items, {}, struct {
        fn lessThan(_: void, lhs: PairEntry, rhs: PairEntry) bool {
            return std.mem.lessThan(u8, lhs.key, rhs.key);
        }
    }.lessThan);
    return entries.items;
}

pub fn matrixBlock(a: Allocator, painter: style.Painter, title: []const u8, map: std.StringHashMapUnmanaged([]const u8)) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    try b.add(try painter.bold(a, title));
    try b.add("\n");
    const entries = try sortedPairs(a, map);
    for (entries) |entry| {
        const key = try painter.dim(a, entry.key);
        try b.add(try std.fmt.allocPrint(a, "  {s:<34} {s}\n", .{ key, entry.value }));
    }
    return b.done();
}

pub fn historyBlock(a: Allocator, painter: style.Painter, events: []const iface.Event) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    if (events.len == 0) {
        try b.add("No history events recorded.\n");
        return b.done();
    }
    for (events) |event| {
        const label = try std.ascii.allocUpperString(a, event.severity);
        var stamp_buf: [32]u8 = undefined;
        const stamp = time_util.formatUsec(&stamp_buf, event.timestamp_usec);
        if (std.ascii.eqlIgnoreCase(event.severity, "error") or std.ascii.eqlIgnoreCase(event.severity, "err")) {
            const line = try std.fmt.allocPrint(a, "{s} {s} {s} ({s}) {s}", .{
                stamp,
                label,
                event.kind,
                event.kernel_release,
                event.summary,
            });
            try b.add(try painter.red(a, line));
            try b.add("\n");
        } else if (std.ascii.eqlIgnoreCase(event.severity, "warning") or std.ascii.eqlIgnoreCase(event.severity, "warn")) {
            const line = try std.fmt.allocPrint(a, "{s} {s} {s} ({s}) {s}", .{
                stamp,
                label,
                event.kind,
                event.kernel_release,
                event.summary,
            });
            try b.add(try painter.yellow(a, line));
            try b.add("\n");
        } else {
            const severity = try style.severityStyleText(painter, a, event.severity, label);
            try b.add(try std.fmt.allocPrint(a, "{s} {s} {s} ({s}) {s}\n", .{
                stamp,
                severity,
                event.kind,
                event.kernel_release,
                event.summary,
            }));
        }
    }
    return b.done();
}

pub fn bootHistoryBlock(a: Allocator, painter: style.Painter, records: []const []const u8) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    if (records.len == 0) {
        try b.add("No boot records yet.\n");
        return b.done();
    }
    for (records) |record| {
        try b.add(try std.fmt.allocPrint(a, "  {s}\n", .{record}));
    }
    return b.done();
}

fn sizeText(a: Allocator, bytes: i64) ![]const u8 {
    if (bytes < 1024) return std.fmt.allocPrint(a, "{d} B", .{bytes});
    const kib = @as(f64, @floatFromInt(bytes)) / 1024.0;
    if (kib < 1024.0) return std.fmt.allocPrint(a, "{d:.1} KiB", .{kib});
    return std.fmt.allocPrint(a, "{d:.1} MiB", .{kib / 1024.0});
}

pub fn kexecBlock(a: Allocator, painter: style.Painter, kexec: iface.KexecStatus) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    try b.add(try painter.bold(a, "Kexec and kdump:"));
    try b.add("\n");

    const kexec_state = if (kexec.kexec_loaded)
        try painter.green(a, "loaded")
    else
        try painter.dim(a, "not loaded");
    try b.add(try std.fmt.allocPrint(a, "  {s:<20}: {s}\n", .{ "Kexec loaded", kexec_state }));

    const kdump_state = if (kexec.crash_loaded)
        try painter.green(a, "loaded")
    else
        try painter.yellow(a, "not loaded");
    try b.add(try std.fmt.allocPrint(a, "  {s:<20}: {s}\n", .{ "Kdump loaded", kdump_state }));

    try b.add(try std.fmt.allocPrint(a, "  {s:<20}: {s}\n", .{
        "Crash kernel size",
        try sizeText(a, kexec.crash_size),
    }));

    const crashkernel = if (kexec.crashkernel.len > 0)
        kexec.crashkernel
    else
        try painter.dim(a, "not configured");
    try b.add(try std.fmt.allocPrint(a, "  {s:<20}: {s}\n", .{ "Crashkernel param", crashkernel }));

    const loading = if (kexec.load_disabled)
        try painter.yellow(a, "disabled")
    else
        try painter.green(a, "enabled");
    try b.add(try std.fmt.allocPrint(a, "  {s:<20}: {s}\n", .{ "Kexec loading", loading }));
    return b.done();
}

fn padRight(a: Allocator, text: []const u8, width: usize) ![]const u8 {
    if (text.len >= width) return text;
    var out: std.ArrayListUnmanaged(u8) = .{};
    try out.appendSlice(a, text);
    var i: usize = text.len;
    while (i < width) : (i += 1) try out.append(a, ' ');
    return out.items;
}

fn padLeft(a: Allocator, text: []const u8, width: usize) ![]const u8 {
    if (text.len >= width) return text;
    var out: std.ArrayListUnmanaged(u8) = .{};
    var i: usize = text.len;
    while (i < width) : (i += 1) try out.append(a, ' ');
    try out.appendSlice(a, text);
    return out.items;
}

fn modulesTaintedText(module: iface.KernelModule) []const u8 {
    return if (module.tainted) "tainted" else "-";
}

pub fn modulesBlock(a: Allocator, painter: style.Painter, modules: []const iface.KernelModule) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    if (modules.len == 0) {
        try b.add("No loaded kernel modules found.\n");
        return b.done();
    }

    var name_w: usize = "NAME".len;
    var size_w: usize = "SIZE".len;
    var refcount_w: usize = "REFCOUNT".len;
    var state_w: usize = "STATE".len;
    var tainted_w: usize = "TAINTED".len;
    for (modules) |module| {
        if (module.name.len > name_w) name_w = module.name.len;
        const size_text = try sizeText(a, module.size);
        if (size_text.len > size_w) size_w = size_text.len;
        const refcount_text = try std.fmt.allocPrint(a, "{d}", .{module.refcount});
        if (refcount_text.len > refcount_w) refcount_w = refcount_text.len;
        if (module.state.len > state_w) state_w = module.state.len;
        if (modulesTaintedText(module).len > tainted_w) tainted_w = modulesTaintedText(module).len;
    }

    try b.add(try painter.bold(a, "Kernel modules:"));
    try b.add("\n");
    const header = try std.fmt.allocPrint(a, "  {s}  {s}  {s}  {s}  {s}  {s}\n", .{
        try padRight(a, "NAME", name_w),
        try padLeft(a, "REFCOUNT", refcount_w),
        try padLeft(a, "SIZE", size_w),
        try padRight(a, "STATE", state_w),
        try padRight(a, "TAINTED", tainted_w),
        "DEPENDENCIES",
    });
    try b.add(try painter.bold(a, header));

    for (modules) |module| {
        const name = try painter.cyan(a, try padRight(a, module.name, name_w));
        const size = try padLeft(a, try sizeText(a, module.size), size_w);
        const refcount_text = try std.fmt.allocPrint(a, "{d}", .{module.refcount});
        const refcount = try padLeft(a, refcount_text, refcount_w);
        const state_text = try padRight(a, module.state, state_w);
        const state = if (std.mem.eql(u8, module.state, "Live"))
            try painter.green(a, state_text)
        else
            try painter.yellow(a, state_text);
        const tainted_text = try padRight(a, modulesTaintedText(module), tainted_w);
        const tainted = if (module.tainted)
            try painter.yellow(a, tainted_text)
        else
            try painter.dim(a, tainted_text);
        var deps_text: []const u8 = "-";
        if (module.dependencies.len > 0) {
            deps_text = try std.mem.join(a, ",", module.dependencies);
        }
        const deps = try painter.dim(a, deps_text);
        try b.add(try std.fmt.allocPrint(a, "  {s}  {s}  {s}  {s}  {s}  {s}\n", .{
            name,
            refcount,
            size,
            state,
            tainted,
            deps,
        }));
    }
    return b.done();
}

pub fn paramsBlock(a: Allocator, painter: style.Painter, params: []const iface.KernelParameter) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    if (params.len == 0) {
        try b.add("No kernel parameters found.\n");
        return b.done();
    }
    try b.add(try painter.bold(a, "Kernel parameters:"));
    try b.add("\n");
    for (params) |param| {
        var label: []const u8 = "cmdline";
        if (std.mem.eql(u8, param.scope, "module")) {
            label = std.fmt.allocPrint(a, "module {s}", .{param.module}) catch "module";
        }
        const colored_label = try painter.dim(a, label);
        const name = try painter.cyan(a, param.name);
        if (param.value.len > 0) {
            try b.add(try std.fmt.allocPrint(a, "  [{s}] {s}={s}\n", .{ colored_label, name, param.value }));
        } else {
            try b.add(try std.fmt.allocPrint(a, "  [{s}] {s}\n", .{ colored_label, name }));
        }
    }
    return b.done();
}

pub fn namespacesBlock(a: Allocator, painter: style.Painter, namespaces: []const iface.Namespace) ![]const u8 {
    var b: Builder = .{ .a = a, .painter = painter };
    if (namespaces.len == 0) {
        try b.add("No kernel namespaces found.\n");
        return b.done();
    }
    try b.add(try painter.bold(a, "Kernel namespaces:"));
    try b.add("\n");
    for (namespaces) |ns| {
        const kind = try painter.cyan(a, ns.kind);
        const id = try painter.dim(a, ns.id);
        const count = ns.processes.len;
        try b.add(try std.fmt.allocPrint(a, "  {s:<8} {s}  ({d} process{s})\n", .{
            kind,
            id,
            count,
            if (count == 1) "" else "es",
        }));
        if (count > 0) {
            var pids: std.ArrayListUnmanaged(u8) = .{};
            for (ns.processes, 0..) |pid, index| {
                if (index > 0) try pids.appendSlice(a, ", ");
                const text = try std.fmt.allocPrint(a, "{d}", .{pid});
                try pids.appendSlice(a, text);
            }
            const dim_pids = try painter.dim(a, pids.items);
            try b.add(try std.fmt.allocPrint(a, "         pids: {s}\n", .{dim_pids}));
        }
    }
    return b.done();
}

const testing = std.testing;

fn testIdentity(release: []const u8, build_id: []const u8) iface.KernelIdentity {
    return .{
        .release = release,
        .version = "Linux version test",
        .build_id = build_id,
        .architecture = "x86_64",
        .image_hash = null,
        .image_path = "/boot/vmlinuz-test",
        .signature_status = null,
        .source = "test",
    };
}

fn testState() iface.KernelState {
    const running = testIdentity("6.18.2", "a1b2c3d");
    const target = testIdentity("6.18.3", "e4f5g6h");
    return .{
        .running = running,
        .boot_target = target,
        .installed = &.{ running, target },
        .default_changed = false,
        .running_removed_from_disk = false,
        .newer_installed = true,
        .reboot = .{
            .required = true,
            .severity = "required",
            .reasons = &.{"running kernel is not the next boot target"},
            .running = running,
            .boot_target = target,
        },
        .initramfs = "compatible",
        .microcode = "updated_not_loaded",
        .health = .{ .level = "healthy", .reasons = &.{}, .taint = &.{}, .recent_events = &.{} },
        .security = &.{ "Secure Boot: enabled", "Lockdown: integrity" },
        .crash_last_boot = "none",
        .policy_violations = &.{},
    };
}

test "status card color snapshot emits ANSI and emoji" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const painter: style.Painter = .{ .options = .{ .color = true, .emoji = true } };
    const card = try statusCard(arena.allocator(), painter, testState(), &.{}, .{
        .last_boot = "normal shutdown",
        .last_boot_level = "normal",
    });
    try testing.expect(std.mem.indexOf(u8, card, "\x1b[") != null);
    try testing.expect(std.mem.indexOf(u8, card, style.Emoji.running) != null);
}

fn eventLogSeverity(severity: []const u8) style.LogSeverity {
    if (std.mem.eql(u8, severity, "debug")) return .debug;
    if (std.mem.eql(u8, severity, "info")) return .info;
    if (std.mem.eql(u8, severity, "warning") or std.mem.eql(u8, severity, "warn")) return .warning;
    if (std.mem.eql(u8, severity, "error") or std.mem.eql(u8, severity, "err")) return .err;
    if (std.mem.eql(u8, severity, "critical") or std.mem.eql(u8, severity, "emerg")) return .emerg;
    return .warning;
}

/// Monitor output is the event message alone, colored by severity. No time,
/// kind, release, or level text is printed.
pub fn eventLine(a: Allocator, painter: style.Painter, event: iface.Event) ![]const u8 {
    return painter.paintLog(a, eventLogSeverity(event.severity), event.summary);
}
