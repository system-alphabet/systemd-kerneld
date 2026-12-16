const std = @import("std");

/// RFC 3339 UTC timestamp for a microsecond epoch value.
pub fn formatUsec(buf: []u8, usec: i64) []const u8 {
    const secs: u64 = if (usec > 0) @intCast(@divTrunc(usec, std.time.us_per_s)) else 0;
    const epoch = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch "1970-01-01T00:00:00Z";
}

test "timestamp formatting" {
    var buf: [32]u8 = undefined;
    const text = formatUsec(&buf, 0);
    try std.testing.expectEqualStrings("1970-01-01T00:00:00Z", text);
}
