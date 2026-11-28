/// the bits of `value`, zero-extended.
pub inline fn toU64(value: anytype) u64 {
    const T = @TypeOf(value);
    if (T == comptime_int) return value;
    return @as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(value));
}

/// the low `@bitSizeOf(T)` bits of `raw`, as a `T`
pub inline fn fromU64(comptime T: type, raw: u64) T {
    return @bitCast(@as(@Int(.unsigned, @bitSizeOf(T)), @truncate(raw)));
}

test toU64 {
    const std = @import("std");
    const S = packed struct(u32) { a: u8, b: u24 };
    try std.testing.expectEqual(0x1122_3344, toU64(S{ .a = 0x44, .b = 0x112233 }));
    try std.testing.expectEqual(0xffff_ffff_ffff_ffff, toU64(@as(i64, -1)));
    try std.testing.expectEqual(0xffff, toU64(@as(i16, -1)));
    try std.testing.expectEqual(1, toU64(true));
    try std.testing.expectEqual(7, toU64(7));
    try std.testing.expectEqual(0xffff_ffff, toU64(std.math.maxInt(u32)));
}

test fromU64 {
    const std = @import("std");
    const S = packed struct(u32) { a: u8, b: u24 };
    const s = fromU64(S, 0xdead_1122_3344);
    try std.testing.expectEqual(0x44, s.a);
    try std.testing.expectEqual(0x112233, s.b);
    try std.testing.expectEqual(@as(u64, 0xdead_1122_3344), fromU64(u64, 0xdead_1122_3344));
}
