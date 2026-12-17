const std = @import("std");
const posix = std.posix;

pub const Flags = packed struct {
    disable: bool = false,
    jump_to_end: bool = false,
};

pub const PagerFlags = Flags;

const Allocator = std.mem.Allocator;

const less_default_opts = "FRSXMK";

var pager_pid: posix.pid_t = 0;
var stored_stdout: posix.fd_t = -1;
var stored_stderr: posix.fd_t = -1;
var stdout_redirected = false;
var stderr_redirected = false;
var open_attempted = false;
var ignored_sigint = false;
var ignored_sigpipe = false;

fn parseBoolean(value: []const u8) ?bool {
    const true_values = [_][]const u8{ "1", "yes", "y", "true", "t", "on" };
    const false_values = [_][]const u8{ "0", "no", "n", "false", "f", "off" };
    for (true_values) |candidate| {
        if (std.ascii.eqlIgnoreCase(value, candidate)) return true;
    }
    for (false_values) |candidate| {
        if (std.ascii.eqlIgnoreCase(value, candidate)) return false;
    }
    return null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        for (needle, 0..) |ch, j| {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(ch)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

fn localeIsUtf8() bool {
    const names = [_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" };
    for (names) |name| {
        if (posix.getenv(name)) |value| {
            if (value.len == 0) continue;
            return containsIgnoreCase(value, "utf-8") or containsIgnoreCase(value, "utf8");
        }
    }
    return false;
}

fn runningWithEscalatedPrivileges() bool {
    if (posix.getenv("SUDO_UID") != null) return true;
    if (posix.getenv("PKEXEC_UID") != null) return true;
    if (std.os.linux.getuid() != std.os.linux.geteuid()) return true;
    return false;
}

fn terminalIsDumb() bool {
    if (!posix.isatty(posix.STDOUT_FILENO) or !posix.isatty(posix.STDERR_FILENO)) return true;
    const term = posix.getenv("TERM") orelse return true;
    return std.mem.eql(u8, term, "dumb");
}

fn writeAllFd(fd: posix.fd_t, data: []const u8) bool {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = std.os.linux.write(fd, data[offset..].ptr, data.len - offset);
        const errno = std.os.linux.E.init(rc);
        if (errno == .INTR) continue;
        if (errno != .SUCCESS) return false;
        offset += @intCast(rc);
    }
    return true;
}

fn fallbackCopy() noreturn {
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const rc = std.os.linux.read(posix.STDIN_FILENO, &buf, buf.len);
        const errno = std.os.linux.E.init(rc);
        if (errno == .INTR) continue;
        if (errno != .SUCCESS) posix.exit(1);
        const n: usize = @intCast(rc);
        if (n == 0) break;
        if (!writeAllFd(posix.STDOUT_FILENO, buf[0..n])) posix.exit(1);
    }
    posix.exit(0);
}

fn writePagerName(fd: posix.fd_t, name: []const u8) bool {
    return writeAllFd(fd, name) and writeAllFd(fd, "\n");
}

fn tryExec(name: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) void {
    const result = posix.execvpeZ(name, argv, envp);
    if (result == error.FileNotFound) return;
    if (result == error.AccessDenied) return;
    if (result == error.InvalidExe) return;
    if (result == error.SystemResources) return;
    if (result == error.FileSystem) return;
    if (result == error.NotDir) return;
    if (result == error.NameTooLong) return;
}

fn resetSignal(sig: u6) void {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.empty_sigset,
        .flags = 0,
    };
    posix.sigaction(sig, &action, null);
}

fn ignoreSignal(sig: u6) void {
    // Use the raw syscall: the Zig 0.14 compiler crashes when passing
    // SIG_IGN through std.posix.sigaction.
    const linux = std.os.linux;
    var ksa: linux.k_sigaction = .{
        .handler = @ptrFromInt(1),
        .flags = 0,
        .restorer = undefined,
        .mask = std.mem.zeroes(@TypeOf(@as(linux.k_sigaction, undefined).mask)),
    };
    _ = linux.syscall4(.rt_sigaction, sig, @intFromPtr(&ksa), 0, @sizeOf(@TypeOf(ksa.mask)));
}

fn makeArgv(a: Allocator, args: []const [:0]const u8) ![*:null]const ?[*:0]const u8 {
    const buf = try a.allocSentinel(?[*:0]const u8, args.len, null);
    for (args, 0..) |arg, index| buf[index] = arg.ptr;
    return @ptrCast(buf.ptr);
}

fn makeSingleArgv(a: Allocator, name: [:0]const u8) ![*:null]const ?[*:0]const u8 {
    const buf = try a.allocSentinel(?[*:0]const u8, 1, null);
    buf[0] = name.ptr;
    return @ptrCast(buf.ptr);
}

pub fn open(flags: Flags) void {
    if (flags.disable) return;
    if (pager_pid != 0 or open_attempted) return;
    open_attempted = true;

    if (terminalIsDumb()) return;

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pager_args: std.ArrayListUnmanaged([:0]const u8) = .{};
    if (posix.getenv("SYSTEMD_PAGER") orelse posix.getenv("PAGER")) |pager_env| {
        var it = std.mem.tokenizeAny(u8, pager_env, " \t\n\r");
        while (it.next()) |word| {
            const token = arena.dupeZ(u8, word) catch return;
            pager_args.append(arena, token) catch return;
        }
        if (pager_args.items.len == 0 or
            (pager_args.items.len == 1 and std.mem.eql(u8, pager_args.items[0], "cat")))
        {
            return;
        }
    }

    const explicit_argv: ?[*:null]const ?[*:0]const u8 = if (pager_args.items.len > 0)
        makeArgv(arena, pager_args.items) catch return
    else
        null;

    const less_opts: []const u8 = blk: {
        const configured = posix.getenv("SYSTEMD_LESS") orelse less_default_opts;
        if (flags.jump_to_end) {
            break :blk std.fmt.allocPrint(arena, "{s} +G", .{configured}) catch return;
        }
        break :blk configured;
    };

    var env = std.process.getEnvMap(arena) catch return;
    env.put("LESS", less_opts) catch return;
    if (posix.getenv("SYSTEMD_LESSCHARSET")) |charset| {
        env.put("LESSCHARSET", charset) catch return;
    } else if (localeIsUtf8()) {
        env.put("LESSCHARSET", "utf-8") catch return;
    }

    var trust_pager = false;
    var use_secure_mode = false;
    if (posix.getenv("SYSTEMD_PAGERSECURE")) |value| {
        if (parseBoolean(value)) |enabled| {
            trust_pager = true;
            use_secure_mode = enabled;
        } else {
            use_secure_mode = true;
        }
    } else {
        use_secure_mode = runningWithEscalatedPrivileges();
    }
    if (use_secure_mode) {
        env.put("LESSSECURE", "1") catch return;
    } else {
        env.remove("LESSSECURE");
    }

    const envp_slice = std.process.createEnvironFromMap(arena, &env, .{}) catch return;
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(envp_slice.ptr);

    const argv_pager = makeSingleArgv(arena, "pager") catch return;
    const argv_less = makeSingleArgv(arena, "less") catch return;
    const argv_more = makeSingleArgv(arena, "more") catch return;

    const pipe_fds = posix.pipe2(.{ .CLOEXEC = true }) catch return;
    const name_pipe = posix.pipe2(.{ .CLOEXEC = true }) catch {
        posix.close(pipe_fds[0]);
        posix.close(pipe_fds[1]);
        return;
    };

    const pid = posix.fork() catch {
        posix.close(pipe_fds[0]);
        posix.close(pipe_fds[1]);
        posix.close(name_pipe[0]);
        posix.close(name_pipe[1]);
        return;
    };

    if (pid == 0) {
        // Child: start the pager with the pipe as stdin.
        _ = std.os.linux.prctl(@intFromEnum(std.os.linux.PR.SET_PDEATHSIG), @intCast(posix.SIG.INT), 0, 0, 0);
        resetSignal(posix.SIG.INT);
        resetSignal(posix.SIG.PIPE);
        posix.dup2(pipe_fds[0], posix.STDIN_FILENO) catch posix.exit(1);
        posix.close(pipe_fds[0]);
        posix.close(pipe_fds[1]);
        posix.close(name_pipe[0]);

        if (trust_pager) {
            if (explicit_argv) |argv| {
                const name = pager_args.items[0];
                if (!writePagerName(name_pipe[1], name)) posix.exit(1);
                tryExec(name.ptr, argv, envp);
            }
        }

        const fallback = [_]struct { name: [:0]const u8, argv: [*:null]const ?[*:0]const u8 }{
            .{ .name = "pager", .argv = argv_pager },
            .{ .name = "less", .argv = argv_less },
            .{ .name = "more", .argv = argv_more },
        };
        for (fallback) |entry| {
            if (use_secure_mode and !std.mem.eql(u8, entry.name, "less")) continue;
            if (!writePagerName(name_pipe[1], entry.name)) posix.exit(1);
            tryExec(entry.name.ptr, entry.argv, envp);
        }

        if (!writePagerName(name_pipe[1], "(built-in)")) posix.exit(1);
        posix.close(name_pipe[1]);
        fallbackCopy();
    }

    // Parent: redirect stdout and stderr into the pager pipe.
    posix.close(pipe_fds[0]);
    posix.close(name_pipe[1]);

    var name_buf: [4096]u8 = undefined;
    var name_len: usize = 0;
    while (true) {
        const rc = std.os.linux.read(name_pipe[0], name_buf[name_len..].ptr, name_buf.len - name_len);
        const errno = std.os.linux.E.init(rc);
        if (errno == .INTR) continue;
        if (errno != .SUCCESS) break;
        const n: usize = @intCast(rc);
        if (n == 0) break;
        name_len += n;
        if (name_len == name_buf.len) break;
    }
    posix.close(name_pipe[0]);

    var pager_name: []const u8 = "";
    var lines = std.mem.splitScalar(u8, name_buf[0..name_len], '\n');
    while (lines.next()) |line| {
        if (line.len > 0) pager_name = line;
    }
    const ignore_sigint = std.mem.eql(u8, pager_name, "less") and
        std.mem.indexOfScalar(u8, less_opts, 'K') == null;

    stored_stdout = posix.dup(posix.STDOUT_FILENO) catch {
        posix.close(pipe_fds[1]);
        _ = posix.waitpid(pid, 0);
        return;
    };
    posix.dup2(pipe_fds[1], posix.STDOUT_FILENO) catch {
        posix.close(stored_stdout);
        stored_stdout = -1;
        posix.close(pipe_fds[1]);
        _ = posix.waitpid(pid, 0);
        return;
    };
    stdout_redirected = true;

    stored_stderr = posix.dup(posix.STDERR_FILENO) catch {
        posix.dup2(stored_stdout, posix.STDOUT_FILENO) catch {};
        posix.close(stored_stdout);
        stored_stdout = -1;
        stdout_redirected = false;
        posix.close(pipe_fds[1]);
        _ = posix.waitpid(pid, 0);
        return;
    };
    posix.dup2(pipe_fds[1], posix.STDERR_FILENO) catch {
        posix.dup2(stored_stderr, posix.STDERR_FILENO) catch {};
        posix.close(stored_stderr);
        stored_stderr = -1;
        posix.dup2(stored_stdout, posix.STDOUT_FILENO) catch {};
        posix.close(stored_stdout);
        stored_stdout = -1;
        stdout_redirected = false;
        posix.close(pipe_fds[1]);
        _ = posix.waitpid(pid, 0);
        return;
    };
    stderr_redirected = true;
    posix.close(pipe_fds[1]);

    pager_pid = pid;
    ignoreSignal(posix.SIG.PIPE);
    ignored_sigpipe = true;
    if (ignore_sigint) {
        ignoreSignal(posix.SIG.INT);
        ignored_sigint = true;
    }
}

pub fn close() void {
    if (pager_pid == 0) return;

    if (stdout_redirected) {
        if (stored_stdout >= 0) {
            posix.dup2(stored_stdout, posix.STDOUT_FILENO) catch {};
            posix.close(stored_stdout);
        } else {
            posix.close(posix.STDOUT_FILENO);
        }
        stored_stdout = -1;
    }
    stdout_redirected = false;
    if (stderr_redirected) {
        if (stored_stderr >= 0) {
            posix.dup2(stored_stderr, posix.STDERR_FILENO) catch {};
            posix.close(stored_stderr);
        } else {
            posix.close(posix.STDERR_FILENO);
        }
        stored_stderr = -1;
    }
    stderr_redirected = false;

    if (ignored_sigint) {
        resetSignal(posix.SIG.INT);
        ignored_sigint = false;
    }
    if (ignored_sigpipe) {
        resetSignal(posix.SIG.PIPE);
        ignored_sigpipe = false;
    }

    posix.kill(pager_pid, posix.SIG.CONT) catch {};
    _ = posix.waitpid(pager_pid, 0);
    pager_pid = 0;
    open_attempted = false;
}

pub fn have() bool {
    return pager_pid != 0;
}
