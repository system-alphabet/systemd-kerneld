const std = @import("std");
const errs = @import("errors.zig");

pub const Allocator = std.mem.Allocator;

pub fn join(a: Allocator, parts: []const []const u8) ![]u8 {
    return std.fs.path.join(a, parts);
}

pub fn exists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

pub fn isDir(path: []const u8) bool {
    var dir = std.fs.cwd().openDir(path, .{}) catch return false;
    dir.close();
    return true;
}

pub fn readFileAlloc(a: Allocator, path: []const u8, max: usize) ![]u8 {
    const file = std.fs.cwd().openFile(path, .{}) catch |err| return errs.fromFsError(err);
    defer file.close();
    return file.readToEndAlloc(a, max) catch |err| return errs.fromFsError(err);
}

/// Read a small text file and strip surrounding ASCII whitespace.
pub fn readTrimmed(a: Allocator, path: []const u8, max: usize) ![]const u8 {
    const raw = try readFileAlloc(a, path, max);
    return std.mem.trim(u8, raw, " \t\r\n");
}

pub fn readIntFile(a: Allocator, path: []const u8) !i64 {
    const text = try readTrimmed(a, path, 64);
    return std.fmt.parseInt(i64, text, 0) catch return error.data_inconsistent;
}

pub fn readU64File(a: Allocator, path: []const u8) !u64 {
    const text = try readTrimmed(a, path, 64);
    return std.fmt.parseInt(u64, text, 0) catch return error.data_inconsistent;
}

pub fn firstLine(a: Allocator, path: []const u8, max: usize) ![]const u8 {
    const raw = try readFileAlloc(a, path, max);
    const line_end = std.mem.indexOfScalar(u8, raw, '\n') orelse raw.len;
    return std.mem.trim(u8, raw[0..line_end], " \t\r");
}

/// List directory entry names, allocating copies in `a`. Returns an empty list
/// when the directory does not exist.
pub fn listNames(a: Allocator, path: []const u8) ![]const []const u8 {
    var dir = std.fs.cwd().openDir(path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return errs.fromFsError(err),
    };
    defer dir.close();
    var result: std.ArrayListUnmanaged([]const u8) = .{};
    var it = dir.iterate();
    while (it.next() catch |err| return errs.fromFsError(err)) |entry| {
        try result.append(a, try a.dupe(u8, entry.name));
    }
    return result.items;
}

pub fn ensureDir(path: []const u8) !void {
    std.fs.cwd().makePath(path) catch |err| return errs.fromFsError(err);
}

/// Write a file atomically through a temporary file in the same directory.
pub fn writeAtomic(path: []const u8, contents: []const u8, mode: u32) !void {
    var tmp_buf: [4096]u8 = undefined;
    const tmp_path = std.fmt.bufPrint(&tmp_buf, "{s}.tmp.{d}", .{ path, std.time.microTimestamp() }) catch return error.probe_failed;

    const file = std.fs.cwd().createFile(tmp_path, .{ .mode = mode, .truncate = true }) catch |err| return errs.fromFsError(err);
    var close_file = true;
    defer if (close_file) file.close();
    file.writeAll(contents) catch |err| return errs.fromFsError(err);
    file.sync() catch {};
    file.close();
    close_file = false;
    std.fs.cwd().rename(tmp_path, path) catch |err| return errs.fromFsError(err);
}

pub fn writeFile(path: []const u8, contents: []const u8, mode: u32) !void {
    const file = std.fs.cwd().createFile(path, .{ .mode = mode, .truncate = true }) catch |err| return errs.fromFsError(err);
    defer file.close();
    file.writeAll(contents) catch |err| return errs.fromFsError(err);
}

pub fn mtimeNanos(path: []const u8) !i128 {
    const stat = std.fs.cwd().statFile(path) catch |err| return errs.fromFsError(err);
    return stat.mtime;
}

pub fn fileSize(path: []const u8) !u64 {
    const stat = std.fs.cwd().statFile(path) catch |err| return errs.fromFsError(err);
    return stat.size;
}

/// SHA-256 over the size and the first and last MiB of a file. Small files are
/// hashed completely. The result is a `sha256:<hex>` string.
pub fn imageFingerprint(a: Allocator, path: []const u8) ![]const u8 {
    const file = std.fs.cwd().openFile(path, .{}) catch |err| return errs.fromFsError(err);
    defer file.close();
    const stat = file.stat() catch |err| return errs.fromFsError(err);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var size_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &size_buf, stat.size, .little);
    hasher.update(&size_buf);

    const chunk: usize = 1024 * 1024;
    const threshold: u64 = 4 * chunk;
    var buf: [chunk]u8 = undefined;

    if (stat.size <= threshold) {
        var offset: u64 = 0;
        while (offset < stat.size) {
            const want: usize = @intCast(@min(stat.size - offset, buf.len));
            const n = file.pread(buf[0..want], offset) catch |err| return errs.fromFsError(err);
            if (n == 0) break;
            hasher.update(buf[0..n]);
            offset += n;
        }
    } else {
        const first = file.pread(buf[0..chunk], 0) catch |err| return errs.fromFsError(err);
        hasher.update(buf[0..first]);
        var rest = buf[0..chunk];
        const last_off = stat.size - chunk;
        const last = file.pread(rest, last_off) catch |err| return errs.fromFsError(err);
        hasher.update(rest[0..last]);
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.allocPrint(a, "sha256:{s}", .{std.fmt.fmtSliceHexLower(&digest)});
}

test "fingerprint is stable and content sensitive" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realpathAlloc(a, ".");
    defer a.free(dir_path);

    const p1 = try std.fs.path.join(a, &.{ dir_path, "img1" });
    defer a.free(p1);
    const p2 = try std.fs.path.join(a, &.{ dir_path, "img2" });
    defer a.free(p2);

    try writeFile(p1, "hello kernel image", 0o644);
    try writeFile(p2, "hello kernel imagf", 0o644);

    const h1 = try imageFingerprint(a, p1);
    defer a.free(h1);
    const h1_again = try imageFingerprint(a, p1);
    defer a.free(h1_again);
    const h2 = try imageFingerprint(a, p2);
    defer a.free(h2);

    try std.testing.expectEqualStrings(h1, h1_again);
    try std.testing.expect(!std.mem.eql(u8, h1, h2));
    try std.testing.expect(std.mem.startsWith(u8, h1, "sha256:"));
}
