const std = @import("std");
const iface = @import("kernelInterface");
const fs = @import("../util/fs.zig");

pub const Allocator = std.mem.Allocator;

pub const Kind = enum { elf, pe, bzimage, other };

pub const Inspection = struct {
    release: []const u8 = "",
    version: []const u8 = "",
    build_id: []const u8 = "",
    image_hash: ?[]const u8 = null,
    signature_status: ?[]const u8 = null,
    kind: Kind = .other,
};

const max_prefix = 8 * 1024 * 1024;

fn readU16(bytes: []const u8, off: usize) ?u16 {
    if (off + 2 > bytes.len) return null;
    return std.mem.readInt(u16, bytes[off..][0..2], .little);
}

fn readU32(bytes: []const u8, off: usize) ?u32 {
    if (off + 4 > bytes.len) return null;
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

fn readU64(bytes: []const u8, off: usize) ?u64 {
    if (off + 8 > bytes.len) return null;
    return std.mem.readInt(u64, bytes[off..][0..8], .little);
}

fn align4(value: usize) usize {
    return (value + 3) & ~@as(usize, 3);
}

fn hexAlloc(a: Allocator, bytes: []const u8) ![]const u8 {
    const out = try a.alloc(u8, bytes.len * 2);
    _ = std.fmt.bufPrint(out, "{s}", .{std.fmt.fmtSliceHexLower(bytes)}) catch unreachable;
    return out;
}

/// Parse one ELF note blob and return the GNU build-id description as hex.
pub fn parseNotes(a: Allocator, data: []const u8) !?[]const u8 {
    var pos: usize = 0;
    while (pos + 12 <= data.len) {
        const namesz: usize = readU32(data, pos) orelse break;
        const descsz: usize = readU32(data, pos + 4) orelse break;
        const note_type = readU32(data, pos + 8) orelse break;
        const name_start = pos + 12;
        const name_end = name_start + namesz;
        if (name_end > data.len or namesz == 0) break;
        const name = std.mem.trimRight(u8, data[name_start..name_end], "\x00");
        const desc_start = align4(name_end);
        const desc_end = desc_start + descsz;
        if (desc_end > data.len) break;
        if (note_type == 3 and std.mem.eql(u8, name, "GNU") and descsz >= 4) {
            return try hexAlloc(a, data[desc_start..desc_end]);
        }
        const next = align4(desc_end);
        if (next <= pos) break;
        pos = next;
    }
    return null;
}

/// Parse a GNU build-id note out of an ELF image prefix.
pub fn parseElfBuildId(a: Allocator, bytes: []const u8) !?[]const u8 {
    if (bytes.len < 64) return null;
    if (!std.mem.eql(u8, bytes[0..4], "\x7fELF")) return null;
    const class = bytes[4];
    if (bytes[5] != 1) return null; // little endian only

    var shoff: u64 = 0;
    var shentsize: u16 = 0;
    var shnum: u16 = 0;
    if (class == 2) {
        shoff = readU64(bytes, 0x28) orelse return null;
        shentsize = readU16(bytes, 0x3a) orelse return null;
        shnum = readU16(bytes, 0x3c) orelse return null;
    } else if (class == 1) {
        shoff = readU32(bytes, 0x20) orelse return null;
        shentsize = readU16(bytes, 0x2e) orelse return null;
        shnum = readU16(bytes, 0x30) orelse return null;
    } else return null;

    if (shentsize < 40 or shnum == 0 or shnum > 4096) return null;
    var index: usize = 0;
    while (index < shnum) : (index += 1) {
        const off64 = shoff + @as(u64, index) * shentsize;
        if (off64 > bytes.len) break;
        const off: usize = @intCast(off64);
        if (off + shentsize > bytes.len) break;
        const sh_type = readU32(bytes, off + 4) orelse break;
        if (sh_type != 7) continue; // SHT_NOTE
        const section_off: u64 = if (class == 2)
            (readU64(bytes, off + 24) orelse continue)
        else
            (readU32(bytes, off + 16) orelse continue);
        const section_size: u64 = if (class == 2)
            (readU64(bytes, off + 32) orelse continue)
        else
            (readU32(bytes, off + 20) orelse continue);
        if (section_off >= bytes.len) continue;
        const start: usize = @intCast(section_off);
        const end: usize = @intCast(@min(@as(u64, bytes.len), section_off + section_size));
        if (end <= start) continue;
        if (try parseNotes(a, bytes[start..end])) |id| return id;
    }
    return null;
}

/// Read a named ELF section from a (small) ELF file such as a kernel module.
/// Used to parse the `.modinfo` section for vermagic.
pub fn elfSection(a: Allocator, path: []const u8, wanted: []const u8) ?[]const u8 {
    const stat = std.fs.cwd().statFile(path) catch return null;
    const bytes = readPrefix(a, path, stat.size) catch return null;
    defer a.free(bytes);
    if (bytes.len < 64 or !std.mem.eql(u8, bytes[0..4], "\x7fELF")) return null;
    const class = bytes[4];
    if (bytes[5] != 1) return null;

    var shoff: u64 = 0;
    var shentsize: u16 = 0;
    var shnum: u16 = 0;
    var shstrndx: u16 = 0;
    if (class == 2) {
        shoff = readU64(bytes, 0x28) orelse return null;
        shentsize = readU16(bytes, 0x3a) orelse return null;
        shnum = readU16(bytes, 0x3c) orelse return null;
        shstrndx = readU16(bytes, 0x3e) orelse return null;
    } else if (class == 1) {
        shoff = readU32(bytes, 0x20) orelse return null;
        shentsize = readU16(bytes, 0x2e) orelse return null;
        shnum = readU16(bytes, 0x30) orelse return null;
        shstrndx = readU16(bytes, 0x32) orelse return null;
    } else return null;
    if (shentsize < 40 or shnum == 0 or shnum > 4096 or shstrndx >= shnum) return null;

    const header = struct {
        fn section(bytes_in: []const u8, base: u64, index: usize, ent_size: u16) ?usize {
            const off64 = base + @as(u64, index) * ent_size;
            if (off64 + ent_size > bytes_in.len) return null;
            return @intCast(off64);
        }
    };

    const str_off = header.section(bytes, shoff, shstrndx, shentsize) orelse return null;
    const str_shoff: u64 = if (class == 2)
        (readU64(bytes, str_off + 24) orelse return null)
    else
        (readU32(bytes, str_off + 16) orelse return null);
    const str_size: u64 = if (class == 2)
        (readU64(bytes, str_off + 32) orelse return null)
    else
        (readU32(bytes, str_off + 20) orelse return null);
    if (str_shoff + str_size > bytes.len) return null;
    const strtab = bytes[@intCast(str_shoff)..@intCast(str_shoff + str_size)];

    var index: usize = 0;
    while (index < shnum) : (index += 1) {
        const off = header.section(bytes, shoff, index, shentsize) orelse break;
        const name_off: u32 = readU32(bytes, off) orelse continue;
        if (name_off >= strtab.len) continue;
        const name_end = std.mem.indexOfScalarPos(u8, strtab, name_off, 0) orelse strtab.len;
        const name = strtab[name_off..name_end];
        if (!std.mem.eql(u8, name, wanted)) continue;
        const section_off: u64 = if (class == 2)
            (readU64(bytes, off + 24) orelse continue)
        else
            (readU32(bytes, off + 16) orelse continue);
        const section_size: u64 = if (class == 2)
            (readU64(bytes, off + 32) orelse continue)
        else
            (readU32(bytes, off + 20) orelse continue);
        if (section_off + section_size > bytes.len) continue;
        return a.dupe(u8, bytes[@intCast(section_off)..@intCast(section_off + section_size)]) catch null;
    }
    return null;
}

pub const PeInfo = struct {
    signed: bool = false,
    build_id: ?[]const u8 = null,
    uname: ?[]const u8 = null,
    osrel: ?[]const u8 = null,
};

/// Parse a PE/COFF image prefix. Used for Unified Kernel Images and other PE
/// kernel artifacts. Section bodies must fall inside `bytes`.
pub fn parsePe(a: Allocator, bytes: []const u8) !?PeInfo {
    if (bytes.len < 0x40) return null;
    if (!std.mem.eql(u8, bytes[0..2], "MZ")) return null;
    const pe_off: usize = readU32(bytes, 0x3c) orelse return null;
    if (pe_off + 24 > bytes.len) return null;
    if (!std.mem.eql(u8, bytes[pe_off .. pe_off + 4], "PE\x00\x00")) return null;

    const coff = pe_off + 4;
    const num_sections = readU16(bytes, coff + 2) orelse return null;
    const opt_size = readU16(bytes, coff + 16) orelse return null;
    const opt = coff + 20;
    if (opt + 2 > bytes.len) return null;
    const magic = readU16(bytes, opt) orelse return null;
    const dir_off = switch (magic) {
        0x20b => opt + 112,
        0x10b => opt + 96,
        else => return null,
    };

    var info: PeInfo = .{};
    if (readU32(bytes, dir_off + 32)) |cert_off| {
        const cert_size = readU32(bytes, dir_off + 36) orelse 0;
        info.signed = cert_size > 0 and cert_off > 0;
    }

    const sections_off = opt + opt_size;
    if (num_sections > 256 or sections_off >= bytes.len) return info;
    var i: usize = 0;
    while (i < num_sections) : (i += 1) {
        const off = sections_off + i * 40;
        if (off + 40 > bytes.len) break;
        const raw_size: usize = readU32(bytes, off + 16) orelse continue;
        const raw_ptr: usize = readU32(bytes, off + 20) orelse continue;
        if (raw_ptr + raw_size > bytes.len or raw_size == 0) continue;
        const name = std.mem.trimRight(u8, bytes[off .. off + 8], "\x00");
        const body = bytes[raw_ptr .. raw_ptr + raw_size];
        if (std.mem.startsWith(u8, name, ".note")) {
            const id = try parseNotes(a, body);
            if (id != null and info.build_id == null) info.build_id = id;
        } else if (std.mem.eql(u8, name, ".uname")) {
            info.uname = std.mem.trimRight(u8, body, "\x00\n");
        } else if (std.mem.eql(u8, name, ".osrel")) {
            info.osrel = std.mem.trimRight(u8, body, "\x00\n");
        }
    }
    return info;
}

pub fn releaseFromVersionString(text: []const u8) []const u8 {
    const prefix = "Linux version ";
    if (!std.mem.startsWith(u8, text, prefix)) return "";
    const rest = text[prefix.len..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    return rest[0..end];
}

fn findVersionString(bytes: []const u8) []const u8 {
    const needle = "Linux version ";
    const idx = std.mem.indexOf(u8, bytes, needle) orelse return "";
    const rest = bytes[idx..];
    const end = std.mem.indexOfAny(u8, rest, "\n\x00") orelse rest.len;
    return std.mem.trim(u8, rest[0..end], " \t\r");
}

fn readPrefix(allocator: Allocator, path: []const u8, size: u64) ![]u8 {
    const file = std.fs.cwd().openFile(path, .{}) catch |err| return @import("../util/errors.zig").fromFsError(err);
    defer file.close();
    const want: usize = @intCast(@min(size, max_prefix));
    const buf = try allocator.alloc(u8, want);
    errdefer allocator.free(buf);
    const n = file.readAll(buf) catch return error.probe_failed;
    return buf[0..n];
}

/// Inspect a kernel image on disk. Never fails: unavailable fields stay empty
/// so the caller can attach an explicit detection reason.
pub fn inspect(a: Allocator, path: []const u8, release_hint: []const u8) Inspection {
    var result: Inspection = .{ .release = release_hint };

    const stat = std.fs.cwd().statFile(path) catch return result;
    const prefix = readPrefix(std.heap.page_allocator, path, stat.size) catch return result;
    defer std.heap.page_allocator.free(prefix);

    // A bzImage also starts with `MZ` because of its EFI stub. Check the
    // `HdrS` marker first so the stub's PE build-id is not mistaken for the
    // kernel's own build-id.
    if (prefix.len > 0x206 and std.mem.eql(u8, prefix[0x202..0x206], "HdrS")) {
        result.kind = .bzimage;
    } else if (std.mem.eql(u8, prefix[0..@min(4, prefix.len)], "\x7fELF")) {
        result.kind = .elf;
    } else if (std.mem.eql(u8, prefix[0..@min(2, prefix.len)], "MZ")) {
        result.kind = .pe;
    }

    const version = findVersionString(prefix);
    if (version.len > 0) {
        result.version = a.dupe(u8, version) catch "";
    }

    switch (result.kind) {
        .elf => {
            if (parseElfBuildId(a, prefix) catch null) |id| {
                result.build_id = id;
            }
        },
        .bzimage => {
            // The setup header stores a 16-bit pointer to the version string,
            // relative to the start of the setup header at 0x200.
            if (prefix.len > 0x210) {
                const pointer = std.mem.readInt(u16, prefix[0x20e..][0..2], .little);
                const off = 0x200 + @as(usize, pointer);
                if (off < prefix.len) {
                    const rest = prefix[off..];
                    const end = std.mem.indexOfAny(u8, rest, "\n\x00") orelse rest.len;
                    const text = std.mem.trim(u8, rest[0..end], " \t\r");
                    if (text.len > 0) result.version = a.dupe(u8, text) catch "";
                }
            }
        },
        .pe => {
            if (parsePe(a, prefix) catch null) |pe| {
                if (pe.build_id) |id| result.build_id = id;
                if (pe.uname) |uname| {
                    if (result.version.len == 0) {
                        result.version = a.dupe(u8, uname) catch "";
                    }
                }
                result.signature_status = if (pe.signed) "signed" else "unsigned";
            }
        },
        else => {},
    }

    if (result.release.len == 0 and result.version.len > 0) {
        var release = releaseFromVersionString(result.version);
        if (release.len == 0 and result.kind == .bzimage) {
            const end = std.mem.indexOfScalar(u8, result.version, ' ') orelse result.version.len;
            release = result.version[0..end];
        }
        if (release.len > 0 and std.ascii.isDigit(release[0])) {
            result.release = a.dupe(u8, release) catch "";
        }
    }

    result.image_hash = fs.imageFingerprint(a, path) catch null;
    return result;
}

pub fn buildIdentity(a: Allocator, path: []const u8, release_hint: []const u8, source: []const u8, arch: []const u8) iface.KernelIdentity {
    const info = inspect(a, path, release_hint);
    return .{
        .release = info.release,
        .version = info.version,
        .build_id = info.build_id,
        .architecture = arch,
        .image_hash = info.image_hash,
        .image_path = path,
        .signature_status = info.signature_status,
        .source = source,
    };
}

pub fn emptyIdentity(a: Allocator, release: []const u8, source: []const u8) iface.KernelIdentity {
    _ = a;
    return .{
        .release = release,
        .version = "",
        .build_id = "",
        .architecture = "unknown",
        .image_hash = null,
        .image_path = "",
        .signature_status = null,
        .source = source,
    };
}

const testing = std.testing;

test "bzimage setup header provides the release" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes = [_]u8{0} ** 0x4600;
    bytes[0] = 'M';
    bytes[1] = 'Z';
    @memcpy(bytes[0x202..0x206], "HdrS");
    std.mem.writeInt(u16, bytes[0x20e..][0..2], 0x4500 - 0x200, .little);
    const text = "6.18.3-test (builder@host) #1 SMP";
    @memcpy(bytes[0x4500 .. 0x4500 + text.len], text);
    try tmp.dir.writeFile(.{ .sub_path = "vmlinuz-test", .data = &bytes });
    const path = try tmp.dir.realpathAlloc(a, "vmlinuz-test");

    const info = inspect(a, path, "");
    try testing.expectEqualStrings("6.18.3-test", info.release);
    try testing.expectEqualStrings(text, info.version);
    try testing.expect(info.kind == .bzimage);
}

test "version string release extraction" {
    try testing.expectEqualStrings(
        "7.3.6-1-cachyos-bore",
        releaseFromVersionString("Linux version 7.3.6-1-cachyos-bore (gcc 15.2.1) #1 SMP"),
    );
    try testing.expectEqualStrings("", releaseFromVersionString("not a version"));
    try testing.expectEqualStrings("6.8.0-31-generic", releaseFromVersionString("Linux version 6.8.0-31-generic"));
}

test "pe parsing extracts signature, uname and build id" {
    const a = testing.allocator;
    var buf = [_]u8{0} ** 4096;
    buf[0] = 'M';
    buf[1] = 'Z';
    std.mem.writeInt(u32, buf[0x3c..][0..4], 0x80, .little);
    @memcpy(buf[0x80..0x84], "PE\x00\x00");
    const coff = 0x84;
    std.mem.writeInt(u16, buf[coff + 2 ..][0..2], 2, .little);
    std.mem.writeInt(u16, buf[coff + 16 ..][0..2], 0xF0, .little);
    const opt = coff + 20;
    std.mem.writeInt(u16, buf[opt..][0..2], 0x20b, .little);
    const dir_off = opt + 112;
    std.mem.writeInt(u32, buf[dir_off + 32 ..][0..4], 0x300, .little);
    std.mem.writeInt(u32, buf[dir_off + 36 ..][0..4], 0x40, .little);

    const sections_off = opt + 0xF0;
    // .uname section
    @memcpy(buf[sections_off .. sections_off + 6], ".uname");
    std.mem.writeInt(u32, buf[sections_off + 16 ..][0..4], 48, .little);
    std.mem.writeInt(u32, buf[sections_off + 20 ..][0..4], 0x600, .little);
    const uname = "Linux version 6.8.0-test (builder@host) #1 SMP";
    @memcpy(buf[0x600 .. 0x600 + uname.len], uname);

    // .note.gnu.build-id section
    const note_sec = sections_off + 40;
    @memcpy(buf[note_sec .. note_sec + 18], ".note.gnu.build-id");
    std.mem.writeInt(u32, buf[note_sec + 16 ..][0..4], 24, .little);
    std.mem.writeInt(u32, buf[note_sec + 20 ..][0..4], 0x700, .little);
    const note = buf[0x700..];
    std.mem.writeInt(u32, note[0..4], 4, .little);
    std.mem.writeInt(u32, note[4..8], 8, .little);
    std.mem.writeInt(u32, note[8..12], 3, .little);
    @memcpy(note[12..16], "GNU\x00");
    @memcpy(note[16..24], &[_]u8{ 0xde, 0xad, 0xbe, 0xef, 0x01, 0x02, 0x03, 0x04 });

    const pe = (try parsePe(a, &buf)).?;
    try testing.expect(pe.signed);
    try testing.expectEqualStrings(uname, pe.uname.?);
    const id = pe.build_id.?;
    defer a.free(id);
    try testing.expectEqualStrings("deadbeef01020304", id);
}

test "pe without certificate table is unsigned" {
    const a = testing.allocator;
    var buf = [_]u8{0} ** 1024;
    buf[0] = 'M';
    buf[1] = 'Z';
    std.mem.writeInt(u32, buf[0x3c..][0..4], 0x80, .little);
    @memcpy(buf[0x80..0x84], "PE\x00\x00");
    std.mem.writeInt(u16, buf[0x86..][0..2], 0, .little);
    std.mem.writeInt(u16, buf[0x94..][0..2], 0xE0, .little);
    std.mem.writeInt(u16, buf[0x98..][0..2], 0x20b, .little);
    const pe = (try parsePe(a, &buf)).?;
    try testing.expect(!pe.signed);
}

test "elf note build id parsing" {
    const a = testing.allocator;
    var buf = [_]u8{0} ** 1024;
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2; // 64-bit
    buf[5] = 1; // little endian
    std.mem.writeInt(u64, buf[0x28..][0..8], 0x100, .little); // shoff
    std.mem.writeInt(u16, buf[0x3a..][0..2], 64, .little);
    std.mem.writeInt(u16, buf[0x3c..][0..2], 1, .little);

    const sh = 0x100;
    std.mem.writeInt(u32, buf[sh + 4 ..][0..4], 7, .little); // SHT_NOTE
    std.mem.writeInt(u64, buf[sh + 24 ..][0..8], 0x200, .little);
    std.mem.writeInt(u64, buf[sh + 32 ..][0..8], 24, .little);

    const note = buf[0x200..];
    std.mem.writeInt(u32, note[0..4], 4, .little);
    std.mem.writeInt(u32, note[4..8], 8, .little);
    std.mem.writeInt(u32, note[8..12], 3, .little);
    @memcpy(note[12..16], "GNU\x00");
    @memcpy(note[16..24], &[_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 });

    const id = (try parseElfBuildId(a, &buf)).?;
    defer a.free(id);
    try testing.expectEqualStrings("1122334455667788", id);
}
