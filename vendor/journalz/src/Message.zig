const Message = @This();

const std = @import("std");
const assert = std.debug.assert;

const ControlMessage = @import("cmsghdr.zig").ControlMessage;
const Logger = @import("Logger.zig");
const constants = @import("constants.zig");
const Facility = constants.Facility;
const Priority = constants.Priority;

const F_ADD_SEALS = 1033;

const F_SEAL_SEAL = 0x0001;
const F_SEAL_SHRINK = 0x0002;
const F_SEAL_GROW = 0x0004;
const F_SEAL_WRITE = 0x0008;
const F_SEAL_FUTURE_WRITE = 0x0010;
const F_SEAL_EXEC = 0x0020;

const SCM_RIGHTS = 1;

const MFD_NOEXEC_SEAL = 0x0008;

pub const WriteError = error{ ShortWrite, WriteFailed };

logger: *const Logger,
memfd: std.os.linux.fd_t,

pub fn init(logger: *const Logger) error{Failed}!Message {
    const memfd: std.os.linux.fd_t = memfd: {
        const rc = std.os.linux.memfd_create(
            "journalz",
            std.os.linux.MFD.CLOEXEC | std.os.linux.MFD.ALLOW_SEALING | MFD_NOEXEC_SEAL,
        );
        switch (std.os.linux.E.init(rc)) {
            .SUCCESS => break :memfd @intCast(rc),
            else => return error.Failed,
        }
    };

    return .{
        .logger = logger,
        .memfd = memfd,
    };
}

/// Write the raw bytes from value to the message. Integers will be converted
/// to little-endian before writing.
fn writeBytes(self: *const Message, value: anytype) WriteError!void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);

    // small scratch buffer if needed for conversions
    var buf: [256]u8 = undefined;

    const data: []const u8 = data: {
        switch (info) {
            .array => |a| {
                if (a.child == u8) break :data &value;
                @compileError("array" ++ @typeName(T) ++ " is not supported");
            },
            .pointer => |p| {
                if (p.size == .slice and p.child == u8) break :data value;
                if (p.size == .one) {
                    switch (@typeInfo(p.child)) {
                        .array => |a| {
                            if (a.child == u8) break :data value;
                            @compileError(@typeName(T) ++ " is not supported");
                        },
                        else => @compileError(@typeName(T) ++ " is not supported"),
                    }
                    break :data value;
                }
                @compileError("pointer " ++ @tagName(p.size) ++ " " ++ @typeName(T) ++ " is not supported");
            },
            .int => |i| {
                if (@mod(i.bits, 8) != 0) @compileError("integers must be multiples of 8 bits");

                const le = std.mem.nativeToLittle(T, value);
                const bytes = std.mem.asBytes(&le);
                @memcpy(buf[0..bytes.len], bytes);
                break :data buf[0..bytes.len];
            },
            else => @compileError(@typeName(T) ++ " is not supported"),
        }
    };

    const rc = std.os.linux.write(self.memfd, data.ptr, data.len);
    switch (std.os.linux.E.init(rc)) {
        .SUCCESS => {
            if (rc != data.len) return error.ShortWrite;
        },
        else => return error.WriteFailed,
    }
}

/// Add a key-value pair to the message.
pub fn addKV(self: *const Message, key: []const u8, value: anytype) WriteError!void {
    const T = @TypeOf(value);
    const info = @typeInfo(T);

    for (key) |c| {
        assert(c != '\n');
        assert(c != '=');
        assert(c != 0);
    }

    var buf: [256]u8 = undefined;

    try self.writeBytes(key);
    try self.writeBytes("\n");

    const data: []const u8 = data: {
        switch (info) {
            .array => |a| {
                if (a.child == u8) break :data &value;
                @compileError("array" ++ @typeName(T) ++ " is not supported");
            },
            .pointer => |p| {
                if (p.size == .slice and p.child == u8) break :data value;
                if (p.size == .one) {
                    switch (@typeInfo(p.child)) {
                        .array => |a| {
                            if (a.child == u8) break :data value;
                            @compileError(@typeName(T) ++ " is not supported");
                        },
                        else => @compileError(@typeName(T) ++ " is not supported"),
                    }
                    break :data value;
                }
                @compileError("pointer " ++ @tagName(p.size) ++ " " ++ @typeName(T) ++ " is not supported");
            },
            .int => {
                if (@hasDecl(std, "Io")) {
                    var writer = std.Io.Writer.fixed(&buf);
                    writer.print("{d}", .{value}) catch return error.WriteFailed;
                    break :data writer.buffered();
                } else {
                    var fbs = std.io.fixedBufferStream(&buf);
                    fbs.writer().print("{d}", .{value}) catch return error.WriteFailed;
                    break :data fbs.getWritten();
                }
            },
            .@"enum" => {
                if (@hasDecl(std, "Io")) {
                    var writer = std.Io.Writer.fixed(&buf);
                    writer.print("{t}", .{value}) catch return error.WriteFailed;
                    break :data writer.buffered();
                } else {
                    var fbs = std.io.fixedBufferStream(&buf);
                    fbs.writer().print("{s}", .{@tagName(value)}) catch return error.WriteFailed;
                    break :data fbs.getWritten();
                }
            },
            else => @compileError(@typeName(T) ++ " is not supported"),
        }
    };

    try self.writeBytes(data.len);
    try self.writeBytes(data);

    try self.writeBytes("\n");
}

pub fn addIdentifier(self: *const Message, value: []const u8) WriteError!void {
    try self.addKV("SYSLOG_IDENTIFIER", value);
}

pub fn addFacility(self: *const Message, value: Facility) WriteError!void {
    try self.addKV("SYSLOG_FACILITY", @intFromEnum(value));
}

pub fn addPriority(self: *const Message, value: Priority) WriteError!void {
    try self.addKV("PRIORITY", @intFromEnum(value));
}

pub fn addSrc(self: *const Message, loc: std.builtin.SourceLocation) WriteError!void {
    try self.addKV("CODE_MODULE", loc.module);
    try self.addKV("CODE_FILE", loc.file);
    try self.addKV("CODE_FUNC", loc.fn_name);
    try self.addKV("CODE_LINE", loc.line);
    try self.addKV("CODE_COLUMN", loc.column);
}

pub fn send(self: *const Message) WriteError!void {
    {
        const rc = std.os.linux.fcntl(
            self.memfd,
            F_ADD_SEALS,
            F_SEAL_SEAL | F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_WRITE | F_SEAL_EXEC,
        );
        switch (std.os.linux.E.init(rc)) {
            .SUCCESS => {},
            else => return error.WriteFailed,
        }
    }

    var control: ControlMessage(std.os.linux.fd_t) = .init(
        std.os.linux.SOL.SOCKET,
        SCM_RIGHTS,
        self.memfd,
    );

    var msghdr = std.os.linux.msghdr_const{
        .name = @ptrCast(&self.logger.path),
        .namelen = @sizeOf(@TypeOf(self.logger.path)),
        .iov = undefined,
        .iovlen = 0,
        .control = &control,
        .controllen = control.size(),
        .flags = 0,
    };

    {
        const rc = std.os.linux.sendmsg(
            self.logger.socket,
            &msghdr,
            0,
        );

        switch (std.os.linux.E.init(rc)) {
            .SUCCESS => {},
            else => return error.WriteFailed,
        }
    }

    errdefer comptime unreachable;

    _ = std.os.linux.close(self.memfd);
}

pub fn cancel(self: Message) void {
    _ = std.os.linux.close(self.memfd);
}
