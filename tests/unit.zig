const std = @import("std");

test {
    std.testing.refAllDecls(@import("../src/lib/util/errors.zig"));
    std.testing.refAllDecls(@import("../src/lib/util/fs.zig"));
    std.testing.refAllDecls(@import("../src/lib/util/version.zig"));
    _ = @import("../src/systemd-kerneld/state/roots.zig");
    _ = @import("../src/systemd-kerneld/state/errors.zig");
    _ = @import("../src/systemd-kerneld/state/taint.zig");
    _ = @import("../src/systemd-kerneld/state/image.zig");
}
