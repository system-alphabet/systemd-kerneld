const std = @import("std");

/// The ten detection reasons allowed by the interface contract. When a probe
/// fails it returns one of these as a Zig error name; the name is exposed
/// verbatim on the wire.
pub const Reason = enum {
    not_supported,
    permission_denied,
    not_applicable_in_environment,
    data_absent,
    bootloader_unrecognized,
    capability_absent,
    container_restricted,
    virtualization_restricted,
    probe_failed,
    data_inconsistent,
};

pub const names = blk: {
    var result: [std.meta.fields(Reason).len][]const u8 = undefined;
    for (std.meta.fields(Reason), 0..) |field, i| {
        result[i] = field.name;
    }
    break :blk result;
};

pub fn isKnown(reason: []const u8) bool {
    inline for (names) |name| {
        if (std.mem.eql(u8, reason, name)) return true;
    }
    return false;
}

/// Map an arbitrary error to a detection reason. Probe errors that already use
/// one of the ten names keep that name; everything else is a probe failure.
pub fn forError(err: anyerror) []const u8 {
    const name = @errorName(err);
    if (isKnown(name)) return name;
    return "probe_failed";
}

/// Translate filesystem errors into the detection vocabulary.
pub fn fromFsError(err: anyerror) anyerror {
    return switch (err) {
        error.AccessDenied => error.permission_denied,
        error.FileNotFound, error.NotDir, error.IsDir => error.data_absent,
        error.OutOfMemory => error.OutOfMemory,
        error.NetworkUnreachable => error.probe_failed,
        else => error.probe_failed,
    };
}
