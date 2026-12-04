const Logger = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const Message = @import("Message.zig");
const constants = @import("constants.zig");
const Facility = constants.Facility;
const Priority = constants.Priority;

const JOURNAL_SOCKET: [:0]const u8 = "/run/systemd/journal/socket";

identifier: ?[]const u8,
facility: ?Facility,
socket: std.os.linux.socket_t,
path: std.os.linux.sockaddr.un = undefined,

pub fn init(identifier: ?[]const u8, facility: ?Facility) error{Failed}!Logger {
    return initPath(identifier, facility, JOURNAL_SOCKET) catch |e| switch (e) {
        // The well known socket path is a compile time constant that fits.
        error.PathTooLong => unreachable,
        error.Failed => error.Failed,
    };
}

/// Open a logger onto a journal socket other than the system one. Local patch:
/// systemd-kerneld redirects `/run` for tests and containers, so the path has
/// to be injectable.
pub fn initPath(identifier: ?[]const u8, facility: ?Facility, path: []const u8) error{ Failed, PathTooLong }!Logger {
    var logger: Logger = .{
        .identifier = identifier,
        .facility = facility,
        .socket = undefined,
    };

    // One byte is spent on the terminator, so the path itself has to be
    // strictly shorter than the field.
    if (path.len >= logger.path.path.len) return error.PathTooLong;

    logger.socket = socket: {
        const rc = std.os.linux.socket(
            std.os.linux.AF.UNIX,
            std.os.linux.SOCK.DGRAM | std.os.linux.SOCK.CLOEXEC,
            0,
        );
        switch (std.os.linux.E.init(rc)) {
            .SUCCESS => break :socket @intCast(rc),
            else => return error.Failed,
        }
    };
    errdefer _ = std.os.linux.close(logger.socket);

    logger.path.family = std.os.linux.AF.UNIX;
    @memcpy(logger.path.path[0..path.len], path);
    logger.path.path[path.len] = 0;

    return logger;
}

pub fn deinit(self: *const Logger) void {
    _ = std.os.linux.close(self.socket);
}

pub fn message(self: *const Logger, priority: Priority) !Message {
    const msg: Message = try .init(self);
    errdefer msg.cancel();

    if (self.identifier) |i| try msg.addIdentifier(i);
    if (self.facility) |f| try msg.addFacility(f);
    try msg.addKV("PRIORITY", priority);

    return msg;
}

fn _msg(self: *const Logger, priority: Priority, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;

    const data: []const u8 = data: {
        if (@hasDecl(std, "Io")) {
            var writer = std.Io.Writer.fixed(&buf);
            writer.print(fmt, args) catch {
                break :data std.fmt.comptimePrint("formatted message exceeded {d} bytes", .{buf.len});
            };
            break :data writer.buffered();
        } else {
            var fbs = std.io.fixedBufferStream(&buf);
            fbs.writer().print(fmt, args) catch {
                break :data std.fmt.comptimePrint("formatted message exceeded {d} bytes", .{buf.len});
            };
            break :data fbs.getWritten();
        }
    };

    const msg = try self.message(priority);
    errdefer msg.cancel();
    try msg.addKV("MESSAGE", data);
    try msg.send();
}

pub fn err(self: *const Logger, comptime fmt: []const u8, args: anytype) void {
    self._msg(.ERROR, fmt, args) catch {};
}

pub fn warn(self: *const Logger, comptime fmt: []const u8, args: anytype) void {
    self._msg(.WARNING, fmt, args) catch {};
}

pub fn info(self: *const Logger, comptime fmt: []const u8, args: anytype) void {
    self._msg(.INFO, fmt, args) catch {};
}

pub fn debug(self: *const Logger, comptime fmt: []const u8, args: anytype) void {
    self._msg(.DEBUG, fmt, args) catch {};
}
