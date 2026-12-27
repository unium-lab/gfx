const std = @import("std");

brightness: f32 = 1,
contrast: f32 = 1,
/// In radians.
hue: f32 = 0,
saturation: f32 = 1,

const Adjust = @This();

const luma = [3]f32{ 0.213, 0.715, 0.072 };

// Added by the sine of the hue. The rows leave the luma as it is.
const turned = [3][3]f32{
    .{ -0.213, -0.715, 0.928 },
    .{ 0.143, 0.140, -0.283 },
    .{ -0.787, 0.715, 0.072 },
};

/// The rows of the matrix that takes a premultiplied color to the adjusted one.
/// The hue is turned first, then come the saturation, the contrast and the brightness.
pub fn matrix(self: Adjust) [4][4]f32 {
    const cos = @cos(self.hue);
    const sin = @sin(self.hue);
    const gain = self.contrast * self.brightness;
    const lift = (1 - self.contrast) / 2 * self.brightness;

    var rows: [4][4]f32 = undefined;
    for (rows[0..3], turned, 0..) |*row, turn, channel| {
        for (row[0..3], turn, luma, 0..) |*cell, side, weight, source| {
            const kept: f32 = if (channel == source) 1 else 0;
            const color = cos * (kept - weight) + sin * side;

            cell.* = (weight + self.saturation * color) * gain;
        }
        row[3] = lift;
    }
    rows[3] = .{ 0, 0, 0, 1 };

    return rows;
}

fn expectAdjusted(expected: [4]f32, options: Adjust, color: [4]f32) !void {
    for (options.matrix(), expected) |row, channel| {
        var sum: f32 = 0;
        for (row, color) |cell, value| sum += cell * value;

        try std.testing.expectApproxEqAbs(channel, sum, 0.001);
    }
}

test "a color stays as it is by default and after a full turn of the hue" {
    const color = [4]f32{ 0.1, 0.4, 0.3, 0.5 };

    try expectAdjusted(color, .{}, color);
    try expectAdjusted(color, .{ .hue = std.math.tau }, color);
}

test "a color without saturation is gray and keeps its luma" {
    const gray = [4]f32{ 0.213, 0.213, 0.213, 1 };

    try expectAdjusted(gray, .{ .saturation = 0 }, .{ 1, 0, 0, 1 });
    try expectAdjusted(gray, .{
        .hue = 2,
        .saturation = 0,
    }, .{ 1, 0, 0, 1 });
}

test "brightness scales a color and contrast moves it away from the middle" {
    try expectAdjusted(.{ 0.4, 0.2, 0.1, 1 }, .{ .brightness = 0.5 }, .{ 0.8, 0.4, 0.2, 1 });
    try expectAdjusted(.{ 0.9, 0.5, 0.1, 1 }, .{ .contrast = 2 }, .{ 0.7, 0.5, 0.3, 1 });
}

test "nothing appears where a layer is transparent" {
    try expectAdjusted(.{ 0, 0, 0, 0 }, .{
        .brightness = 2,
        .contrast = 0,
    }, .{ 0, 0, 0, 0 });
}
