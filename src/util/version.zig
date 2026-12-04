const std = @import("std");

fn isNumeric(part: []const u8) bool {
    if (part.len == 0) return false;
    for (part) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn nextPart(iter: *std.mem.TokenIterator(u8, .any)) ?[]const u8 {
    return iter.next();
}

/// Compare two kernel release strings segment by segment. Numeric segments
/// compare numerically so that 6.9 < 6.10, unlike a byte comparison.
pub fn compare(a: []const u8, b: []const u8) std.math.Order {
    if (std.mem.eql(u8, a, b)) return .eq;
    var ia = std.mem.tokenizeAny(u8, a, ".-_+~");
    var ib = std.mem.tokenizeAny(u8, b, ".-_+~");
    while (true) {
        const pa = nextPart(&ia);
        const pb = nextPart(&ib);
        if (pa == null and pb == null) return .eq;
        if (pa == null) return .lt;
        if (pb == null) return .gt;

        if (isNumeric(pa.?) and isNumeric(pb.?)) {
            const na = std.fmt.parseInt(u64, pa.?, 10) catch 0;
            const nb = std.fmt.parseInt(u64, pb.?, 10) catch 0;
            if (na != nb) return if (na < nb) .lt else .gt;
        } else {
            const order = std.mem.order(u8, pa.?, pb.?);
            if (order != .eq) return order;
        }
    }
}

pub fn lessThan(a: []const u8, b: []const u8) bool {
    return compare(a, b) == .lt;
}

pub fn greaterThan(a: []const u8, b: []const u8) bool {
    return compare(a, b) == .gt;
}

test "kernel version ordering" {
    try std.testing.expect(lessThan("6.9.0", "6.10.0"));
    try std.testing.expect(lessThan("6.8.0", "6.8.1"));
    try std.testing.expect(greaterThan("7.3.6-1-cachyos", "7.3.5-1-cachyos"));
    try std.testing.expect(compare("6.8.0-arch1", "6.8.0-arch1") == .eq);
    try std.testing.expect(lessThan("6.8.0", "6.8.0-arch1"));
}

/// Extract a release-looking substring from an initramfs or kernel file name.
pub fn releaseToken(name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < name.len) : (i += 1) {
        if (!std.ascii.isDigit(name[i])) continue;
        var end = i;
        while (end < name.len) : (end += 1) {
            const c = name[end];
            if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_' or c == '+')) break;
        }
        var token = name[i..end];
        const suffixes = [_][]const u8{ ".img", ".efi", ".zst", ".xz", ".gz", ".bin", ".initramfs" };
        var changed = true;
        while (changed) {
            changed = false;
            for (suffixes) |suffix| {
                if (std.mem.endsWith(u8, token, suffix) and token.len > suffix.len) {
                    token = token[0 .. token.len - suffix.len];
                    changed = true;
                }
            }
        }
        if (std.mem.count(u8, token, ".") >= 1 and token.len >= 3) return token;
    }
    return null;
}

test "release token extraction" {
    try std.testing.expectEqualStrings("6.8.0-arch1", releaseToken("initramfs-6.8.0-arch1.img").?);
    try std.testing.expectEqualStrings("6.8.0-31-generic", releaseToken("initrd.img-6.8.0-31-generic").?);
    try std.testing.expect(releaseToken("initramfs.img") == null);
}
