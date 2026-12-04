const std = @import("std");
const roots_mod = @import("../state/roots.zig");
const boot_mod = @import("../state/boot.zig");
const security_mod = @import("../state/security.zig");

const Allocator = std.mem.Allocator;
const linux = std.os.linux;

/// Changes that can affect boot entries, installed kernels, or EFI variables.
/// Directories are watched rather than files so that atomic replacements
/// (rename over the old name) still produce an event.
const watch_mask = linux.IN.CREATE |
    linux.IN.DELETE |
    linux.IN.MOVED_TO |
    linux.IN.MOVED_FROM |
    linux.IN.MODIFY |
    linux.IN.CLOSE_WRITE |
    linux.IN.DELETE_SELF |
    linux.IN.MOVE_SELF;

const Watch = struct {
    wd: i32,
    path: []u8,
};

/// Inotify watcher for the directories that feed the snapshot. It is an
/// optimization on top of the periodic probe timer: events only shorten the
/// delay until the next refresh, and the timer remains the fallback for
/// missed events and firmware writes that do not go through the VFS.
pub const Watcher = struct {
    allocator: Allocator,
    roots: roots_mod.Roots,
    fd: std.posix.fd_t,
    watches: std.ArrayListUnmanaged(Watch) = .{},

    pub fn init(allocator: Allocator, roots: roots_mod.Roots) !Watcher {
        const ret = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (std.posix.errno(ret) != .SUCCESS) return error.InotifyUnavailable;
        var self: Watcher = .{
            .allocator = allocator,
            .roots = roots,
            .fd = @intCast(ret),
        };
        errdefer self.deinit();
        try self.setup();
        return self;
    }

    pub fn deinit(self: *Watcher) void {
        for (self.watches.items) |watch| self.allocator.free(watch.path);
        self.watches.deinit(self.allocator);
        std.posix.close(self.fd);
        self.* = undefined;
    }

    /// Drain pending events. Returns true when the snapshot should be
    /// refreshed; an event queue overflow triggers a full re-arm and also
    /// reports a change so the next refresh picks up whatever was missed.
    pub fn handleReadable(self: *Watcher) !bool {
        var changed = false;
        var overflow = false;
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;

        while (true) {
            const n = std.posix.read(self.fd, &buf) catch |err| switch (err) {
                error.WouldBlock => break,
                else => return err,
            };
            if (n == 0) break;

            var offset: usize = 0;
            while (offset + @sizeOf(linux.inotify_event) <= n) {
                const event: *const linux.inotify_event = @alignCast(@ptrCast(&buf[offset]));
                const size = @sizeOf(linux.inotify_event) + event.len;
                if (offset + size > n) break;

                if (event.mask & linux.IN.Q_OVERFLOW != 0) {
                    overflow = true;
                } else if (event.mask & (linux.IN.IGNORED | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF) != 0) {
                    self.removeWatch(event.wd);
                } else if (event.mask & (linux.IN.CREATE | linux.IN.DELETE | linux.IN.MOVED_TO | linux.IN.MOVED_FROM | linux.IN.MODIFY | linux.IN.CLOSE_WRITE) != 0) {
                    changed = true;
                    self.addNewEntry(event);
                }
                offset += size;
            }
        }

        if (overflow) {
            try self.rearm();
            changed = true;
        }
        return changed;
    }

    fn setup(self: *Watcher) !void {
        try self.addPath(self.roots.boot);
        try self.addSubdirs(self.roots.boot);
        try self.addPath(self.roots.efi_vars);

        try self.addJoined(&.{ self.roots.boot, "loader" });
        try self.addJoined(&.{ self.roots.boot, "loader", "entries" });
        try self.addJoined(&.{ self.roots.boot, "loader", "loader.conf" });

        try self.addEfiVariable("SecureBoot", security_mod.guid_secure_boot);
        try self.addEfiVariable("LoaderEntryOneShot", boot_mod.loader_guid);
        try self.addEfiVariable("LoaderEntryPreferred", boot_mod.loader_guid);
        try self.addEfiVariable("LoaderEntryDefault", boot_mod.loader_guid);

        const modules = try std.fs.path.resolve(self.allocator, &.{ self.roots.sys, "..", "usr", "lib", "modules" });
        defer self.allocator.free(modules);
        try self.addPath(modules);
        try self.addSubdirs(modules);
    }

    fn addJoined(self: *Watcher, parts: []const []const u8) !void {
        const path = try std.fs.path.join(self.allocator, parts);
        defer self.allocator.free(path);
        try self.addPath(path);
    }

    fn addEfiVariable(self: *Watcher, name: []const u8, guid: []const u8) !void {
        const file = try std.fmt.allocPrint(self.allocator, "{s}-{s}", .{ name, guid });
        defer self.allocator.free(file);
        try self.addJoined(&.{ self.roots.efi_vars, file });
    }

    fn addSubdirs(self: *Watcher, parent: []const u8) !void {
        var dir = std.fs.cwd().openDir(parent, .{ .iterate = true }) catch return;
        defer dir.close();

        var it = dir.iterate();
        while (it.next() catch null) |entry| {
            if (entry.kind != .directory) continue;
            const path = std.fs.path.join(self.allocator, &.{ parent, entry.name }) catch continue;
            defer self.allocator.free(path);
            self.addPath(path) catch {};
        }
    }

    /// Add watches for entries that appear after startup: new kernel/module
    /// directories and EFI variables that were absent when the watcher was
    /// created. Existing files are watched directly in `setup` because a
    /// directory watch does not report in-place writes to its children.
    fn addNewEntry(self: *Watcher, event: *const linux.inotify_event) void {
        if (event.mask & (linux.IN.CREATE | linux.IN.MOVED_TO) == 0) return;
        const name = event.getName() orelse return;
        const parent = self.pathForWd(event.wd) orelse return;

        const interesting = if (event.mask & linux.IN.ISDIR != 0)
            true
        else
            (std.mem.eql(u8, parent, self.roots.efi_vars) and isWatchedEfiVariable(name)) or
                (std.mem.eql(u8, name, "loader.conf") and std.mem.endsWith(u8, parent, "/loader"));
        if (!interesting) return;

        const path = std.fs.path.join(self.allocator, &.{ parent, name }) catch return;
        defer self.allocator.free(path);
        self.addPath(path) catch {};
    }

    fn isWatchedEfiVariable(name: []const u8) bool {
        return std.mem.startsWith(u8, name, "SecureBoot-") or
            std.mem.startsWith(u8, name, "LoaderEntryOneShot-") or
            std.mem.startsWith(u8, name, "LoaderEntryPreferred-") or
            std.mem.startsWith(u8, name, "LoaderEntryDefault-");
    }

    fn addPath(self: *Watcher, path: []const u8) !void {
        if (self.hasPath(path)) return;

        const z = try self.allocator.dupeZ(u8, path);
        defer self.allocator.free(z);
        const ret = linux.inotify_add_watch(self.fd, z.ptr, watch_mask);
        if (std.posix.errno(ret) != .SUCCESS) return;

        const wd: i32 = @intCast(ret);
        for (self.watches.items) |watch| {
            if (watch.wd == wd) return;
        }
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.watches.append(self.allocator, .{ .wd = wd, .path = owned });
    }

    fn hasPath(self: *const Watcher, path: []const u8) bool {
        for (self.watches.items) |watch| {
            if (std.mem.eql(u8, watch.path, path)) return true;
        }
        return false;
    }

    fn pathForWd(self: *const Watcher, wd: i32) ?[]const u8 {
        for (self.watches.items) |watch| {
            if (watch.wd == wd) return watch.path;
        }
        return null;
    }

    fn removeWatch(self: *Watcher, wd: i32) void {
        var index: usize = 0;
        while (index < self.watches.items.len) {
            if (self.watches.items[index].wd == wd) {
                self.allocator.free(self.watches.items[index].path);
                _ = self.watches.swapRemove(index);
            } else {
                index += 1;
            }
        }
    }

    fn rearm(self: *Watcher) !void {
        for (self.watches.items) |watch| self.allocator.free(watch.path);
        self.watches.clearRetainingCapacity();
        try self.setup();
    }
};

const testing = std.testing;

test "watcher reports changes under the boot root" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("boot/loader/entries");
    try tmp.dir.makePath("usr/lib/modules");
    try tmp.dir.makePath("sys");

    const root = try tmp.dir.realpathAlloc(a, ".");
    const roots: roots_mod.Roots = .{
        .boot = try std.fs.path.join(a, &.{ root, "boot" }),
        .sys = try std.fs.path.join(a, &.{ root, "sys" }),
        .efi_vars = try std.fs.path.join(a, &.{ root, "sys/firmware/efi/efivars" }),
        .root = root,
    };

    var watcher = try Watcher.init(a, roots);
    defer watcher.deinit();

    try tmp.dir.writeFile(.{ .sub_path = "boot/vmlinuz-6.0", .data = "kernel" });

    var fds = [_]std.posix.pollfd{.{
        .fd = watcher.fd,
        .events = std.posix.POLL.IN,
        .revents = 0,
    }};
    _ = try std.posix.poll(&fds, 1000);
    try testing.expect(try watcher.handleReadable());
}
