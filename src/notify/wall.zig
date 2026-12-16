const std = @import("std");
const roots_mod = @import("../state/roots.zig");
const errors = @import("../state/errors.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const Recipient = struct {
    user: []const u8,
    tty: []const u8,
};

const utmp_size = 384;

fn field(bytes: []const u8, offset: usize, max: usize) []const u8 {
    if (offset + max > bytes.len) return "";
    const raw = bytes[offset .. offset + max];
    const end = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
    return std.mem.trim(u8, raw[0..end], " \t\r\n");
}

fn isTerminalLine(line: []const u8) bool {
    if (std.mem.startsWith(u8, line, "tty")) return true;
    if (std.mem.startsWith(u8, line, "pts/")) return true;
    if (std.mem.eql(u8, line, "console")) return true;
    return false;
}

fn appendRecipient(a: Allocator, list: *std.ArrayListUnmanaged(Recipient), user: []const u8, tty: []const u8) !void {
    if (user.len == 0 or tty.len == 0) return;
    if (!isTerminalLine(tty)) return;
    for (list.items) |item| {
        if (std.mem.eql(u8, item.user, user) and std.mem.eql(u8, item.tty, tty)) return;
    }
    try list.append(a, .{
        .user = try a.dupe(u8, user),
        .tty = try a.dupe(u8, tty),
    });
}

fn fromUtmp(a: Allocator, roots: roots_mod.Roots, list: *std.ArrayListUnmanaged(Recipient), errs: *errors.List) !bool {
    const path = try fs.join(a, &.{ roots.run, "utmp" });
    const data = fs.readFileAlloc(a, path, 4 * 1024 * 1024) catch |err| {
        if (err != error.data_absent) errs.add("notify.utmp", err);
        return false;
    };
    var offset: usize = 0;
    while (offset + utmp_size <= data.len) : (offset += utmp_size) {
        const record = data[offset .. offset + utmp_size];
        const type_raw = std.mem.readInt(i16, record[0..2], .little);
        if (type_raw != 7) continue; // USER_PROCESS
        const line = field(record, 8, 32);
        const user = field(record, 44, 32);
        try appendRecipient(a, list, user, line);
    }
    return true;
}

fn fromLogind(a: Allocator, roots: roots_mod.Roots, list: *std.ArrayListUnmanaged(Recipient)) !void {
    const dir = try fs.join(a, &.{ roots.run, "systemd", "sessions" });
    const names = fs.listNames(a, dir) catch return;
    for (names) |name| {
        const path = try fs.join(a, &.{ dir, name });
        const text = fs.readFileAlloc(a, path, 64 * 1024) catch continue;
        var user: []const u8 = "";
        var tty: []const u8 = "";
        var active = false;
        var state_active = false;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..eq];
            const value = std.mem.trim(u8, line[eq + 1 ..], " \t\r");
            if (std.mem.eql(u8, key, "User")) user = value;
            if (std.mem.eql(u8, key, "TTY")) tty = value;
            if (std.mem.eql(u8, key, "Active")) active = std.mem.eql(u8, value, "yes") or std.mem.eql(u8, value, "1");
            if (std.mem.eql(u8, key, "State")) state_active = std.mem.eql(u8, value, "active");
        }
        if (active or state_active) {
            try appendRecipient(a, list, user, tty);
        }
    }
}

pub fn collectRecipients(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) ![]const Recipient {
    var list: std.ArrayListUnmanaged(Recipient) = .{};
    const utmp_ok = try fromUtmp(a, roots, &list, errs);
    if (!utmp_ok or list.items.len == 0) {
        try fromLogind(a, roots, &list);
    }
    return list.items;
}

pub fn buildMessage(a: Allocator, running_release: []const u8, target_release: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\Kernel update installed.
        \\
        \\Running kernel : {s}
        \\Next boot      : {s}
        \\
        \\This system needs a reboot to activate the new kernel.
        \\Please save your work and reboot at your earliest convenience.
        \\
    , .{ running_release, target_release });
}

pub fn buildHealthMessage(
    a: Allocator,
    running_release: []const u8,
    reasons: []const []const u8,
) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .{};
    const writer = out.writer(a);
    try writer.print(
        "Kernel health warning.\n\nRunning kernel : {s}\nHealth         : warning\n",
        .{running_release},
    );
    if (reasons.len > 0) {
        try writer.writeAll("\nReasons:\n");
        for (reasons) |reason| {
            try writer.print("  - {s}\n", .{reason});
        }
    }
    try writer.writeAll("\nRun 'kernelctl health' for details.\n");
    return out.items;
}

fn isAllDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

fn writeTty(
    a: Allocator,
    roots: roots_mod.Roots,
    tty: []const u8,
    message: []const u8,
    errs: *errors.List,
) bool {
    const path = fs.join(a, &.{ roots.dev, tty }) catch return false;
    const fd = std.posix.open(path, .{
        .ACCMODE = .WRONLY,
        .NOCTTY = true,
        .NONBLOCK = true,
    }, 0) catch |err| {
        errs.add("notify.delivery", err);
        return false;
    };
    defer std.posix.close(fd);
    const payload = std.fmt.allocPrint(a, "\r\n{s}\r\n", .{message}) catch return false;
    var written: usize = 0;
    while (written < payload.len) {
        const n = std.posix.write(fd, payload[written..]) catch break;
        if (n == 0) break;
        written += n;
    }
    return written == payload.len;
}

pub fn deliver(
    a: Allocator,
    roots: roots_mod.Roots,
    recipients: []const Recipient,
    message: []const u8,
    errs: *errors.List,
) u64 {
    var delivered: u64 = 0;
    for (recipients) |recipient| {
        if (writeTty(a, roots, recipient.tty, message, errs)) delivered += 1;
    }
    if (delivered == 0 and recipients.len > 0) {
        errs.addReason("notify.delivery", "permission_denied");
    }
    return delivered;
}

/// Write the message to every virtual console and pseudo-terminal. Serial
/// ports and the tty0 alias are deliberately skipped: serial lines may be
/// connected to unrelated equipment, and tty0 would duplicate the active VT.
pub fn deliverAllTtys(
    a: Allocator,
    roots: roots_mod.Roots,
    message: []const u8,
    errs: *errors.List,
) u64 {
    var delivered: u64 = 0;

    var dev = std.fs.cwd().openDir(roots.dev, .{ .iterate = true }) catch |err| {
        errs.add("notify.dev", err);
        return 0;
    };
    defer dev.close();
    var dev_it = dev.iterate();
    while (true) {
        const entry = (dev_it.next() catch break) orelse break;
        if (entry.kind == .directory or entry.kind == .sym_link) continue;
        if (!std.mem.startsWith(u8, entry.name, "tty")) continue;
        const suffix = entry.name[3..];
        if (!isAllDigits(suffix)) continue;
        if (std.mem.eql(u8, suffix, "0")) continue;
        if (writeTty(a, roots, entry.name, message, errs)) delivered += 1;
    }

    const pts_path = fs.join(a, &.{ roots.dev, "pts" }) catch return delivered;
    var pts = std.fs.cwd().openDir(pts_path, .{ .iterate = true }) catch return delivered;
    defer pts.close();
    var pts_it = pts.iterate();
    while (true) {
        const entry = (pts_it.next() catch break) orelse break;
        if (entry.kind == .directory or entry.kind == .sym_link) continue;
        if (!isAllDigits(entry.name)) continue;
        const tty = fs.join(a, &.{ "pts", entry.name }) catch continue;
        if (writeTty(a, roots, tty, message, errs)) delivered += 1;
    }

    if (delivered == 0) {
        errs.addReason("notify.delivery", "permission_denied");
    }
    return delivered;
}

fn runWall(a: Allocator, message: []const u8, errs: *errors.List) bool {
    const candidates = [_][]const u8{ "/usr/bin/wall", "/bin/wall", "wall" };
    for (candidates) |program| {
        var child = std.process.Child.init(&.{ program, "-t", "5" }, a);
        child.stdin_behavior = .Pipe;
        child.stdout_behavior = .Ignore;
        child.stderr_behavior = .Pipe;
        child.spawn() catch |err| {
            if (err == error.FileNotFound) continue;
            errs.add("notify.wall", err);
            return false;
        };

        var write_ok = true;
        if (child.stdin) |stdin| {
            stdin.writeAll(message) catch {
                write_ok = false;
            };
            stdin.close();
            child.stdin = null;
        }

        // wall exits 0 even when it could not open a single session tty, so a
        // clean exit alone does not prove delivery: any diagnostic on stderr
        // means at least one target was missed. The stream is drained until
        // EOF so wall cannot block on a full pipe.
        var diagnostics: [1024]u8 = undefined;
        var diag_len: usize = 0;
        if (child.stderr) |stderr| {
            while (true) {
                var chunk: [256]u8 = undefined;
                const n = stderr.read(&chunk) catch break;
                if (n == 0) break;
                const space = diagnostics.len - diag_len;
                if (space == 0) continue;
                const copy = @min(n, space);
                @memcpy(diagnostics[diag_len .. diag_len + copy], chunk[0..copy]);
                diag_len += copy;
            }
            stderr.close();
            child.stderr = null;
        }

        const term = child.wait() catch |err| {
            errs.add("notify.wall", err);
            return false;
        };
        const exited_ok = switch (term) {
            .Exited => |code| code == 0,
            else => false,
        };
        if (exited_ok and write_ok and diag_len == 0) return true;
        errs.addReason("notify.wall", "probe_failed");
        return false;
    }
    errs.addReason("notify.wall", "data_absent");
    return false;
}

/// Deliver a notification. When `allow_broadcast` is true the wall command is
/// used first, because it covers users that have no utmp or logind TTY entry.
/// If wall is unavailable or fails, every VT and pty is written directly.
/// Restricted recipient sets always use the filtered tty path so that
/// `--user=` and the include/exclude policy are not bypassed.
pub fn send(
    a: Allocator,
    roots: roots_mod.Roots,
    recipients: []const Recipient,
    message: []const u8,
    allow_broadcast: bool,
    errs: *errors.List,
) u64 {
    if (allow_broadcast) {
        if (runWall(a, message, errs)) return @intCast(recipients.len);
        return deliverAllTtys(a, roots, message, errs);
    }
    return deliver(a, roots, recipients, message, errs);
}

const testing = std.testing;

fn writeUtmpRecord(buf: []u8, record_type: i16, user: []const u8, tty: []const u8) void {
    @memset(buf, 0);
    std.mem.writeInt(i16, buf[0..2], record_type, .little);
    @memcpy(buf[8 .. 8 + tty.len], tty);
    @memcpy(buf[44 .. 44 + user.len], user);
}

test "utmp recipient collection and wall delivery" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realpathAlloc(a, ".");
    const run_dir = try std.fs.path.join(a, &.{ root, "run" });
    const dev_dir = try std.fs.path.join(a, &.{ root, "dev" });
    try std.fs.cwd().makePath(run_dir);
    try std.fs.cwd().makePath(dev_dir);

    var utmp = try a.alloc(u8, utmp_size * 3);
    writeUtmpRecord(utmp[0..utmp_size], 7, "alice", "pts/0");
    writeUtmpRecord(utmp[utmp_size .. utmp_size * 2], 7, "bob", "tty1");
    writeUtmpRecord(utmp[utmp_size * 2 ..], 8, "carol", "pts/2"); // not USER_PROCESS
    const utmp_path = try std.fs.path.join(a, &.{ run_dir, "utmp" });
    try fs.writeFile(utmp_path, utmp, 0o644);

    try std.fs.cwd().makePath(try std.fs.path.join(a, &.{ dev_dir, "pts" }));
    for ([_][]const u8{ "pts/0", "tty1", "pts/1", "tty0", "ttyS0", "pts/ptmx" }) |tty| {
        const path = try std.fs.path.join(a, &.{ dev_dir, tty });
        try fs.writeFile(path, "", 0o620);
    }

    var errs = errors.List.init(a);
    const roots: roots_mod.Roots = .{ .run = run_dir, .dev = dev_dir };
    const recipients = try collectRecipients(a, roots, &errs);
    try testing.expectEqual(@as(usize, 2), recipients.len);

    const message = try buildMessage(a, "6.8.0", "6.8.1");
    const delivered = deliver(a, roots, recipients, message, &errs);
    try testing.expectEqual(@as(u64, 2), delivered);

    const broadcast = deliverAllTtys(a, roots, message, &errs);
    try testing.expectEqual(@as(u64, 3), broadcast);
    for ([_][]const u8{ "tty0", "ttyS0", "pts/ptmx" }) |tty| {
        const path = try std.fs.path.join(a, &.{ dev_dir, tty });
        const contents = try fs.readFileAlloc(a, path, 4096);
        try testing.expectEqual(@as(usize, 0), contents.len);
    }
}
