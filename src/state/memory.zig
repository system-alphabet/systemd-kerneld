const std = @import("std");
const roots_mod = @import("roots.zig");
const errors = @import("errors.zig");
const fs = @import("../util/fs.zig");
const pair = @import("pair.zig");

pub const Allocator = std.mem.Allocator;

const Oom = struct {
    kills: u64 = 0,
    last_process: []const u8 = "",
};

fn parsePressure(text: []const u8, want: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, trimmed, want)) continue;
        var fields = std.mem.tokenizeScalar(u8, trimmed, ' ');
        while (fields.next()) |field| {
            if (std.mem.startsWith(u8, field, "avg10=")) return field["avg10=".len..];
        }
    }
    return null;
}

/// Parse the kernel log for OOM kills inside the last 24 hours. /dev/kmsg
/// timestamps are microseconds since boot, so the cutoff is derived from the
/// current boot time.
fn scanOom(a: Allocator, roots: roots_mod.Roots, errs: *errors.List) Oom {
    var result: Oom = .{};
    const path = fs.join(a, &.{ roots.dev, "kmsg" }) catch return result;
    const fd = std.posix.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOCTTY = true }, 0) catch |err| {
        errs.add("memory.oom", err);
        return result;
    };
    defer std.posix.close(fd);

    const buf = a.alloc(u8, 1024 * 1024) catch return result;
    var total: usize = 0;
    while (total < buf.len) {
        const n = std.posix.read(fd, buf[total..]) catch break;
        if (n == 0) break;
        total += n;
    }
    if (total == 0) return result;

    const now_usec = std.time.microTimestamp();
    const boot_usec = @import("running.zig").bootTimeUsec(a, roots) catch 0;
    const uptime_usec = if (boot_usec > 0) now_usec - boot_usec else now_usec;
    const cutoff = uptime_usec - 24 * 60 * 60 * std.time.us_per_s;

    var lines = std.mem.splitScalar(u8, buf[0..total], '\n');
    while (lines.next()) |line| {
        const needle = ";Out of memory: Killed process";
        const idx = std.mem.indexOf(u8, line, needle) orelse continue;
        var ts_usec: i64 = 0;
        {
            // Format: priority,seq,timestamp_usec,flags;message
            var fields = std.mem.splitScalar(u8, line[0..idx], ',');
            _ = fields.next();
            _ = fields.next();
            if (fields.next()) |ts_text| {
                ts_usec = std.fmt.parseInt(i64, ts_text, 10) catch 0;
            }
        }
        if (cutoff > 0 and ts_usec > 0 and ts_usec < cutoff) continue;
        result.kills += 1;
        const message = line[idx + needle.len ..];
        if (std.mem.indexOfScalar(u8, message, '(')) |open| {
            if (std.mem.indexOfScalarPos(u8, message, open, ')')) |close| {
                result.last_process = a.dupe(u8, message[open + 1 .. close]) catch "";
            }
        }
    }
    return result;
}

pub fn probe(a: Allocator, roots: roots_mod.Roots, list: *pair.List, errs: *errors.List) void {
    {
        const path = roots.procPath(a, "pressure/memory") catch "";
        if (path.len > 0) {
            if (fs.readFileAlloc(a, path, 64 * 1024) catch null) |text| {
                if (parsePressure(text, "some")) |value| list.add("memory.pressure.some_avg10", value);
                if (parsePressure(text, "full")) |value| list.add("memory.pressure.full_avg10", value);
            } else {
                list.add("memory.pressure", "unavailable");
                errs.addReason("capabilities.memory.pressure", "capability_absent");
            }
        }
    }

    {
        const oom = scanOom(a, roots, errs);
        list.addFmt("memory.oom.kills_24h", "{d}", .{oom.kills});
        list.add("memory.oom.last_process", if (oom.last_process.len > 0) oom.last_process else "none");
    }

    {
        const zswap = roots.sysPath(a, "module/zswap/parameters/enabled") catch "";
        if (zswap.len > 0) {
            if (fs.readTrimmed(a, zswap, 16) catch null) |value| {
                list.add("memory.zswap", if (std.mem.eql(u8, value, "Y")) "enabled" else "disabled");
            } else {
                list.add("memory.zswap", "unavailable");
            }
        } else {
            list.add("memory.zswap", "unavailable");
        }
    }

    {
        const zram = roots.sysPath(a, "block/zram0/disksize") catch "";
        if (zram.len > 0 and fs.exists(zram)) {
            list.add("memory.zram", "active");
        } else {
            list.add("memory.zram", "inactive");
        }
    }

    {
        const thp = roots.sysPath(a, "kernel/mm/transparent_hugepage/enabled") catch "";
        if (thp.len > 0) {
            if (fs.readTrimmed(a, thp, 256) catch null) |text| {
                if (std.mem.indexOfScalar(u8, text, '[')) |start| {
                    if (std.mem.indexOfScalarPos(u8, text, start, ']')) |end| {
                        list.add("memory.thp", text[start + 1 .. end]);
                        return;
                    }
                }
                list.add("memory.thp", text);
            } else {
                list.add("memory.thp", "unavailable");
            }
        }
    }
}
