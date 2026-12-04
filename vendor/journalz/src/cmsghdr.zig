const std = @import("std");

// "Borrowed" from https://github.com/tupleapp/tuple-launch/blob/master/cmsghdr.zig

pub fn ControlMessage(comptime T: type) type {
    const Header = extern struct {
        len: usize,
        level: c_int,
        type: c_int,
    };

    const data_align = @sizeOf(usize);
    const data_offset = std.mem.alignForward(usize, @sizeOf(Header), data_align);

    return extern struct {
        const Self = @This();

        bytes: [data_offset + @sizeOf(T)]u8 align(@alignOf(Header)),

        pub fn init(
            level: c_int,
            @"type": c_int,
            value: T,
        ) Self {
            var self: Self = undefined;
            self.header().* = .{
                .len = data_offset + @sizeOf(T),
                .level = level,
                .type = @"type",
            };
            self.data().* = value;
            return self;
        }

        /// Return a pointer to the header.
        pub fn header(self: *Self) *Header {
            return @as(*Header, @ptrCast(self));
        }

        /// Return a pointer to the data.
        pub fn data(self: *Self) *T {
            return @as(*T, @ptrCast(@alignCast(self.bytes[data_offset..])));
        }

        pub fn size(_: *const Self) u32 {
            return @sizeOf(Self);
        }
    };
}
