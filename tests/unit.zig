const std = @import("std");

test {
    std.testing.refAllDecls(@import("../src/util/errors.zig"));
    std.testing.refAllDecls(@import("../src/util/fs.zig"));
    std.testing.refAllDecls(@import("../src/util/version.zig"));
    _ = @import("../src/state/roots.zig");
    _ = @import("../src/state/errors.zig");
    _ = @import("../src/state/taint.zig");
    _ = @import("../src/state/image.zig");
}
