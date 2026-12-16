const std = @import("std");
const varlink = @import("varlink");
const iface = @import("kernelInterface");

pub const Allocator = std.mem.Allocator;

pub const Error = error{
    DaemonUnavailable,
    AccessDenied,
    ConnectionClosed,
    InvalidResponse,
    RemoteError,
    ResponseTooLarge,
};

const max_message = 8 * 1024 * 1024;

fn isEmptyStruct(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .@"struct") return false;
    return info.@"struct".fields.len == 0;
}

/// Minimal blocking varlink client. The wire framing (NUL terminated JSON
/// messages) is handled here; the type conversion is delegated to
/// zig-varlink's generated bindings.
pub const Client = struct {
    stream: std.net.Stream,
    buffer: std.ArrayListUnmanaged(u8) = .{},
    last_error: []const u8 = "The daemon returned an error.",
    last_error_owned: []const u8 = "",

    /// Connect to the daemon. `errno_out`, when provided, receives the raw
    /// errno of the failure so callers can report it alongside strerror.
    pub fn connect(path: []const u8, errno_out: ?*std.os.linux.E) !Client {
        if (errno_out) |out| out.* = .SUCCESS;

        const socket_rc = std.os.linux.socket(
            std.posix.AF.UNIX,
            std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC,
            0,
        );
        const socket_errno = std.os.linux.E.init(socket_rc);
        if (socket_errno != .SUCCESS) {
            if (errno_out) |out| out.* = socket_errno;
            return error.DaemonUnavailable;
        }
        const fd: std.posix.socket_t = @intCast(socket_rc);

        const address = std.net.Address.initUnix(path) catch {
            std.posix.close(fd);
            if (errno_out) |out| out.* = .NAMETOOLONG;
            return error.DaemonUnavailable;
        };
        const connect_rc = std.os.linux.connect(fd, &address.any, address.getOsSockLen());
        const connect_errno = std.os.linux.E.init(connect_rc);
        if (connect_errno != .SUCCESS) {
            std.posix.close(fd);
            if (errno_out) |out| out.* = connect_errno;
            return if (connect_errno == .ACCES) error.AccessDenied else error.DaemonUnavailable;
        }
        return .{ .stream = .{ .handle = fd } };
    }

    pub fn deinit(self: *Client, allocator: Allocator) void {
        self.stream.close();
        self.buffer.deinit(std.heap.page_allocator);
        _ = allocator;
    }

    fn send(self: *Client, a: Allocator, method: []const u8, params: anytype, more: bool) !void {
        const params_json = if (comptime isEmptyStruct(@TypeOf(params)))
            "{}"
        else
            std.json.stringifyAlloc(a, params, .{}) catch return error.InvalidResponse;
        const msg = std.fmt.allocPrint(a, "{{\"method\":\"{s}\",\"parameters\":{s}{s}}}\x00", .{
            method,
            params_json,
            if (more) ",\"more\":true" else "",
        }) catch return error.InvalidResponse;
        self.stream.writeAll(msg) catch return error.ConnectionClosed;
    }

    fn fill(self: *Client) !void {
        var chunk: [16 * 1024]u8 = undefined;
        while (std.mem.indexOfScalar(u8, self.buffer.items, 0) == null) {
            const n = self.stream.read(&chunk) catch return error.ConnectionClosed;
            if (n == 0) return error.ConnectionClosed;
            self.buffer.appendSlice(std.heap.page_allocator, chunk[0..n]) catch return error.ResponseTooLarge;
            if (self.buffer.items.len > max_message) return error.ResponseTooLarge;
        }
    }

    /// Read one complete message, returning a copy allocated with `a`.
    pub fn readMessage(self: *Client, a: Allocator) ![]const u8 {
        try self.fill();
        const idx = std.mem.indexOfScalar(u8, self.buffer.items, 0) orelse return error.ConnectionClosed;
        const message = a.dupe(u8, self.buffer.items[0..idx]) catch return error.InvalidResponse;
        const remaining = self.buffer.items.len - (idx + 1);
        std.mem.copyForwards(u8, self.buffer.items[0..remaining], self.buffer.items[idx + 1 ..]);
        self.buffer.shrinkRetainingCapacity(remaining);
        return message;
    }

    fn decode(comptime R: type, a: Allocator, raw: []const u8) !R {
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return error.InvalidResponse;
        const map = switch (parsed.value) {
            .object => |object| object,
            else => return error.InvalidResponse,
        };
        const params = map.get("parameters") orelse return error.InvalidResponse;
        var invalid: ?[]const u8 = null;
        return varlink.json.toStruct(R, a, params, &invalid) catch return error.InvalidResponse;
    }

    fn remoteError(self: *Client, a: Allocator, raw: []const u8) []const u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return self.last_error;
        if (parsed.value != .object) return self.last_error;
        const params = parsed.value.object.get("parameters") orelse return self.last_error;
        if (params != .object) return self.last_error;
        if (params.object.get("reason")) |value| {
            if (value == .string) return value.string;
        }
        if (parsed.value.object.get("error")) |value| {
            if (value == .string) return value.string;
        }
        return self.last_error;
    }

    /// Send a request and return the raw JSON response message.
    pub fn callRaw(self: *Client, a: Allocator, method: []const u8, params: anytype, more: bool) ![]const u8 {
        try self.send(a, method, params, more);
        const raw = try self.readMessage(a);
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return error.InvalidResponse;
        if (parsed.value == .object and parsed.value.object.get("error") != null) {
            return error.RemoteError;
        }
        return raw;
    }

    /// Send a request and decode the typed response.
    pub fn call(self: *Client, a: Allocator, comptime R: type, method: []const u8, params: anytype) !R {
        try self.send(a, method, params, false);
        const raw = try self.readMessage(a);
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return error.InvalidResponse;
        if (parsed.value == .object and parsed.value.object.get("error") != null) {
            self.last_error_owned = self.remoteError(a, raw);
            return error.RemoteError;
        }
        return decode(R, a, raw);
    }

    pub fn errorMessage(self: *Client) []const u8 {
        return if (self.last_error_owned.len > 0) self.last_error_owned else self.last_error;
    }

    // Convenience wrappers for the service methods.

    pub const api = struct {
        pub fn getState(c: *Client, a: Allocator) !iface.GetState.ReturnType {
            return c.call(a, iface.GetState.ReturnType, "org.systemd.kerneld.GetState", .{});
        }
        pub fn getRunning(c: *Client, a: Allocator) !iface.GetRunning.ReturnType {
            return c.call(a, iface.GetRunning.ReturnType, "org.systemd.kerneld.GetRunning", .{});
        }
        pub fn getBootTarget(c: *Client, a: Allocator) !iface.GetBootTarget.ReturnType {
            return c.call(a, iface.GetBootTarget.ReturnType, "org.systemd.kerneld.GetBootTarget", .{});
        }
        pub fn getInstalled(c: *Client, a: Allocator) !iface.GetInstalled.ReturnType {
            return c.call(a, iface.GetInstalled.ReturnType, "org.systemd.kerneld.GetInstalled", .{});
        }
        pub fn getRebootRequired(c: *Client, a: Allocator) !iface.GetRebootRequired.ReturnType {
            return c.call(a, iface.GetRebootRequired.ReturnType, "org.systemd.kerneld.GetRebootRequired", .{});
        }
        pub fn getHealth(c: *Client, a: Allocator) !iface.GetHealth.ReturnType {
            return c.call(a, iface.GetHealth.ReturnType, "org.systemd.kerneld.GetHealth", .{});
        }
        pub fn getCapabilities(c: *Client, a: Allocator) !iface.GetCapabilities.ReturnType {
            return c.call(a, iface.GetCapabilities.ReturnType, "org.systemd.kerneld.GetCapabilities", .{});
        }
        pub fn getSecurity(c: *Client, a: Allocator) !iface.GetSecurity.ReturnType {
            return c.call(a, iface.GetSecurity.ReturnType, "org.systemd.kerneld.GetSecurity", .{});
        }
        pub fn getHistory(c: *Client, a: Allocator, limit: ?i64) !iface.GetHistory.ReturnType {
            return c.call(a, iface.GetHistory.ReturnType, "org.systemd.kerneld.GetHistory", .{ .limit = limit });
        }
        pub fn getBootHistory(c: *Client, a: Allocator) !iface.GetBootHistory.ReturnType {
            return c.call(a, iface.GetBootHistory.ReturnType, "org.systemd.kerneld.GetBootHistory", .{});
        }
        pub fn notifyUsers(c: *Client, a: Allocator, users: []const []const u8, message: ?[]const u8) !iface.NotifyUsers.ReturnType {
            return c.call(a, iface.NotifyUsers.ReturnType, "org.systemd.kerneld.NotifyUsers", .{
                .users = users,
                .message = message,
            });
        }
        pub fn listModules(c: *Client, a: Allocator) !iface.ListModules.ReturnType {
            return c.call(a, iface.ListModules.ReturnType, "org.systemd.kerneld.ListModules", .{});
        }
        pub fn listParams(c: *Client, a: Allocator) !iface.ListParams.ReturnType {
            return c.call(a, iface.ListParams.ReturnType, "org.systemd.kerneld.ListParams", .{});
        }
        pub fn getKexec(c: *Client, a: Allocator) !iface.GetKexec.ReturnType {
            return c.call(a, iface.GetKexec.ReturnType, "org.systemd.kerneld.GetKexec", .{});
        }
        pub fn listNamespaces(c: *Client, a: Allocator) !iface.ListNamespaces.ReturnType {
            return c.call(a, iface.ListNamespaces.ReturnType, "org.systemd.kerneld.ListNamespaces", .{});
        }
        pub fn joinNamespaces(c: *Client, a: Allocator, pid: i64, kinds: []const []const u8, command: []const []const u8) !iface.JoinNamespaces.ReturnType {
            return c.call(a, iface.JoinNamespaces.ReturnType, "org.systemd.kerneld.JoinNamespaces", .{
                .pid = pid,
                .kinds = kinds,
                .command = command,
            });
        }
        pub fn ping(c: *Client, a: Allocator) !iface.Ping.ReturnType {
            return c.call(a, iface.Ping.ReturnType, "org.systemd.kerneld.Ping", .{});
        }
    };

    pub fn beginMonitor(self: *Client, a: Allocator) !void {
        try self.send(a, "org.systemd.kerneld.Monitor", .{}, true);
    }

    pub fn nextEvent(self: *Client, a: Allocator) !iface.Event {
        const raw = try self.readMessage(a);
        const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return error.InvalidResponse;
        if (parsed.value == .object and parsed.value.object.get("error") != null) {
            self.last_error_owned = self.remoteError(a, raw);
            return error.RemoteError;
        }
        const response = try decode(iface.Monitor.ReturnType, a, raw);
        return response.event;
    }
};
