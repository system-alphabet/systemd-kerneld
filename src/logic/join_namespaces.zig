const std = @import("std");
const roots_mod = @import("../state/roots.zig");
const namespaces_mod = @import("../state/namespaces.zig");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const Result = struct {
    exit_code: i64,
    stdout: []const u8,
    stderr: []const u8,
};

const max_output: usize = 1024 * 1024;

fn fail(error_out: *[]const u8, a: Allocator, comptime fmt: []const u8, args: anytype) anyerror {
    error_out.* = std.fmt.allocPrint(a, fmt, args) catch "Namespace join failed.";
    return error.NamespaceJoinFailed;
}

const Target = struct {
    kind: []const u8,
    fd: std.posix.fd_t,
};

fn defaultKinds(a: Allocator, roots: roots_mod.Roots, pid: i64, error_out: *[]const u8) ![]const []const u8 {
    const ns_leaf = std.fmt.allocPrint(a, "{d}/ns", .{pid}) catch return fail(error_out, a, "Out of memory.", .{});
    const ns_dir = roots.procPath(a, ns_leaf) catch return fail(error_out, a, "Cannot resolve the namespace directory for PID {d}.", .{pid});
    var kinds: std.ArrayListUnmanaged([]const u8) = .{};
    for (namespaces_mod.allowed_kinds) |kind| {
        const path = fs.join(a, &.{ ns_dir, kind }) catch continue;
        if (fs.exists(path)) kinds.append(a, kind) catch return fail(error_out, a, "Out of memory.", .{});
    }
    if (kinds.items.len == 0) {
        return fail(error_out, a, "No namespaces were found for PID {d}.", .{pid});
    }
    return kinds.items;
}

fn writeChildError(comptime fmt: []const u8, args: anytype) noreturn {
    var buf: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch "namespace join failed\n";
    _ = std.posix.write(2, text) catch {};
    std.posix.exit(126);
}

fn exitCodeFromStatus(status: u32) u8 {
    if (std.posix.W.IFEXITED(status)) return @intCast(std.posix.W.EXITSTATUS(status));
    if (std.posix.W.IFSIGNALED(status)) {
        const sig: u8 = @intCast(std.posix.W.TERMSIG(status));
        return 128 +% sig;
    }
    return 1;
}

pub fn run(
    a: Allocator,
    roots: roots_mod.Roots,
    pid: i64,
    requested_kinds: []const []const u8,
    command: []const []const u8,
    error_out: *[]const u8,
) anyerror!Result {
    if (pid <= 0) return fail(error_out, a, "The target PID must be a positive integer.", .{});
    if (command.len == 0) return fail(error_out, a, "No command was provided to run in the namespaces.", .{});

    var kinds: []const []const u8 = undefined;
    if (requested_kinds.len == 0) {
        kinds = try defaultKinds(a, roots, pid, error_out);
    } else {
        var list: std.ArrayListUnmanaged([]const u8) = .{};
        for (requested_kinds) |raw| {
            var it = std.mem.splitScalar(u8, raw, ',');
            while (it.next()) |piece| {
                const kind = std.mem.trim(u8, piece, " \t");
                if (kind.len == 0) continue;
                if (!namespaces_mod.isAllowedKind(kind)) {
                    return fail(error_out, a, "Unsupported namespace kind '{s}'.", .{kind});
                }
                var duplicate = false;
                for (list.items) |existing| {
                    if (std.mem.eql(u8, existing, kind)) duplicate = true;
                }
                if (!duplicate) list.append(a, kind) catch return fail(error_out, a, "Out of memory.", .{});
            }
        }
        if (list.items.len == 0) return fail(error_out, a, "No namespace kinds were selected.", .{});
        kinds = list.items;
    }

    // Joining a user namespace drops capabilities in the initial user
    // namespace, so apply it last after the other namespaces are joined.
    var ordered: std.ArrayListUnmanaged([]const u8) = .{};
    var has_user = false;
    var has_pid = false;
    for (kinds) |kind| {
        if (std.mem.eql(u8, kind, "user")) {
            has_user = true;
            continue;
        }
        if (std.mem.eql(u8, kind, "pid")) has_pid = true;
        ordered.append(a, kind) catch return fail(error_out, a, "Out of memory.", .{});
    }
    if (has_user) ordered.append(a, "user") catch return fail(error_out, a, "Out of memory.", .{});

    const ns_leaf = std.fmt.allocPrint(a, "{d}/ns", .{pid}) catch return fail(error_out, a, "Out of memory.", .{});
    const ns_dir = roots.procPath(a, ns_leaf) catch return fail(error_out, a, "Cannot resolve the namespace directory for PID {d}.", .{pid});

    var targets: std.ArrayListUnmanaged(Target) = .{};
    for (ordered.items) |kind| {
        const path = fs.join(a, &.{ ns_dir, kind }) catch return fail(error_out, a, "Out of memory.", .{});
        const fd = std.posix.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch |err| {
            return fail(error_out, a, "Cannot open namespace '{s}' of PID {d}: {s}.", .{ kind, pid, @errorName(err) });
        };
        targets.append(a, .{ .kind = kind, .fd = fd }) catch {
            std.posix.close(fd);
            return fail(error_out, a, "Out of memory.", .{});
        };
    }
    defer for (targets.items) |target| std.posix.close(target.fd);

    const cmd0 = a.dupeZ(u8, command[0]) catch return fail(error_out, a, "Out of memory.", .{});
    const argv_list = a.alloc(?[*:0]const u8, command.len + 1) catch return fail(error_out, a, "Out of memory.", .{});
    for (command, 0..) |arg, i| {
        const z = a.dupeZ(u8, arg) catch return fail(error_out, a, "Out of memory.", .{});
        argv_list[i] = z.ptr;
    }
    argv_list[command.len] = null;
    const env_list = a.alloc(?[*:0]const u8, std.os.environ.len + 1) catch return fail(error_out, a, "Out of memory.", .{});
    for (std.os.environ, 0..) |entry, i| env_list[i] = entry;
    env_list[std.os.environ.len] = null;

    const out_pipe = std.posix.pipe() catch |err| return fail(error_out, a, "Cannot create an output pipe: {s}.", .{@errorName(err)});
    const err_pipe = std.posix.pipe() catch |err| {
        std.posix.close(out_pipe[0]);
        std.posix.close(out_pipe[1]);
        return fail(error_out, a, "Cannot create an error pipe: {s}.", .{@errorName(err)});
    };

    const child = std.posix.fork() catch |err| {
        std.posix.close(out_pipe[0]);
        std.posix.close(out_pipe[1]);
        std.posix.close(err_pipe[0]);
        std.posix.close(err_pipe[1]);
        return fail(error_out, a, "Cannot fork: {s}.", .{@errorName(err)});
    };

    if (child == 0) {
        // Child: redirect standard streams, join the namespaces, then exec.
        std.posix.close(out_pipe[0]);
        std.posix.close(err_pipe[0]);
        std.posix.dup2(out_pipe[1], 1) catch writeChildError("cannot redirect stdout\n", .{});
        std.posix.dup2(err_pipe[1], 2) catch writeChildError("cannot redirect stderr\n", .{});
        if (out_pipe[1] > 2) std.posix.close(out_pipe[1]);
        if (err_pipe[1] > 2) std.posix.close(err_pipe[1]);
        if (std.posix.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0)) |null_fd| {
            std.posix.dup2(null_fd, 0) catch {};
            if (null_fd > 2) std.posix.close(null_fd);
        } else |_| {}

        for (targets.items) |target| {
            const rc = std.os.linux.syscall2(.setns, @as(usize, @intCast(target.fd)), 0);
            const errno = std.os.linux.E.init(rc);
            if (errno != .SUCCESS) {
                writeChildError("cannot join {s} namespace: {s}\n", .{ target.kind, @tagName(errno) });
            }
        }

        if (has_pid) {
            // Entering a PID namespace only affects children created afterward.
            const inner = std.posix.fork() catch writeChildError("cannot fork into the PID namespace\n", .{});
            if (inner != 0) {
                const waited = std.posix.waitpid(inner, 0);
                std.posix.exit(exitCodeFromStatus(waited.status));
            }
        }

        for (targets.items) |target| std.posix.close(target.fd);
        var fd: std.posix.fd_t = 3;
        while (fd < 1024) : (fd += 1) std.posix.close(fd);

        const empty = std.posix.empty_sigset;
        std.posix.sigprocmask(std.posix.SIG.SETMASK, &empty, null);

        const argv_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(argv_list.ptr);
        const env_ptr: [*:null]const ?[*:0]const u8 = @ptrCast(env_list.ptr);
        const exec_err = std.posix.execvpeZ(cmd0.ptr, argv_ptr, env_ptr);
        writeChildError("cannot execute {s}: {s}\n", .{ command[0], @errorName(exec_err) });
    }

    // Parent: close the write ends and drain both pipes while the child runs.
    std.posix.close(out_pipe[1]);
    std.posix.close(err_pipe[1]);

    var out_buf: std.ArrayListUnmanaged(u8) = .{};
    var err_buf: std.ArrayListUnmanaged(u8) = .{};
    var fds = [_]std.posix.pollfd{
        .{ .fd = out_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = err_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
    };
    var open_count: usize = 2;
    while (open_count > 0) {
        _ = std.posix.poll(&fds, 1000) catch break;
        for (&fds, 0..) |*pfd, i| {
            if (pfd.fd < 0) continue;
            if (pfd.revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) == 0) continue;
            var buf: [4096]u8 = undefined;
            const n = std.posix.read(pfd.fd, &buf) catch 0;
            if (n == 0) {
                std.posix.close(pfd.fd);
                pfd.fd = -1;
                open_count -= 1;
                continue;
            }
            const dest = if (i == 0) &out_buf else &err_buf;
            if (dest.items.len < max_output) {
                const take = @min(n, max_output - dest.items.len);
                dest.appendSlice(a, buf[0..take]) catch {};
            }
        }
    }

    const waited = std.posix.waitpid(child, 0);
    return .{
        .exit_code = exitCodeFromStatus(waited.status),
        .stdout = out_buf.items,
        .stderr = err_buf.items,
    };
}
