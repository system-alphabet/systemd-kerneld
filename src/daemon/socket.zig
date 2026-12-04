const std = @import("std");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const Listener = struct {
    fd: std.posix.socket_t,
    path: []const u8,
    created: bool,
};

pub const default_root_socket = "/run/systemd/io.systemd.Kernel";
pub const compat_socket = "/run/systemd-kerneld/io.systemd.Kernel";
pub const registry_socket = "/run/varlink/registry/io.systemd.Kernel";

fn socketActivatedFd() ?std.posix.socket_t {
    const fds_text = std.posix.getenv("LISTEN_FDS") orelse return null;
    const pid_text = std.posix.getenv("LISTEN_PID") orelse return null;
    const fds = std.fmt.parseInt(u32, fds_text, 10) catch return null;
    const pid = std.fmt.parseInt(i32, pid_text, 10) catch return null;
    if (fds == 0) return null;
    if (pid != std.os.linux.getpid()) return null;
    return 3;
}

fn socketPathForUser(a: Allocator) ![]const u8 {
    if (std.posix.getenv("XDG_RUNTIME_DIR")) |dir| {
        return fs.join(a, &.{ dir, "systemd-kerneld", "io.systemd.Kernel" });
    }
    const uid = std.os.linux.getuid();
    return std.fmt.allocPrint(a, "/tmp/systemd-kerneld-{d}/io.systemd.Kernel", .{uid});
}

pub fn resolvePath(a: Allocator, override: ?[]const u8) ![]const u8 {
    if (override) |path| return a.dupe(u8, path);
    if (std.posix.getenv("KERNELD_SOCKET")) |path| return a.dupe(u8, path);
    if (std.os.linux.getuid() == 0) return a.dupe(u8, default_root_socket);
    return socketPathForUser(a);
}

fn makeSymlink(a: Allocator, target: []const u8, link_path: []const u8) void {
    const parent = std.fs.path.dirname(link_path) orelse return;
    fs.ensureDir(parent) catch return;
    std.fs.cwd().deleteFile(link_path) catch {};
    std.fs.cwd().symLink(target, link_path, .{}) catch |err| {
        std.log.debug("Could not create symlink {s}: {s}.", .{ link_path, @errorName(err) });
    };
    _ = a;
}

/// Bind the daemon socket. Returns an inherited socket descriptor when systemd
/// passes one through LISTEN_FDS.
pub fn listen(a: Allocator, override: ?[]const u8) !Listener {
    if (socketActivatedFd()) |fd| {
        const path = try resolvePath(a, override);
        return .{ .fd = fd, .path = path, .created = false };
    }

    const path = try resolvePath(a, override);
    if (std.fs.path.dirname(path)) |parent| {
        try fs.ensureDir(parent);
        const mode: u32 = if (std.os.linux.getuid() == 0) 0o755 else 0o700;
        if (a.dupeZ(u8, parent)) |parent_z| {
            _ = std.os.linux.chmod(parent_z.ptr, mode);
        } else |_| {}
    }

    if (fs.exists(path)) {
        if (std.net.connectUnixSocket(path)) |stream| {
            stream.close();
            return error.AddressInUse;
        } else |_| {
            std.fs.cwd().deleteFile(path) catch {};
        }
    }

    const fd = try std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    errdefer std.posix.close(fd);
    const address = try std.net.Address.initUnix(path);
    try std.posix.bind(fd, &address.any, address.getOsSockLen());
    // fchmod() on a bound AF_UNIX socket is silently ignored on some
    // filesystems, so adjust the mode by path instead. Only the daemon's own
    // user may connect; kernelctl re-runs itself through pkexec when it hits
    // EACCES.
    const mode: u32 = 0o600;
    if (a.dupeZ(u8, path)) |path_z| {
        defer a.free(path_z);
        _ = std.os.linux.chmod(path_z.ptr, mode);
    } else |_| {}
    try std.posix.listen(fd, 128);

    if (std.os.linux.getuid() == 0) {
        makeSymlink(a, path, compat_socket);
        makeSymlink(a, path, registry_socket);
    }

    return .{ .fd = fd, .path = path, .created = true };
}

pub fn cleanup(listener: Listener) void {
    std.posix.close(listener.fd);
    if (listener.created) {
        std.fs.cwd().deleteFile(listener.path) catch {};
    }
}
