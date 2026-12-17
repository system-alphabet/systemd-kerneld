const std = @import("std");
const ansi = @import("ansi_term");

pub const Allocator = std.mem.Allocator;

/// Color and emoji policy. Color is disabled when stdout is not a terminal,
/// when NO_COLOR is set, or when --plain is passed. Emoji are disabled by
/// --plain and TERM=dumb.
pub const Options = struct {
    color: bool = false,
    emoji: bool = true,

    pub fn detect(plain: bool, force_no_color: bool) Options {
        return detectFor(std.io.getStdOut(), plain, force_no_color);
    }

    /// Same policy as `detect`, but for a specific stream. The daemon uses
    /// stderr because that is where its console log target writes.
    pub fn detectFor(file: std.fs.File, plain: bool, force_no_color: bool) Options {
        const term = std.posix.getenv("TERM");
        const dumb = if (term) |value| std.mem.eql(u8, value, "dumb") else false;
        const no_color = force_no_color or std.posix.getenv("NO_COLOR") != null;
        const tty = file.isTty() and file.supportsAnsiEscapeCodes();
        return .{
            .color = tty and !no_color and !plain and !dumb,
            .emoji = !plain and !dumb,
        };
    }
};

/// Log severities shared by the daemon's console output and `kernelctl
/// monitor`. `err` and `emerg` are separate so monitor events can map
/// "critical" to the bold red emergency style.
pub const LogSeverity = enum {
    debug,
    info,
    warning,
    err,
    emerg,
};

fn logStyle(severity: LogSeverity) ansi.style.Style {
    return switch (severity) {
        .debug => .{ .foreground = .Cyan },
        .info => .{ .foreground = .White, .font_style = .{ .bold = true } },
        .warning => .{ .foreground = .Yellow },
        .err => .{ .foreground = .Red },
        .emerg => .{ .foreground = .Red, .font_style = .{ .bold = true } },
    };
}

/// Stable emoji vocabulary. Meaning is fixed across all commands.
pub const Emoji = struct {
    pub const running = "🟢";
    pub const boot_target = "📦";
    pub const reboot = "🔄";
    pub const initramfs = "🧩";
    pub const microcode = "🧠";
    pub const health = "💝";
    pub const security = "🔒";
    pub const history = "📜";
    pub const crash = "💥";
    pub const warning = "⚠️";
    pub const recommendation = "👉";
};

pub const Painter = struct {
    options: Options,

    pub fn paint(self: Painter, a: Allocator, style: ansi.style.Style, text: []const u8) ![]const u8 {
        if (!self.options.color) return text;
        var buf: std.ArrayListUnmanaged(u8) = .{};
        try ansi.format.updateStyle(buf.writer(a), style, null);
        try buf.appendSlice(a, text);
        try ansi.format.resetStyle(buf.writer(a));
        return buf.items;
    }

    /// Color a log message by severity. Only the message is emitted; the
    /// caller supplies any framing such as the console-prefixed `<N>`.
    pub fn paintLog(self: Painter, a: Allocator, severity: LogSeverity, text: []const u8) ![]const u8 {
        return self.paint(a, logStyle(severity), text);
    }

    /// Write a colored log message directly, avoiding an allocation in the
    /// daemon's log function.
    pub fn writeLog(self: Painter, writer: anytype, severity: LogSeverity, text: []const u8) !void {
        if (!self.options.color) {
            try writer.writeAll(text);
            return;
        }
        try ansi.format.updateStyle(writer, logStyle(severity), null);
        try writer.writeAll(text);
        try ansi.format.resetStyle(writer);
    }

    pub fn green(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .foreground = .Green }, text);
    }
    pub fn yellow(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .foreground = .Yellow }, text);
    }
    pub fn cyan(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .foreground = .Cyan }, text);
    }
    pub fn red(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .foreground = .Red }, text);
    }
    pub fn orange(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .foreground = .{ .Fixed = 208 } }, text);
    }
    pub fn dim(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .font_style = .{ .dim = true } }, text);
    }
    pub fn italic(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .font_style = .{ .italic = true } }, text);
    }
    pub fn boldRed(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .foreground = .Red, .font_style = .{ .bold = true } }, text);
    }
    pub fn boldYellow(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .foreground = .Yellow, .font_style = .{ .bold = true } }, text);
    }
    pub fn dimGreen(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .foreground = .Green, .font_style = .{ .dim = true } }, text);
    }
    pub fn bold(self: Painter, a: Allocator, text: []const u8) ![]const u8 {
        return self.paint(a, .{ .font_style = .{ .bold = true } }, text);
    }

    pub fn prefix(self: Painter, emoji: []const u8) []const u8 {
        return if (self.options.emoji) emoji else "";
    }
};

pub fn severityStyle(painter: Painter, a: Allocator, severity: []const u8) ![]const u8 {
    return severityStyleText(painter, a, severity, severity);
}

/// Style a display label using the color associated with `severity`, while
/// keeping the supplied text (for example an uppercased severity name).
pub fn severityStyleText(painter: Painter, a: Allocator, severity: []const u8, text: []const u8) ![]const u8 {
    if (std.mem.eql(u8, severity, "required") or std.mem.eql(u8, severity, "critical")) {
        return painter.boldRed(a, text);
    }
    if (std.mem.eql(u8, severity, "advised") or std.mem.eql(u8, severity, "warning")) {
        return painter.boldYellow(a, text);
    }
    if (std.mem.eql(u8, severity, "none") or std.mem.eql(u8, severity, "healthy")) {
        return painter.dimGreen(a, text);
    }
    if (std.mem.eql(u8, severity, "info")) {
        return painter.dim(a, text);
    }
    return painter.yellow(a, text);
}

pub fn healthStyle(painter: Painter, a: Allocator, level: []const u8) ![]const u8 {
    if (std.mem.eql(u8, level, "critical")) return painter.boldRed(a, "CRITICAL");
    if (std.mem.eql(u8, level, "degraded")) return painter.orange(a, "DEGRADED");
    if (std.mem.eql(u8, level, "warning")) return painter.yellow(a, "WARNING");
    if (std.mem.eql(u8, level, "healthy")) return painter.green(a, "healthy");
    return painter.yellow(a, level);
}
