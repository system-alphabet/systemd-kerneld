const std = @import("std");
const varlink = @import("varlink");
const iface = @import("kernelInterface");
const Snapshot = @import("../daemon/snapshot.zig").Snapshot;
const snapshot_mod = @import("../daemon/snapshot.zig");
const history = @import("../persist/history.zig");

pub const Allocator = std.mem.Allocator;

/// Identity of an accepted varlink peer, used for polkit authorization.
pub const Peer = struct {
    uid: u32 = 0,
    pid: i32 = 0,
};

/// Whether a peer may talk to the daemon at all. A system daemon only accepts
/// root; a user daemon accepts its owner (root may always connect).
pub fn peerAllowed(peer: ?Peer) bool {
    const p = peer orelse return false;
    const self_uid = std.os.linux.geteuid();
    if (p.uid == self_uid) return true;
    if (self_uid != 0 and p.uid == 0) return true;
    return false;
}

/// Read `SO_PEERCRED` from an accepted AF_UNIX connection.
pub fn peerCredentials(fd: std.posix.socket_t) ?Peer {
    const Cred = extern struct {
        pid: i32,
        uid: u32,
        gid: u32,
    };
    var cred: Cred = undefined;
    var len: std.os.linux.socklen_t = @sizeOf(Cred);
    // std.posix.getsockopt() leaves the length uninitialized in this Zig
    // release, which makes the kernel reject the call, so use the syscall.
    const rc = std.os.linux.getsockopt(
        fd,
        std.posix.SOL.SOCKET,
        std.posix.SO.PEERCRED,
        @ptrCast(&cred),
        &len,
    );
    if (std.os.linux.E.init(rc) != .SUCCESS) return null;
    return .{ .uid = cred.uid, .pid = cred.pid };
}

const Buffered = std.io.BufferedWriter(16384, std.net.Stream.Writer);
pub const OutWriter = varlink.json.TrailingZeroWriter(Buffered.Writer);

/// Callback into the daemon for the only mutating method.
pub const Hooks = struct {
    context: *anyopaque,
    notify_users: *const fn (context: *anyopaque, users: []const []const u8, message: ?[]const u8, error_out: *[]const u8) anyerror!i64,
    join_namespaces: *const fn (
        context: *anyopaque,
        a: Allocator,
        pid: i64,
        kinds: []const []const u8,
        command: []const []const u8,
        stdout_out: *[]const u8,
        stderr_out: *[]const u8,
        error_out: *[]const u8,
    ) anyerror!i64,
};

pub const ServiceContext = struct {
    pub const vendor = "systemd-kerneld";
    pub const product = "Kernel State and Lifecycle";
    pub const version = "0.1.0";
    pub const url = "https://github.com/systemd/systemd-kerneld";

    @"org.systemd.kerneld": Interface,
};

const status_only_errors = [_]struct { field: []const u8, reason: []const u8 }{
    .{ .field = "running.signature_status", .reason = "not_supported" },
    .{ .field = "boot_target", .reason = "bootloader_unrecognized" },
    .{ .field = "initramfs", .reason = "data_absent" },
    .{ .field = "microcode.loaded", .reason = "capability_absent" },
    .{ .field = "capabilities.livepatch", .reason = "capability_absent" },
    .{ .field = "capabilities.modules.vermagic", .reason = "capability_absent" },
};

/// These detection notes reflect the environment rather than the command's
/// subject, so only `status` (GetState) reports them.
fn nonStatusErrors(a: Allocator, items: []const iface.DetectionError) ![]const iface.DetectionError {
    var out: std.ArrayListUnmanaged(iface.DetectionError) = .{};
    for (items) |item| {
        var status_only = false;
        for (status_only_errors) |entry| {
            if (std.mem.eql(u8, item.field, entry.field) and std.mem.eql(u8, item.reason, entry.reason)) {
                status_only = true;
                break;
            }
        }
        if (!status_only) try out.append(a, item);
    }
    return out.items;
}

const Interface = struct {
    pub const interface = iface;
    pub const Service = @This();
    server: *Server,

    pub fn handleGetState(context: *@This(), parameters: iface.GetState.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        try request_context.serializeResponse(.{
            .state = snapshot.state,
            .errors = snapshot.errors,
        });
    }

    pub fn handleGetRunning(context: *@This(), parameters: iface.GetRunning.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        try request_context.serializeResponse(.{
            .running = snapshot.state.running,
            .errors = try nonStatusErrors(request_context.allocator, snapshot.errors),
        });
    }

    pub fn handleGetBootTarget(context: *@This(), parameters: iface.GetBootTarget.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        try request_context.serializeResponse(.{
            .boot_target = snapshot.state.boot_target,
            .source = snapshot.boot_source,
        });
    }

    pub fn handleGetInstalled(context: *@This(), parameters: iface.GetInstalled.Parameters, request_context: anytype) !void {
        _ = parameters;
        try request_context.serializeResponse(.{ .installed = context.server.snapshot.state.installed });
    }

    pub fn handleGetRebootRequired(context: *@This(), parameters: iface.GetRebootRequired.Parameters, request_context: anytype) !void {
        _ = parameters;
        try request_context.serializeResponse(.{ .reboot = context.server.snapshot.state.reboot });
    }

    pub fn handleGetHealth(context: *@This(), parameters: iface.GetHealth.Parameters, request_context: anytype) !void {
        _ = parameters;
        try request_context.serializeResponse(.{ .health = context.server.snapshot.state.health });
    }

    pub fn handleGetCapabilities(context: *@This(), parameters: iface.GetCapabilities.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        const map = snapshot_mod.capabilityMap(request_context.allocator, snapshot) catch |err| return err;
        try request_context.serializeResponse(.{
            .capabilities = map,
            .errors = try nonStatusErrors(request_context.allocator, snapshot.errors),
        });
    }

    pub fn handleGetSecurity(context: *@This(), parameters: iface.GetSecurity.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        const map = snapshot_mod.securityMap(request_context.allocator, snapshot) catch |err| return err;
        try request_context.serializeResponse(.{
            .security = map,
            .errors = try nonStatusErrors(request_context.allocator, snapshot.errors),
        });
    }

    pub fn handleGetHistory(context: *@This(), parameters: iface.GetHistory.Parameters, request_context: anytype) !void {
        var limit: i64 = 50;
        if (parameters.limit) |value| limit = value;
        if (limit < 1) limit = 1;
        if (limit > 1000) limit = 1000;
        const events = history.recent(request_context.allocator, context.server.state_dir, @intCast(limit)) catch &.{};
        try request_context.serializeResponse(.{ .events = events });
    }

    pub fn handleGetBootHistory(context: *@This(), parameters: iface.GetBootHistory.Parameters, request_context: anytype) !void {
        _ = parameters;
        const records = history.bootRecords(request_context.allocator, context.server.state_dir, 64) catch &.{};
        try request_context.serializeResponse(.{ .records = records });
    }

    pub fn handleNotifyUsers(context: *@This(), parameters: iface.NotifyUsers.Parameters, request_context: anytype) !void {
        var message: []const u8 = "";
        const delivered = context.server.hooks.notify_users(
            context.server.hooks.context,
            parameters.users,
            parameters.message,
            &message,
        ) catch {
            try request_context.serializeError(iface.NotificationFailed{ .reason = message });
            return;
        };
        try request_context.serializeResponse(.{ .delivered = delivered });
    }

    pub fn handleMonitor(context: *@This(), parameters: iface.Monitor.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        const initial: iface.Event = .{
            .timestamp_usec = std.time.microTimestamp(),
            .kind = "monitor_started",
            .severity = "info",
            .summary = "Monitor stream connected.",
            .kernel_release = snapshot.state.running.release,
        };
        if (!request_context.options.more) {
            try request_context.serializeResponse(.{ .event = initial });
            return;
        }
        const maybe_continuation = try request_context.serializeContinueResponse(.{ .event = initial });
        if (maybe_continuation) |continuation| {
            try context.server.subscriptions.append(context.server.allocator, .{
                .client_id = request_context.getData(),
                .continuation = continuation,
            });
        }
    }

    pub fn handleListModules(context: *@This(), parameters: iface.ListModules.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        try request_context.serializeResponse(.{
            .modules = snapshot.modules,
            .errors = try nonStatusErrors(request_context.allocator, snapshot.errors),
        });
    }

    pub fn handleListParams(context: *@This(), parameters: iface.ListParams.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        try request_context.serializeResponse(.{
            .params = snapshot.parameters,
            .errors = try nonStatusErrors(request_context.allocator, snapshot.errors),
        });
    }

    pub fn handleGetKexec(context: *@This(), parameters: iface.GetKexec.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        try request_context.serializeResponse(.{
            .kexec = .{
                .kexec_loaded = snapshot.kexec.kexec_loaded,
                .crash_loaded = snapshot.kexec.crash_loaded,
                .crash_size = snapshot.kexec.crash_size,
                .load_disabled = snapshot.kexec.load_disabled,
                .crashkernel = snapshot.kexec.crashkernel,
            },
            .errors = try nonStatusErrors(request_context.allocator, snapshot.errors),
        });
    }

    pub fn handleListNamespaces(context: *@This(), parameters: iface.ListNamespaces.Parameters, request_context: anytype) !void {
        _ = parameters;
        const snapshot = context.server.snapshot;
        try request_context.serializeResponse(.{
            .namespaces = snapshot.namespaces,
            .errors = try nonStatusErrors(request_context.allocator, snapshot.errors),
        });
    }

    pub fn handleJoinNamespaces(context: *@This(), parameters: iface.JoinNamespaces.Parameters, request_context: anytype) !void {
        var message: []const u8 = "";
        var out: []const u8 = "";
        var err: []const u8 = "";
        const exit_code = context.server.hooks.join_namespaces(
            context.server.hooks.context,
            request_context.allocator,
            parameters.pid,
            parameters.kinds,
            parameters.command,
            &out,
            &err,
            &message,
        ) catch |hook_err| {
            try request_context.serializeError(iface.NamespaceJoinFailed{
                .reason = if (message.len > 0) message else @errorName(hook_err),
            });
            return;
        };
        try request_context.serializeResponse(.{
            .exit_code = exit_code,
            .stdout = out,
            .stderr = err,
        });
    }

    pub fn handlePing(context: *@This(), parameters: iface.Ping.Parameters, request_context: anytype) !void {
        _ = parameters;
        _ = context;
        try request_context.serializeResponse(.{});
    }
};

pub const Conn = varlink.server.Connection(ServiceContext, OutWriter, u32);

pub const Subscription = struct {
    client_id: u32,
    continuation: varlink.server.RequestContext(Conn, iface.Monitor).ContinuationContext,
};

pub const Client = struct {
    id: u32,
    stream: std.net.Stream,
    input: std.ArrayListUnmanaged(u8) = .{},
    out: Buffered,
    conn: Conn,
};

pub const Server = struct {
    allocator: Allocator,
    state_dir: []const u8,
    snapshot: *Snapshot,
    hooks: Hooks,
    clients: std.ArrayListUnmanaged(*Client) = .{},
    subscriptions: std.ArrayListUnmanaged(Subscription) = .{},
    next_client_id: u32 = 1,
    context: ServiceContext,

    pub fn init(
        allocator: Allocator,
        state_dir: []const u8,
        snapshot: *Snapshot,
        hooks: Hooks,
    ) !*Server {
        const self = try allocator.create(Server);
        self.* = .{
            .allocator = allocator,
            .state_dir = state_dir,
            .snapshot = snapshot,
            .hooks = hooks,
            .context = undefined,
        };
        self.context = .{ .@"org.systemd.kerneld" = .{ .server = self } };
        return self;
    }

    pub fn deinit(self: *Server) void {
        while (self.clients.items.len > 0) {
            const client = self.clients.items[0];
            self.removeClient(client.id);
        }
        self.clients.deinit(self.allocator);
        self.subscriptions.deinit(self.allocator);
        self.snapshot.destroy(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn setSnapshot(self: *Server, snapshot: *Snapshot) void {
        self.snapshot = snapshot;
    }

    pub fn addClient(self: *Server, stream: std.net.Stream) !*Client {
        const client = try self.allocator.create(Client);
        errdefer self.allocator.destroy(client);
        client.id = self.next_client_id;
        self.next_client_id +%= 1;
        if (self.next_client_id == 0) self.next_client_id = 1;
        client.stream = stream;
        client.input = .{};
        client.out = .{ .unbuffered_writer = stream.writer() };
        client.conn = varlink.server.createConnection(
            ServiceContext,
            varlink.json.trailingZeroWriter(client.out.writer()),
            u32,
            client.id,
        );
        try self.clients.append(self.allocator, client);
        return client;
    }

    pub fn findClient(self: *Server, id: u32) ?*Client {
        for (self.clients.items) |client| {
            if (client.id == id) return client;
        }
        return null;
    }

    pub fn removeClient(self: *Server, id: u32) void {
        var index: usize = 0;
        while (index < self.subscriptions.items.len) {
            if (self.subscriptions.items[index].client_id == id) {
                _ = self.subscriptions.swapRemove(index);
            } else {
                index += 1;
            }
        }
        index = 0;
        while (index < self.clients.items.len) {
            if (self.clients.items[index].id != id) {
                index += 1;
                continue;
            }
            const client = self.clients.swapRemove(index);
            client.stream.close();
            client.input.deinit(self.allocator);
            self.allocator.destroy(client);
        }
    }

    fn dispatch(self: *Server, client: *Client, message: []const u8) !void {
        try client.conn.handleRequest(message, self.allocator, &self.context);
        try client.out.flush();
    }

    /// Read available bytes, dispatch every complete message, and return false
    /// when the peer closed the connection.
    pub fn handleReadable(self: *Server, client: *Client) !bool {
        var chunk: [16 * 1024]u8 = undefined;
        const n = client.stream.read(&chunk) catch return false;
        if (n == 0) return false;
        try client.input.appendSlice(self.allocator, chunk[0..n]);
        if (client.input.items.len > 4 * 1024 * 1024) return error.MessageTooLarge;

        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, client.input.items, start, 0)) |end| {
            const message = client.input.items[start..end];
            self.dispatch(client, message) catch |err| {
                std.log.warn("Request from client {d} failed: {s}.", .{ client.id, @errorName(err) });
                client.out.flush() catch {};
                return false;
            };
            start = end + 1;
        }
        if (start > 0) {
            const remaining = client.input.items.len - start;
            std.mem.copyForwards(u8, client.input.items[0..remaining], client.input.items[start..]);
            client.input.shrinkRetainingCapacity(remaining);
        }
        return true;
    }

    /// Push one event to every monitor subscriber.
    pub fn broadcast(self: *Server, event: iface.Event) void {
        if (self.subscriptions.items.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();

        var index: usize = 0;
        while (index < self.subscriptions.items.len) {
            const subscription = &self.subscriptions.items[index];
            if (self.findClient(subscription.client_id) == null) {
                _ = self.subscriptions.swapRemove(index);
                continue;
            }
            subscription.continuation.serializeContinueResponse(.{ .event = event }, arena.allocator()) catch {
                _ = self.subscriptions.swapRemove(index);
                continue;
            };
            if (self.findClient(subscription.client_id)) |client| {
                client.out.flush() catch {};
            }
            index += 1;
        }
    }
};
