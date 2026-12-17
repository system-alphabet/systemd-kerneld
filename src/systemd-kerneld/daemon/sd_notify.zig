const std = @import("std");

/// Send a datagram to $NOTIFY_SOCKET. Supports both filesystem and abstract
/// socket names (the abstract namespace path begins with '@' in the variable).
pub fn send(message: []const u8) void {
    const path = std.posix.getenv("NOTIFY_SOCKET") orelse return;
    if (path.len == 0) return;

    var addr = std.posix.sockaddr.un{
        .family = std.posix.AF.UNIX,
        .path = undefined,
    };
    @memset(&addr.path, 0);
    if (path.len >= addr.path.len) return;
    if (path[0] == '@') {
        @memcpy(addr.path[1..path.len], path[1..]);
    } else {
        @memcpy(addr.path[0..path.len], path);
    }

    const fd = std.posix.socket(std.posix.AF.UNIX, std.posix.SOCK.DGRAM | std.posix.SOCK.CLOEXEC, 0) catch return;
    defer std.posix.close(fd);
    _ = std.posix.sendto(fd, message, 0, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.un)) catch {};
}

pub fn ready(status_text: []const u8) void {
    var buf: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "READY=1\nSTATUS={s}", .{status_text}) catch {
        send("READY=1");
        return;
    };
    send(message);
}

pub fn reloading() void {
    send("RELOADING=1");
}

pub fn watchdog() void {
    send("WATCHDOG=1");
}

pub fn status(text: []const u8) void {
    var buf: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "STATUS={s}", .{text}) catch return;
    send(message);
}

pub fn stopping() void {
    send("STOPPING=1");
}
