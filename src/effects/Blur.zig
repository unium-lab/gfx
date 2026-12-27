const std = @import("std");

sigma: f32,

const Blur = @This();

/// Dual Kawase: every pass down halves the image while averaging neighbours,
/// every pass up doubles it again.
pub const max_passes = 8;

pub const Plan = struct {
    passes: usize,
    offset: f32,
    // Below the weakest blur one pass can produce, the blurred image is
    // mixed with the sharp one by this amount instead.
    mix: f32,
};

// Measured in a simulation: n passes with offset o blur by sigma² = base[n - 1]
// + gain[n - 1] · o². The last two are extrapolated.
const base = [max_passes]f32{
    0.98,
    5.5,
    23.2,
    93.2,
    375.0,
    1504.0,
    6016.0,
    24064.0,
};
const gain = [max_passes]f32{
    1.47,
    7.17,
    30.1,
    121.9,
    488.8,
    1956.0,
    7824.0,
    31296.0,
};
// Below this offset the result depends on where the content sits relative
// to the shrunken pixel grid, which shows up as shimmer when things move.
const min_offset = 1.2;
const max_offset = 4.0;

pub fn plan(self: Blur, shortest_side: u32) Plan {
    const sigma = self.sigma;
    var limit: usize = 0;
    while (limit < max_passes and halves(shortest_side, limit + 1))
        limit += 1;

    if (limit == 0 or sigma < 0.05) {
        return .{
            .passes = 0,
            .offset = 0,
            .mix = 0,
        };
    }

    const variance = sigma * sigma;
    const least = min_offset * min_offset;
    var passes: usize = 1;
    while (passes < limit and variance >= base[passes] + gain[passes] * least)
        passes += 1;

    const weakest = base[passes - 1];
    if (variance < weakest) {
        return .{
            .passes = passes,
            .offset = 0,
            .mix = variance / weakest,
        };
    }

    const offset = @sqrt((variance - weakest) / gain[passes - 1]);

    return .{
        .passes = passes,
        .offset = @min(offset, max_offset),
        .mix = 1,
    };
}

pub fn grid(self: Blur) u32 {
    const passes = self.plan(std.math.maxInt(u32)).passes;

    return @as(u32, 1) << @intCast(passes);
}

fn halves(side: u32, times: usize) bool {
    return (side >> @as(u5, @intCast(times))) >= 2;
}

test "a stronger blur takes more passes and a small image limits them" {
    const weak: Blur = .{ .sigma = 2 };
    const strong: Blur = .{ .sigma = 20 };
    const none: Blur = .{ .sigma = 0 };

    try std.testing.expect(weak.plan(1024).passes < strong.plan(1024).passes);
    try std.testing.expect(strong.plan(8).passes < strong.plan(1024).passes);
    try std.testing.expectEqual(0, none.plan(1024).passes);
    try std.testing.expectEqual(1, none.grid());
}
