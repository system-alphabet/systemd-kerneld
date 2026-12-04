const std = @import("std");
const roots_mod = @import("../state/roots.zig");
const style = @import("../cli/style.zig");
const journalz = @import("journalz");

const Allocator = std.mem.Allocator;

/// syslog severities, matching systemd's numeric LogLevel values.
pub const level_emerg = 0;
pub const level_alert = 1;
pub const level_crit = 2;
pub const level_err = 3;
pub const level_warning = 4;
pub const level_notice = 5;
pub const level_info = 6;
pub const level_debug = 7;

pub const default_level = level_warning;
pub const system_conf_path = "/etc/systemd/system.conf";
pub const env_name = "SYSTEMD_LOG_LEVEL";
pub const target_env_name = "SYSTEMD_LOG_TARGET";

/// syslog facility used for every message this daemon emits (LOG_DAEMON = 3).
const facility = 3;
const identifier = "systemd-kerneld";

/// Destinations accepted by `LogTarget=` and `--log-target`.
pub const Target = enum {
    console,
    console_prefixed,
    kmsg,
    journal,
    journal_or_kmsg,
    auto,
    null,

    pub fn parse(value: []const u8) ?Target {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "console")) return .console;
        if (std.ascii.eqlIgnoreCase(trimmed, "console-prefixed")) return .console_prefixed;
        if (std.ascii.eqlIgnoreCase(trimmed, "kmsg")) return .kmsg;
        if (std.ascii.eqlIgnoreCase(trimmed, "journal")) return .journal;
        if (std.ascii.eqlIgnoreCase(trimmed, "journal-or-kmsg")) return .journal_or_kmsg;
        if (std.ascii.eqlIgnoreCase(trimmed, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(trimmed, "null")) return .null;
        return null;
    }
};

/// The systemd built-in default; resolved at startup to console or
/// journal-or-kmsg depending on whether stderr is a terminal.
pub const default_target = Target.auto;

/// Runtime threshold used by `logFn`. Seeded with the default so messages
/// emitted before resolution (for example argument errors) still appear.
var current_level: u8 = default_level;

/// Effective destination. `auto` and `journal-or-kmsg` are replaced with a
/// concrete target during resolution.
var current_target: Target = .console;

var journal_logger: ?journalz.Logger = null;
var kmsg_fd: ?std.posix.fd_t = null;

/// Map a Zig log level onto the syslog severity scale used by systemd.
fn severity(level: std.log.Level) u8 {
    return switch (level) {
        .err => level_err,
        .warn => level_warning,
        .info => level_info,
        .debug => level_debug,
    };
}

fn priorityCode(comptime level: std.log.Level) u8 {
    return facility * 8 + severity(level);
}

fn journalPriority(comptime level: std.log.Level) journalz.Priority {
    return switch (level) {
        .err => .ERROR,
        .warn => .WARNING,
        .info => .INFO,
        .debug => .DEBUG,
    };
}

fn logSeverity(comptime level: std.log.Level) style.LogSeverity {
    return switch (level) {
        .err => .err,
        .warn => .warning,
        .info => .info,
        .debug => .debug,
    };
}

fn formatToBuf(buf: []u8, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, format, args) catch "log message exceeded the buffer size";
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    if (severity(level) > current_level) return;

    switch (current_target) {
        .null => {},
        .console => writeConsole(level, format, args),
        .console_prefixed => writeConsolePrefixed(level, format, args),
        .kmsg => writeKmsg(level, format, args),
        .journal => writeJournal(level, scope, format, args),
        // Resolution replaces these with a concrete target.
        .journal_or_kmsg, .auto => writeKmsg(level, format, args),
    }
}

/// Write only the message to stderr, colored by severity when stderr is a
/// terminal. There is no time, level, or scope prefix.
fn writeConsole(
    comptime level: std.log.Level,
    comptime format: []const u8,
    args: anytype,
) void {
    var message_buf: [4096]u8 = undefined;
    const message = formatToBuf(&message_buf, format, args);
    const painter: style.Painter = .{ .options = style.Options.detectFor(std.io.getStdErr(), false, false) };

    std.debug.lockStdErr();
    defer std.debug.unlockStdErr();
    const stderr = std.io.getStdErr().writer();
    painter.writeLog(stderr, logSeverity(level), message) catch return;
    stderr.writeAll("\n") catch return;
}

/// `console-prefixed` keeps its `<N>` facility/severity framing, but the
/// message itself is still the only text that follows it.
fn writeConsolePrefixed(
    comptime level: std.log.Level,
    comptime format: []const u8,
    args: anytype,
) void {
    var message_buf: [4096]u8 = undefined;
    var prefix_buf: [16]u8 = undefined;

    const message = formatToBuf(&message_buf, format, args);
    const prefix = std.fmt.bufPrint(&prefix_buf, "<{d}>", .{priorityCode(level)}) catch return;
    const painter: style.Painter = .{ .options = style.Options.detectFor(std.io.getStdErr(), false, false) };

    std.debug.lockStdErr();
    defer std.debug.unlockStdErr();
    const stderr = std.io.getStdErr().writer();
    stderr.writeAll(prefix) catch return;
    painter.writeLog(stderr, logSeverity(level), message) catch return;
    stderr.writeAll("\n") catch return;
}

fn writeKmsg(
    comptime level: std.log.Level,
    comptime format: []const u8,
    args: anytype,
) void {
    const fd = kmsg_fd orelse {
        writeConsole(level, format, args);
        return;
    };

    var message_buf: [4096]u8 = undefined;
    var line_buf: [4200]u8 = undefined;

    const message = formatToBuf(&message_buf, format, args);
    // The kernel needs the priority prefix; the rest is the message alone.
    const line = std.fmt.bufPrint(&line_buf, "<{d}>{s}\n", .{
        priorityCode(level),
        message,
    }) catch return;

    const file = std.fs.File{ .handle = fd };
    file.writeAll(line) catch {};
}

fn writeJournal(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    var message_buf: [4096]u8 = undefined;
    const message = formatToBuf(&message_buf, format, args);

    const logger = if (journal_logger) |*logger| logger else {
        writeConsole(level, format, args);
        return;
    };

    const msg = logger.message(journalPriority(level)) catch return;
    msg.addKV("MESSAGE", message) catch {
        msg.cancel();
        return;
    };
    if (scope != std.log.default_log_scope) {
        msg.addKV("LOG_SCOPE", @tagName(scope)) catch {
            msg.cancel();
            return;
        };
    }
    msg.send() catch {
        msg.cancel();
        return;
    };
}

/// Parse a level name or number. Numbers above 7 are clamped to debug, as
/// systemd does; negative numbers and unknown names are rejected.
pub fn parse(value: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return null;

    if (trimmed[0] >= '0' and trimmed[0] <= '9') {
        for (trimmed) |c| {
            if (c < '0' or c > '9') return null;
        }
        // Digits only: values above 7 (including u64 overflow) mean debug.
        const number = std.fmt.parseInt(u64, trimmed, 10) catch return level_debug;
        return @intCast(@min(number, level_debug));
    }

    if (std.ascii.eqlIgnoreCase(trimmed, "emerg")) return level_emerg;
    if (std.ascii.eqlIgnoreCase(trimmed, "alert")) return level_alert;
    if (std.ascii.eqlIgnoreCase(trimmed, "crit")) return level_crit;
    if (std.ascii.eqlIgnoreCase(trimmed, "err")) return level_err;
    if (std.ascii.eqlIgnoreCase(trimmed, "warning")) return level_warning;
    if (std.ascii.eqlIgnoreCase(trimmed, "notice")) return level_notice;
    if (std.ascii.eqlIgnoreCase(trimmed, "info")) return level_info;
    if (std.ascii.eqlIgnoreCase(trimmed, "debug")) return level_debug;
    return null;
}

/// Extract `systemd.log_level=` from the kernel command line. Later valid
/// occurrences win; invalid occurrences are ignored.
pub fn parseCmdline(text: []const u8) ?u8 {
    return parseCmdlineValue(u8, text, "systemd.log_level=", parse);
}

/// Extract `systemd.log_target=` from the kernel command line. Later valid
/// occurrences win; invalid occurrences are ignored.
pub fn parseCmdlineTarget(text: []const u8) ?Target {
    return parseCmdlineValue(Target, text, "systemd.log_target=", Target.parse);
}

fn parseCmdlineValue(
    comptime T: type,
    text: []const u8,
    prefix: []const u8,
    parseFn: fn ([]const u8) ?T,
) ?T {
    var result: ?T = null;
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (tokens.next()) |token| {
        if (!std.mem.startsWith(u8, token, prefix)) continue;
        if (parseFn(token[prefix.len..])) |value| result = value;
    }
    return result;
}

/// Extract `[Manager] LogLevel=` from a systemd-style configuration file.
/// Later valid occurrences win; invalid values are ignored.
pub fn parseSystemConf(text: []const u8) ?u8 {
    return parseSystemConfValue(u8, text, "LogLevel", parse);
}

/// Extract `[Manager] LogTarget=` from a systemd-style configuration file.
/// Later valid occurrences win; invalid values are ignored.
pub fn parseSystemConfTarget(text: []const u8) ?Target {
    return parseSystemConfValue(Target, text, "LogTarget", Target.parse);
}

fn parseSystemConfValue(
    comptime T: type,
    text: []const u8,
    key_name: []const u8,
    parseFn: fn ([]const u8) ?T,
) ?T {
    var result: ?T = null;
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
        if (!std.mem.eql(u8, section, "Manager")) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (!std.mem.eql(u8, key, key_name)) continue;
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (parseFn(value)) |parsed| result = parsed;
    }
    return result;
}

/// Resolve the effective log level and target and open the selected backend.
///
/// Priority: `--log-level`/`--log-target`, then the kernel command line, then
/// `SYSTEMD_LOG_LEVEL`/`SYSTEMD_LOG_TARGET`, then `[Manager] LogLevel=` and
/// `LogTarget=` in `/etc/systemd/system.conf` and its `system.conf.d`
/// drop-ins. Invalid values are skipped. The kernel command line is always
/// read so a failure is reported, even when a higher-priority source is valid.
pub fn resolve(
    allocator: Allocator,
    roots: roots_mod.Roots,
    cli_level: ?[]const u8,
    cli_target: ?[]const u8,
) struct { level: u8, target: Target } {
    const from_cli = if (cli_level) |value| parse(value) else null;
    const from_cli_target = if (cli_target) |value| Target.parse(value) else null;
    const from_env = if (std.posix.getenv(env_name)) |value| parse(value) else null;
    const from_env_target = if (std.posix.getenv(target_env_name)) |value| Target.parse(value) else null;
    const from_conf = readSystemConfValue(allocator, u8, "LogLevel", parse);
    const from_conf_target = readSystemConfValue(allocator, Target, "LogTarget", Target.parse);

    var from_cmdline: ?u8 = null;
    var from_cmdline_target: ?Target = null;
    var cmdline_error: ?anyerror = null;
    const cmdline_path = roots.procPath(allocator, "cmdline") catch null;
    if (cmdline_path) |path| {
        const text = std.fs.cwd().readFileAlloc(allocator, path, 64 * 1024) catch |err| blk: {
            cmdline_error = err;
            break :blk null;
        };
        if (text) |content| {
            from_cmdline = parseCmdline(content);
            from_cmdline_target = parseCmdlineTarget(content);
        }
    }

    current_level = from_cli orelse from_cmdline orelse from_env orelse from_conf orelse default_level;

    const requested_target = from_cli_target orelse from_cmdline_target orelse from_env_target orelse from_conf_target orelse default_target;
    configure(allocator, roots, requested_target);

    if (cmdline_error) |err| {
        std.log.warn("Could not read /proc/cmdline: {s}.", .{@errorName(err)});
    }
    return .{ .level = current_level, .target = current_target };
}

fn readSystemConfValue(
    allocator: Allocator,
    comptime T: type,
    key_name: []const u8,
    parseFn: fn ([]const u8) ?T,
) ?T {
    var result: ?T = null;

    if (std.fs.cwd().readFileAlloc(allocator, system_conf_path, 256 * 1024) catch null) |text| {
        if (parseSystemConfValue(T, text, key_name, parseFn)) |value| result = value;
    }

    const dir_path = std.fmt.allocPrint(allocator, "{s}.d", .{system_conf_path}) catch return result;
    var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch return result;
    defer dir.close();

    var names: std.ArrayListUnmanaged([]const u8) = .{};
    var it = dir.iterate();
    while (it.next() catch null) |entry| {
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        if (!std.mem.endsWith(u8, entry.name, ".conf")) continue;
        names.append(allocator, allocator.dupe(u8, entry.name) catch continue) catch continue;
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    for (names.items) |name| {
        const full = std.fs.path.join(allocator, &.{ dir_path, name }) catch continue;
        const text = std.fs.cwd().readFileAlloc(allocator, full, 256 * 1024) catch continue;
        if (parseSystemConfValue(T, text, key_name, parseFn)) |value| result = value;
    }

    return result;
}

fn configure(allocator: Allocator, roots: roots_mod.Roots, requested: Target) void {
    var target = requested;
    if (target == .auto) {
        target = if (stderrIsTty()) .console else .journal_or_kmsg;
    }

    switch (target) {
        .journal => {
            if (openJournal(allocator, roots)) |logger| {
                journal_logger = logger;
                current_target = .journal;
            } else {
                // systemd falls back to the console when the journal cannot
                // be opened and kmsg was not requested.
                current_target = .console;
            }
        },
        .journal_or_kmsg => {
            if (openJournal(allocator, roots)) |logger| {
                journal_logger = logger;
                current_target = .journal;
            } else if (openKmsg(allocator, roots)) |fd| {
                kmsg_fd = fd;
                current_target = .kmsg;
            } else {
                current_target = .console;
            }
        },
        .kmsg => {
            if (openKmsg(allocator, roots)) |fd| {
                kmsg_fd = fd;
                current_target = .kmsg;
            } else {
                current_target = .console;
            }
        },
        .console => current_target = .console,
        .console_prefixed => current_target = .console_prefixed,
        .null => current_target = .null,
        .auto => unreachable,
    }
}

fn stderrIsTty() bool {
    return std.posix.isatty(std.io.getStdErr().handle);
}

fn openJournal(allocator: Allocator, roots: roots_mod.Roots) ?journalz.Logger {
    const socket_path = std.fs.path.join(allocator, &.{ roots.run, "systemd/journal/socket" }) catch return null;
    std.fs.cwd().access(socket_path, .{}) catch return null;
    return journalz.Logger.initPath(identifier, .DAEMON, socket_path) catch null;
}

fn openKmsg(allocator: Allocator, roots: roots_mod.Roots) ?std.posix.fd_t {
    const path = roots.devPath(allocator, "kmsg") catch return null;
    const file = std.fs.cwd().openFile(path, .{ .mode = .write_only }) catch return null;
    return file.handle;
}

const testing = std.testing;

test "log level names and numbers" {
    try testing.expectEqual(level_emerg, parse("emerg").?);
    try testing.expectEqual(level_alert, parse("alert").?);
    try testing.expectEqual(level_crit, parse("crit").?);
    try testing.expectEqual(level_err, parse("err").?);
    try testing.expectEqual(level_warning, parse("warning").?);
    try testing.expectEqual(level_notice, parse("notice").?);
    try testing.expectEqual(level_info, parse("info").?);
    try testing.expectEqual(level_debug, parse("debug").?);
    try testing.expectEqual(level_err, parse("3").?);
    try testing.expectEqual(level_debug, parse("7").?);
    try testing.expectEqual(level_debug, parse("42").?);
    try testing.expectEqual(level_debug, parse("999999999999999999999999").?);
    try testing.expect(parse("-1") == null);
    try testing.expect(parse("9x") == null);
    try testing.expect(parse("verbose") == null);
}

test "log target names" {
    try testing.expectEqual(Target.console, Target.parse("console").?);
    try testing.expectEqual(Target.console_prefixed, Target.parse("console-prefixed").?);
    try testing.expectEqual(Target.kmsg, Target.parse("kmsg").?);
    try testing.expectEqual(Target.journal, Target.parse("journal").?);
    try testing.expectEqual(Target.journal_or_kmsg, Target.parse("journal-or-kmsg").?);
    try testing.expectEqual(Target.auto, Target.parse("auto").?);
    try testing.expectEqual(Target.null, Target.parse("null").?);
    try testing.expect(Target.parse("syslog") == null);
    try testing.expect(Target.parse("") == null);
}

test "kernel command line and system.conf parsing" {
    try testing.expectEqual(level_debug, parseCmdline("quiet systemd.log_level=debug splash").?);
    try testing.expectEqual(level_info, parseCmdline("systemd.log_level=debug systemd.log_level=info").?);
    try testing.expectEqual(level_info, parseCmdline("systemd.log_level=info systemd.log_level=bogus").?);
    try testing.expect(parseCmdline("quiet splash") == null);

    try testing.expectEqual(Target.kmsg, parseCmdlineTarget("quiet systemd.log_target=kmsg splash").?);
    try testing.expectEqual(Target.journal, parseCmdlineTarget("systemd.log_target=kmsg systemd.log_target=journal").?);
    try testing.expectEqual(Target.journal, parseCmdlineTarget("systemd.log_target=journal systemd.log_target=bogus").?);
    try testing.expect(parseCmdlineTarget("quiet splash") == null);

    const conf =
        \\[Manager]
        \\#LogLevel=debug
        \\LogLevel=notice
        \\#LogTarget=kmsg
        \\LogTarget=journal-or-kmsg
        \\[Other]
        \\LogLevel=err
        \\LogTarget=null
        \\
    ;
    try testing.expectEqual(level_notice, parseSystemConf(conf).?);
    try testing.expectEqual(Target.journal_or_kmsg, parseSystemConfTarget(conf).?);
    try testing.expect(parseSystemConf("[Other]\nLogLevel=err\n") == null);
    try testing.expect(parseSystemConfTarget("[Other]\nLogTarget=null\n") == null);
}
