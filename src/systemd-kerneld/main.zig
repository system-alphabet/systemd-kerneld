const std = @import("std");
const iface = @import("kernelInterface");
const roots_mod = @import("state/roots.zig");
const errors = @import("state/errors.zig");
const snapshot_mod = @import("daemon/snapshot.zig");
const Snapshot = snapshot_mod.Snapshot;
const server_mod = @import("ipc/server.zig");
const config_mod = @import("logic/config.zig");
const boot_failure = @import("logic/boot_failure.zig");
const history = @import("persist/history.zig");
const join_namespaces = @import("logic/join_namespaces.zig");
const boot_record = @import("persist/boot_record.zig");
const notify_dedup = @import("notify/dedup.zig");
const wall = @import("notify/wall.zig");
const sd_notify = @import("daemon/sd_notify.zig");
const socket = @import("daemon/socket.zig");
const inotify = @import("daemon/inotify.zig");
const logging = @import("daemon/logging.zig");
const fs = @import("lib").fs;

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.kerneld);

/// Compile in every level so the runtime threshold in logging.logFn can
/// enable debug logging without rebuilding.
pub const std_options: std.Options = .{
    .log_level = .debug,
    .logFn = logging.logFn,
};

fn addSignal(set: *std.posix.sigset_t, comptime signo: comptime_int) void {
    const bit = signo - 1;
    set[bit / 32] |= @as(u32, 1) << @intCast(bit % 32);
}

/// Signals are blocked and delivered through a signalfd so that they wake the
/// poll loop. A plain handler only interrupts poll, and std.posix.poll retries
/// on EINTR, which would delay shutdown until the next probe tick.
fn setupSignalFd() !std.posix.fd_t {
    var set = std.posix.empty_sigset;
    addSignal(&set, std.posix.SIG.INT);
    addSignal(&set, std.posix.SIG.TERM);
    addSignal(&set, std.posix.SIG.HUP);
    std.posix.sigprocmask(std.posix.SIG.BLOCK, &set, null);
    return std.posix.signalfd(-1, &set, std.os.linux.SFD.CLOEXEC | std.os.linux.SFD.NONBLOCK);
}

const Config = struct {
    interval_ms: u64 = 30 * 1000,
    socket_path: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    log_level: ?[]const u8 = null,
    log_target: ?[]const u8 = null,
};

fn usage() void {
    std.debug.print(
        \\systemd-kerneld {s}
        \\
        \\Usage: systemd-kerneld [options]
        \\
        \\Options:
        \\  --interval <seconds>   Probe interval (default: 30, env KERNELD_PROBE_INTERVAL_SEC).
        \\  --socket <path>        Varlink socket path (env KERNELD_SOCKET).
        \\  --state-dir <path>     Persistent state directory (env KERNELD_STATE_DIR).
        \\  --log-level <level>    Log level: emerg..debug or 0..7 (default: warning).
        \\  --log-target <target>  Log target: console, console-prefixed, kmsg, journal,
        \\                         journal-or-kmsg, auto, null (default: auto).
        \\  --help                 Show this help.
        \\
        \\Environment:
        \\  KERNELD_PROC_ROOT, KERNELD_SYS_ROOT, KERNELD_BOOT_ROOT, KERNELD_EFIVARS_ROOT,
        \\  KERNELD_RUN_ROOT, KERNELD_DEV_ROOT, KERNELD_ROOT override probe roots for tests.
        \\
    , .{"0.1.0"});
}

fn parseConfig(a: Allocator) !Config {
    var config: Config = .{};
    if (std.posix.getenv("KERNELD_PROBE_INTERVAL_SEC")) |value| {
        const seconds = std.fmt.parseInt(u64, value, 10) catch 30;
        config.interval_ms = @max(seconds, 1) * 1000;
    }

    var args = try std.process.argsWithAllocator(a);
    defer args.deinit();
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            usage();
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--interval")) {
            const value = args.next() orelse return error.InvalidArguments;
            const seconds = std.fmt.parseInt(u64, value, 10) catch return error.InvalidArguments;
            config.interval_ms = @max(seconds, 1) * 1000;
        } else if (std.mem.eql(u8, arg, "--socket")) {
            config.socket_path = try a.dupe(u8, args.next() orelse return error.InvalidArguments);
        } else if (std.mem.eql(u8, arg, "--state-dir")) {
            config.state_dir = try a.dupe(u8, args.next() orelse return error.InvalidArguments);
        } else if (std.mem.eql(u8, arg, "--log-level")) {
            config.log_level = try a.dupe(u8, args.next() orelse return error.InvalidArguments);
        } else if (std.mem.startsWith(u8, arg, "--log-level=")) {
            config.log_level = try a.dupe(u8, arg["--log-level=".len..]);
        } else if (std.mem.eql(u8, arg, "--log-target")) {
            config.log_target = try a.dupe(u8, args.next() orelse return error.InvalidArguments);
        } else if (std.mem.startsWith(u8, arg, "--log-target=")) {
            config.log_target = try a.dupe(u8, arg["--log-target=".len..]);
        } else if (std.mem.eql(u8, arg, "--foreground")) {
            // The daemon always runs in the foreground; --log-target selects
            // where its log messages go.
        } else if (std.mem.eql(u8, arg, "--version")) {
            std.debug.print("systemd-kerneld 0.1.0\n", .{});
            std.process.exit(0);
        } else {
            std.debug.print("Unknown argument: {s}.\n", .{arg});
            usage();
            return error.InvalidArguments;
        }
    }
    return config;
}

const Daemon = struct {
    allocator: Allocator,
    roots: roots_mod.Roots,
    config: Config,
    server: *server_mod.Server,
    settings_arena: *std.heap.ArenaAllocator,
    settings: config_mod.Config,
    boot_record: boot_record.Record,
    notify_state: notify_dedup.State,
    notify_state_owned: bool = false,
    last_installed_hash: u64 = 0,
    last_security_hash: u64 = 0,
    last_health_level: []const u8 = "healthy",
    last_reboot_severity: []const u8 = "none",
    last_microcode_status: []const u8 = "compatible",
    last_crash_logged: bool = false,
    last_kexec_loaded: bool = false,
    last_crash_loaded: bool = false,
    last_crash_size: i64 = 0,
    initialized: bool = false,
};

fn hashString(text: []const u8) u64 {
    return std.hash.Wyhash.hash(0, text);
}

fn hookNotifyUsers(
    context: *anyopaque,
    users: []const []const u8,
    message: ?[]const u8,
    error_out: *[]const u8,
) anyerror!i64 {
    const d: *Daemon = @ptrCast(@alignCast(context));
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    if (users.len > 0) {
        for (users) |user| {
            if (!d.settings.notify.enabled) {
                error_out.* = "Notifications are disabled by policy.";
                return error.NotificationFailed;
            }
            if (!config_mod.userAllowed(d.settings, user)) {
                error_out.* = "The requested user is excluded by policy.";
                return error.NotificationFailed;
            }
        }
    }
    _ = a;
    return notify(d, users, message);
}

fn hookJoinNamespaces(
    context: *anyopaque,
    a: Allocator,
    pid: i64,
    kinds: []const []const u8,
    command: []const []const u8,
    stdout_out: *[]const u8,
    stderr_out: *[]const u8,
    error_out: *[]const u8,
) anyerror!i64 {
    const d: *Daemon = @ptrCast(@alignCast(context));
    const result = try join_namespaces.run(a, d.roots, pid, kinds, command, error_out);
    stdout_out.* = result.stdout;
    stderr_out.* = result.stderr;
    return result.exit_code;
}

fn storeNotifyState(d: *Daemon, state: notify_dedup.State) !void {
    if (std.mem.eql(u8, d.notify_state.phase, state.phase) and
        std.mem.eql(u8, d.notify_state.running_key, state.running_key) and
        std.mem.eql(u8, d.notify_state.boot_target_key, state.boot_target_key) and
        d.notify_state.last_notified_usec == state.last_notified_usec)
    {
        return;
    }
    const phase = try d.allocator.dupe(u8, state.phase);
    errdefer d.allocator.free(phase);
    const running_key = try d.allocator.dupe(u8, state.running_key);
    errdefer d.allocator.free(running_key);
    const boot_target_key = try d.allocator.dupe(u8, state.boot_target_key);
    errdefer d.allocator.free(boot_target_key);
    if (d.notify_state_owned) {
        d.allocator.free(d.notify_state.phase);
        d.allocator.free(d.notify_state.running_key);
        d.allocator.free(d.notify_state.boot_target_key);
    }
    d.notify_state = .{
        .phase = phase,
        .running_key = running_key,
        .boot_target_key = boot_target_key,
        .last_notified_usec = state.last_notified_usec,
    };
    d.notify_state_owned = true;
}

fn notify(d: *Daemon, explicit_users: []const []const u8, forced_message: ?[]const u8) !i64 {
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const snapshot = d.server.snapshot;
    const running = snapshot.state.running;
    const target = snapshot.state.boot_target;

    var text: []const u8 = "";
    var automatic = false;
    var decided = d.notify_state;

    if (forced_message) |message| {
        if (message.len == 0) {
            text = try wall.buildMessage(a, running.release, target.release);
        } else {
            text = message;
        }
    } else {
        if (!d.settings.notify.enabled) return 0;
        const action = try notify_dedup.decide(
            a,
            &decided,
            running,
            target,
            std.time.microTimestamp(),
            true,
            d.settings.notify.reminder_interval_hours,
        );
        automatic = true;
        if (action == .none) {
            try storeNotifyState(d, decided);
            try notify_dedup.save(a, d.roots.state_dir, d.notify_state);
            return 0;
        }
        text = try wall.buildMessage(a, running.release, target.release);
    }

    var errs = errors.List.init(a);
    const recipients = try wall.collectRecipients(a, d.roots, &errs);
    var selected: std.ArrayListUnmanaged(wall.Recipient) = .{};
    for (recipients) |recipient| {
        if (explicit_users.len > 0) {
            var matches = false;
            for (explicit_users) |user| {
                if (std.mem.eql(u8, user, recipient.user)) matches = true;
            }
            if (!matches) continue;
        }
        if (!config_mod.userAllowed(d.settings, recipient.user)) continue;
        try selected.append(a, recipient);
    }

    const allow_broadcast = d.settings.notify.enabled and
        explicit_users.len == 0 and
        d.settings.notify.all_users and
        d.settings.notify.exclude_users.len == 0;
    const delivered = wall.send(a, d.roots, selected.items, text, allow_broadcast, &errs);

    for (errs.slice()) |item| {
        log.warn("Notification problem in {s}: {s}.", .{ item.field, item.reason });
    }
    if (automatic) {
        // A decision that reached no session must not consume the notification
        // window: the previous state is kept so the next refresh retries.
        if (delivered == 0) return 0;
        try storeNotifyState(d, decided);
        try notify_dedup.save(a, d.roots.state_dir, d.notify_state);
    }
    return @intCast(delivered);
}

fn emit(d: *Daemon, event: iface.Event) void {
    var arena = std.heap.ArenaAllocator.init(d.allocator);
    defer arena.deinit();
    history.append(arena.allocator(), d.roots.state_dir, event) catch |err| {
        log.warn("Could not append history event: {s}.", .{@errorName(err)});
    };
    d.server.broadcast(event);
}

fn levelFromString(text: []const u8) u8 {
    if (std.mem.eql(u8, text, "critical")) return 3;
    if (std.mem.eql(u8, text, "degraded")) return 2;
    if (std.mem.eql(u8, text, "warning")) return 1;
    return 0;
}

fn processChanges(d: *Daemon, old: *const Snapshot, new: *Snapshot) void {
    const a = new.arena.allocator();
    const now = std.time.microTimestamp();

    const installed_sig = snapshot_mod.installedSignature(a, new.installed) catch "";
    const installed_hash = hashString(installed_sig);
    if (d.initialized and installed_hash != d.last_installed_hash) {
        var releases: std.ArrayListUnmanaged(u8) = .{};
        for (new.installed) |item| {
            if (releases.items.len > 0) releases.appendSlice(a, ", ") catch {};
            releases.appendSlice(a, item.release) catch {};
        }
        emit(d, .{
            .timestamp_usec = now,
            .kind = "kernel_updated",
            .severity = "info",
            .summary = std.fmt.allocPrint(a, "Installed kernel images changed: {s}.", .{
                if (releases.items.len > 0) releases.items else "none",
            }) catch "Installed kernel images changed.",
            .kernel_release = new.state.running.release,
        });
    }
    d.last_installed_hash = installed_hash;

    if (d.initialized and !std.mem.eql(u8, old.state.reboot.severity, new.state.reboot.severity)) {
        if (std.mem.eql(u8, new.state.reboot.severity, "none")) {
            emit(d, .{
                .timestamp_usec = now,
                .kind = "reboot_completed",
                .severity = "info",
                .summary = std.fmt.allocPrint(a, "Reboot completed; kernel {s} is running and is the boot target.", .{new.state.running.release}) catch "Reboot completed.",
                .kernel_release = new.state.running.release,
            });
        } else {
            emit(d, .{
                .timestamp_usec = now,
                .kind = "reboot_required",
                .severity = if (std.mem.eql(u8, new.state.reboot.severity, "required")) "error" else "warning",
                .summary = if (new.state.reboot.reasons.len > 0) new.state.reboot.reasons[0] else "A reboot is required to activate the boot target.",
                .kernel_release = new.state.boot_target.release,
            });
        }
    }
    d.last_reboot_severity = new.state.reboot.severity;

    if (d.initialized and !std.mem.eql(u8, d.last_microcode_status, new.state.microcode)) {
        emit(d, .{
            .timestamp_usec = now,
            .kind = "microcode_updated",
            .severity = "warning",
            .summary = std.fmt.allocPrint(a, "Microcode state changed to {s}.", .{new.state.microcode}) catch "Microcode state changed.",
            .kernel_release = new.state.running.release,
        });
        d.last_microcode_status = new.state.microcode;
    }

    const security_sig = snapshot_mod.securitySignature(a, new.security.slice()) catch "";
    const security_hash = hashString(security_sig);
    if (d.initialized and security_hash != d.last_security_hash) {
        emit(d, .{
            .timestamp_usec = now,
            .kind = "security_changed",
            .severity = "warning",
            .summary = "Kernel security settings changed since the previous probe.",
            .kernel_release = new.state.running.release,
        });
    }
    d.last_security_hash = security_hash;

    if (d.initialized and !std.mem.eql(u8, d.last_health_level, new.state.health.level)) {
        emit(d, .{
            .timestamp_usec = now,
            .kind = "health_changed",
            .severity = if (levelFromString(new.state.health.level) >= 2) "error" else "warning",
            .summary = if (new.state.health.reasons.len > 0) new.state.health.reasons[0] else "Kernel health level changed.",
            .kernel_release = new.state.running.release,
        });
    }
    if (d.initialized and
        !std.mem.eql(u8, d.last_health_level, "warning") and
        std.mem.eql(u8, new.state.health.level, "warning") and
        d.settings.notify.health_warning)
    {
        const message = wall.buildHealthMessage(a, new.state.running.release, new.state.health.reasons) catch "";
        if (message.len > 0) {
            _ = notify(d, &.{}, message) catch |err| {
                log.warn("Health warning notification failed: {s}.", .{@errorName(err)});
            };
        }
    }
    d.last_health_level = new.state.health.level;

    if (new.health.current_boot_crash and !d.last_crash_logged) {
        d.last_crash_logged = true;
        var has_panic = false;
        var has_oops = false;
        for (new.health.pstore_records) |record| {
            if (!record.current_boot) continue;
            if (std.mem.indexOf(u8, record.summary, "panic") != null) has_panic = true;
            if (std.mem.indexOf(u8, record.summary, "oops") != null) has_oops = true;
        }
        emit(d, .{
            .timestamp_usec = now,
            .kind = if (has_panic or !has_oops) "kernel_crash" else "kernel_oops",
            .severity = "critical",
            .summary = if (new.health.current_boot_crash) "A kernel crash was recorded for the current boot." else "A kernel fault was recorded.",
            .kernel_release = new.state.running.release,
        });
    } else if (!new.health.current_boot_crash) {
        d.last_crash_logged = false;
    }

    if (d.initialized and new.kexec.kexec_loaded != d.last_kexec_loaded) {
        const loaded = new.kexec.kexec_loaded;
        emit(d, .{
            .timestamp_usec = now,
            .kind = if (loaded) "kexec_loaded" else "kexec_unloaded",
            .severity = "info",
            .summary = if (loaded) "A kexec kernel image was loaded." else "The loaded kexec kernel image was unloaded.",
            .kernel_release = new.state.running.release,
        });
    }
    d.last_kexec_loaded = new.kexec.kexec_loaded;

    if (d.initialized and new.kexec.crash_loaded != d.last_crash_loaded) {
        const loaded = new.kexec.crash_loaded;
        emit(d, .{
            .timestamp_usec = now,
            .kind = if (loaded) "kdump_loaded" else "kdump_unloaded",
            .severity = if (loaded) "info" else "warning",
            .summary = if (loaded) "The kdump crash kernel was loaded." else "The kdump crash kernel was unloaded.",
            .kernel_release = new.state.running.release,
        });
    }
    d.last_crash_loaded = new.kexec.crash_loaded;

    if (d.initialized and new.kexec.crash_size != d.last_crash_size) {
        emit(d, .{
            .timestamp_usec = now,
            .kind = "kdump_crash_size_changed",
            .severity = "info",
            .summary = std.fmt.allocPrint(a, "Crash kernel size changed from {d} to {d} bytes.", .{
                d.last_crash_size,
                new.kexec.crash_size,
            }) catch "Crash kernel size changed.",
            .kernel_release = new.state.running.release,
        });
    }
    d.last_crash_size = new.kexec.crash_size;

    if (d.initialized and new.hardware.ue_count + new.hardware.ce_count + new.hardware.aer_fatal + new.hardware.aer_correctable >
        old.hardware.ue_count + old.hardware.ce_count + old.hardware.aer_fatal + old.hardware.aer_correctable)
    {
        emit(d, .{
            .timestamp_usec = now,
            .kind = "hardware_error",
            .severity = if (new.hardware.ue_count > old.hardware.ue_count or new.hardware.aer_fatal > old.hardware.aer_fatal) "error" else "warning",
            .summary = std.fmt.allocPrint(a, "New hardware errors were reported ({d} uncorrected, {d} corrected).", .{
                new.hardware.ue_count,
                new.hardware.ce_count,
            }) catch "New hardware errors were reported.",
            .kernel_release = new.state.running.release,
        });
    }
}

fn startupAccounting(d: *Daemon, a: Allocator) !void {
    const snapshot = d.server.snapshot;
    const now = std.time.microTimestamp();
    const running = snapshot.state.running;

    const boot_changed = d.boot_record.boot_time_usec == 0 or
        d.boot_record.boot_time_usec != snapshot.running.boot_time_usec;

    if (boot_changed and d.boot_record.last_boot_release.len > 0) {
        const crashed = !std.mem.eql(u8, snapshot.health.crash_last_boot, "none");
        d.boot_record.last_boot_outcome = boot_record.outcomeFor(d.boot_record.clean_shutdown, crashed);
        d.boot_record.last_crash_detected = crashed;

        if (crashed) {
            emit(d, .{
                .timestamp_usec = now,
                .kind = "kernel_crash",
                .severity = "critical",
                .summary = std.fmt.allocPrint(a, "The previous boot of kernel {s} ended in a crash: {s}", .{
                    d.boot_record.last_boot_release,
                    snapshot.health.crash_last_boot,
                }) catch "The previous boot ended in a crash.",
                .kernel_release = d.boot_record.last_boot_release,
            });
        } else {
            const clean = std.mem.eql(u8, d.boot_record.last_boot_outcome, "normal_shutdown");
            emit(d, .{
                .timestamp_usec = now,
                .kind = "reboot_completed",
                .severity = if (clean) "info" else "warning",
                .summary = std.fmt.allocPrint(a, "The previous boot of kernel {s} ended with {s}.", .{
                    d.boot_record.last_boot_release,
                    if (clean) "a normal shutdown" else "outcome unknown",
                }) catch "The previous boot ended.",
                .kernel_release = d.boot_record.last_boot_release,
            });
        }

        const finding = try boot_failure.evaluate(a, d.boot_record, running, snapshot.health.crash_last_boot);
        if (finding.fallback) {
            emit(d, .{
                .timestamp_usec = now,
                .kind = "fallback",
                .severity = "critical",
                .summary = finding.summary,
                .kernel_release = running.release,
            });
        }

        if (std.mem.eql(u8, d.boot_record.last_boot_release, running.release) and
            std.mem.eql(u8, d.boot_record.last_boot_build_id, running.build_id))
        {
            d.boot_record.boot_count_since_update += 1;
        } else {
            d.boot_record.boot_count_since_update = 0;
        }
    }

    d.boot_record.last_boot_release = try a.dupe(u8, running.release);
    d.boot_record.last_boot_build_id = try a.dupe(u8, running.build_id);
    d.boot_record.boot_entry = try a.dupe(u8, snapshot.boot_entry_id);
    d.boot_record.default_entry = try a.dupe(u8, snapshot.default_entry_id);
    d.boot_record.taint_baseline = snapshot.running.taint_mask;
    d.boot_record.initramfs_fingerprint = "";
    d.boot_record.boot_time_usec = snapshot.running.boot_time_usec;
    d.boot_record.clean_shutdown = false;

    if (boot_changed) {
        emit(d, .{
            .timestamp_usec = now,
            .kind = "kernel_booted",
            .severity = "info",
            .summary = std.fmt.allocPrint(a, "Kernel {s} booted ({s}).", .{ running.release, running.architecture }) catch "Kernel booted.",
            .kernel_release = running.release,
        });
    }

    try boot_record.save(a, d.roots.state_dir, d.boot_record);
}

fn statusText(buf: []u8, snap: *const Snapshot) []const u8 {
    return std.fmt.bufPrint(buf, "kernel {s}, reboot {s}, health {s}", .{
        snap.state.running.release,
        snap.state.reboot.severity,
        snap.state.health.level,
    }) catch "running";
}

fn refresh(d: *Daemon) void {
    const fresh = snapshot_mod.collect(d.allocator, d.roots, d.settings, .{
        .boot_record = &d.boot_record,
    }) catch |err| {
        log.err("Snapshot probe failed: {s}.", .{@errorName(err)});
        return;
    };
    const old = d.server.snapshot;
    d.server.setSnapshot(fresh);
    processChanges(d, old, fresh);
    old.destroy(d.allocator);
    d.initialized = true;

    _ = notify(d, &.{}, null) catch |err| {
        log.warn("Automatic notification failed: {s}.", .{@errorName(err)});
    };

    var status_buf: [256]u8 = undefined;
    sd_notify.status(statusText(&status_buf, fresh));
}

/// Reload kerneld.conf and its drop-ins, then refresh the snapshot so policy
/// violations and notification decisions reflect the new configuration
/// immediately. Startup-only settings (addresses, interval, logging) are not
/// changed.
fn reload(d: *Daemon) void {
    sd_notify.reloading();
    log.info("Reloading configuration.", .{});

    _ = d.settings_arena.reset(.retain_capacity);
    d.settings = config_mod.load(d.settings_arena.allocator());
    refresh(d);

    var status_buf: [256]u8 = undefined;
    sd_notify.ready(statusText(&status_buf, d.server.snapshot));
    log.info("Configuration reloaded.", .{});
}

fn watchdogInterval() ?u64 {
    const text = std.posix.getenv("WATCHDOG_USEC") orelse return null;
    const usec = std.fmt.parseInt(u64, text, 10) catch return null;
    if (usec == 0) return null;
    if (std.posix.getenv("WATCHDOG_PID")) |pid_text| {
        const pid = std.fmt.parseInt(i32, pid_text, 10) catch 0;
        if (pid != std.os.linux.getpid()) return null;
    }
    return @max(usec / 2, 100_000);
}

pub fn main() !void {
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const signal_fd = setupSignalFd() catch |err| {
        log.err("Could not set up signal handling: {s}.", .{@errorName(err)});
        return err;
    };
    defer std.posix.close(signal_fd);

    const config = parseConfig(a) catch |err| {
        log.err("Invalid arguments: {s}.", .{@errorName(err)});
        std.process.exit(2);
    };

    var roots = try roots_mod.Roots.fromEnv(a);
    if (config.state_dir) |dir| roots.state_dir = dir;
    _ = logging.resolve(a, roots, config.log_level, config.log_target);
    try fs.ensureDir(roots.state_dir);

    var settings_arena = std.heap.ArenaAllocator.init(gpa);
    defer settings_arena.deinit();
    const settings = config_mod.load(settings_arena.allocator());
    const record = boot_record.load(a, roots.state_dir) catch |err| blk: {
        log.warn("Could not load boot.json: {s}.", .{@errorName(err)});
        break :blk boot_record.Record{};
    };

    const snapshot = snapshot_mod.collect(gpa, roots, settings, .{ .boot_record = &record }) catch |err| {
        log.err("Initial snapshot failed: {s}.", .{@errorName(err)});
        return err;
    };

    var daemon: Daemon = .{
        .allocator = gpa,
        .roots = roots,
        .config = config,
        .server = undefined,
        .settings_arena = &settings_arena,
        .settings = settings,
        .boot_record = record,
        .notify_state = notify_dedup.load(a, roots.state_dir) catch .{},
    };

    daemon.server = try server_mod.Server.init(gpa, roots.state_dir, snapshot, .{
        .context = &daemon,
        .notify_users = hookNotifyUsers,
        .join_namespaces = hookJoinNamespaces,
    });
    defer daemon.server.deinit();

    startupAccounting(&daemon, a) catch |err| {
        log.warn("Boot accounting failed: {s}.", .{@errorName(err)});
    };

    daemon.last_installed_hash = hashString(snapshot_mod.installedSignature(arena.allocator(), snapshot.installed) catch "");
    daemon.last_security_hash = hashString(snapshot_mod.securitySignature(arena.allocator(), snapshot.security.slice()) catch "");
    daemon.last_health_level = snapshot.state.health.level;
    daemon.last_reboot_severity = snapshot.state.reboot.severity;
    daemon.last_microcode_status = snapshot.state.microcode;
    daemon.last_crash_logged = snapshot.health.current_boot_crash;
    daemon.last_kexec_loaded = snapshot.kexec.kexec_loaded;
    daemon.last_crash_loaded = snapshot.kexec.crash_loaded;
    daemon.last_crash_size = snapshot.kexec.crash_size;
    daemon.initialized = true;

    const listener = socket.listen(a, config.socket_path) catch |err| {
        log.err("Could not bind the varlink socket: {s}.", .{@errorName(err)});
        return err;
    };
    defer socket.cleanup(listener);
    log.info("Listening on {s}.", .{listener.path});

    // Inotify only shortens the delay until the next probe; the periodic timer
    // below stays authoritative because events can be lost or skipped for
    // firmware writes that do not go through the VFS.
    var watcher: ?inotify.Watcher = inotify.Watcher.init(gpa, roots) catch |err| blk: {
        log.warn("Could not watch boot and module directories: {s}.", .{@errorName(err)});
        break :blk null;
    };
    defer if (watcher) |*w| w.deinit();

    var ready_buf: [256]u8 = undefined;
    sd_notify.ready(statusText(&ready_buf, snapshot));

    const watchdog_usec = watchdogInterval();
    const now0 = std.time.milliTimestamp();
    var next_probe_ms = now0 + @as(i64, @intCast(config.interval_ms));
    var next_watchdog_ms = if (watchdog_usec) |usec|
        now0 + @as(i64, @intCast(usec / 1000))
    else
        std.math.maxInt(i64);

    var poll_fds: std.ArrayListUnmanaged(std.posix.pollfd) = .{};
    defer poll_fds.deinit(gpa);
    var client_ids: std.ArrayListUnmanaged(u32) = .{};
    defer client_ids.deinit(gpa);

    while (true) {
        const now = std.time.milliTimestamp();
        var timeout_i64 = @min(next_probe_ms, next_watchdog_ms) - now;
        if (timeout_i64 < 0) timeout_i64 = 0;
        if (timeout_i64 > 60_000) timeout_i64 = 60_000;

        poll_fds.clearRetainingCapacity();
        client_ids.clearRetainingCapacity();
        try poll_fds.append(gpa, .{
            .fd = listener.fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        });
        try poll_fds.append(gpa, .{
            .fd = signal_fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        });
        if (watcher) |w| {
            try poll_fds.append(gpa, .{
                .fd = w.fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            });
        }
        const client_offset: usize = if (watcher != null) 3 else 2;
        for (daemon.server.clients.items) |client| {
            try poll_fds.append(gpa, .{
                .fd = client.stream.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            });
            try client_ids.append(gpa, client.id);
        }

        const ready = std.posix.poll(poll_fds.items, @intCast(timeout_i64)) catch |err| {
            if (err == error.SignalInterrupt) continue;
            log.warn("Poll failed: {s}.", .{@errorName(err)});
            continue;
        };

        if (ready > 0 and poll_fds.items[1].revents & std.posix.POLL.IN != 0) {
            var should_stop = false;
            var reloaded = false;
            while (true) {
                var info: std.os.linux.signalfd_siginfo = undefined;
                const n = std.posix.read(signal_fd, std.mem.asBytes(&info)) catch break;
                if (n != @sizeOf(std.os.linux.signalfd_siginfo)) break;
                if (info.signo == std.posix.SIG.HUP) {
                    reload(&daemon);
                    reloaded = true;
                } else {
                    should_stop = true;
                }
            }
            if (should_stop) break;
            if (reloaded) {
                next_probe_ms = std.time.milliTimestamp() + @as(i64, @intCast(config.interval_ms));
            }
        }

        if (watcher) |*w| {
            if (ready > 0 and poll_fds.items[2].revents & std.posix.POLL.IN != 0) {
                const changed = w.handleReadable() catch |err| blk: {
                    log.warn("Could not process inotify events: {s}.", .{@errorName(err)});
                    break :blk false;
                };
                if (changed) {
                    const deadline = std.time.milliTimestamp() + 250;
                    if (deadline < next_probe_ms) next_probe_ms = deadline;
                }
            }
        }

        if (ready > 0 and poll_fds.items[0].revents & std.posix.POLL.IN != 0) {
            const fd = std.posix.accept(listener.fd, null, null, std.posix.SOCK.CLOEXEC) catch |err| blk: {
                log.warn("Accept failed: {s}.", .{@errorName(err)});
                break :blk null;
            };
            if (fd) |client_fd| {
                // A system daemon only serves root; accessing the socket as a
                // non-root user fails with EACCES and lets kernelctl escalate.
                const peer = server_mod.peerCredentials(client_fd);
                if (!server_mod.peerAllowed(peer)) {
                    std.posix.close(client_fd);
                } else {
                    const stream = std.net.Stream{ .handle = client_fd };
                    _ = daemon.server.addClient(stream) catch |err| {
                        log.warn("Could not add client: {s}.", .{@errorName(err)});
                        stream.close();
                    };
                }
            }
        }

        var index: usize = 0;
        while (index < client_ids.items.len) : (index += 1) {
            const poll_index = index + client_offset;
            if (poll_index >= poll_fds.items.len) break;
            const revents = poll_fds.items[poll_index].revents;
            if (revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) == 0) continue;
            const id = client_ids.items[index];
            const client = daemon.server.findClient(id) orelse continue;
            const alive = daemon.server.handleReadable(client) catch false;
            if (!alive) daemon.server.removeClient(id);
        }

        const after = std.time.milliTimestamp();
        if (after >= next_probe_ms) {
            refresh(&daemon);
            next_probe_ms = after + @as(i64, @intCast(config.interval_ms));
        }
        if (watchdog_usec) |usec| {
            if (after >= next_watchdog_ms) {
                sd_notify.watchdog();
                next_watchdog_ms = after + @as(i64, @intCast(usec / 1000));
            }
        }
    }

    sd_notify.stopping();
    daemon.boot_record.clean_shutdown = true;
    daemon.boot_record.last_shutdown_time_usec = std.time.microTimestamp();
    boot_record.save(a, daemon.roots.state_dir, daemon.boot_record) catch |err| {
        log.warn("Could not save boot.json on shutdown: {s}.", .{@errorName(err)});
    };
    log.info("Shutting down.", .{});
}
