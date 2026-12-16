const std = @import("std");
const iface = @import("kernelInterface");
const image = @import("image.zig");

pub const Allocator = std.mem.Allocator;

/// Two identities describe the same kernel only when the release matches and
/// the strongest available content identifier matches too.
pub fn equals(a: iface.KernelIdentity, b: iface.KernelIdentity) bool {
    if (!std.mem.eql(u8, a.release, b.release)) return false;
    if (a.build_id.len > 0 and b.build_id.len > 0) {
        return std.mem.eql(u8, a.build_id, b.build_id);
    }
    if (a.image_hash != null and b.image_hash != null) {
        return std.mem.eql(u8, a.image_hash.?, b.image_hash.?);
    }
    return true;
}

/// Equality restricted to the release string.
pub fn sameRelease(a: iface.KernelIdentity, b: iface.KernelIdentity) bool {
    return std.mem.eql(u8, a.release, b.release);
}

pub fn findInstalled(installed: []const iface.KernelIdentity, target: iface.KernelIdentity) ?iface.KernelIdentity {
    for (installed) |item| {
        if (equals(item, target)) return item;
    }
    return null;
}

pub fn build(a: Allocator, path: []const u8, release_hint: []const u8, source: []const u8, arch: []const u8) iface.KernelIdentity {
    return image.buildIdentity(a, path, release_hint, source, arch);
}

pub fn shortId(identity: iface.KernelIdentity) []const u8 {
    if (identity.build_id.len >= 8) return identity.build_id[0..8];
    if (identity.build_id.len > 0) return identity.build_id;
    if (identity.image_hash) |hash| {
        if (hash.len >= 15) return hash[7..15];
    }
    return "unidentified";
}

test "identity equality prefers build ids and falls back to hashes" {
    const base = iface.KernelIdentity{
        .release = "6.8.0",
        .version = "",
        .build_id = "aaaa1111",
        .architecture = "x86_64",
        .image_hash = "sha256:1111",
        .image_path = "/boot/vmlinuz-6.8.0",
        .signature_status = null,
        .source = "boot",
    };
    var other = base;
    other.image_path = "/boot/other";
    try std.testing.expect(equals(base, other));

    other.build_id = "bbbb2222";
    try std.testing.expect(!equals(base, other));

    other.build_id = "";
    try std.testing.expect(equals(base, other));

    other.image_hash = "sha256:2222";
    try std.testing.expect(!equals(base, other));

    other.release = "6.9.0";
    try std.testing.expect(!equals(base, other));
}
