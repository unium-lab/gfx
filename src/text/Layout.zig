const std = @import("std");

const Raster = @import("Glyphs.zig").Raster;
const text = @import("../text.zig");
const Caret = text.Caret;
const Font = text.Font;
const Variant = @import("Fonts.zig").Variant;

pub const Glyph = struct {
    x: f32,
    y: f32,
    font: Font,
    variant: Variant,
    id: u32,
    // Nothing to draw, or no room in the atlas until the next frame.
    image: ?Raster,
};

pub const Stop = struct {
    byte: u32,
    x: f32,
};

pub const Line = struct {
    top: f32,
    first_stop: u32,
    end_stop: u32,
};

width: f32,
height: f32,
// A layout drawn at another scale than this comes out at the wrong size.
scale: f32,

glyphs: []Glyph,
lines: []Line,
stops: []Stop,
line_height: f32,
// 26.6 fixed point.
size: i32,
generation: u32,
last_used: u32 = 0,

const Layout = @This();

pub fn lineCount(self: *const Layout) usize {
    return self.lines.len;
}

pub fn indexAt(self: *const Layout, x: f32, y: f32) usize {
    const row = @floor(y * self.scale / self.line_height);
    const last: f32 = @floatFromInt(self.lines.len - 1);
    const clamped = std.math.clamp(row, 0, last);
    const line = self.lines[@intFromFloat(clamped)];

    const target = x * self.scale;
    var best = self.stops[line.first_stop];

    for (self.stops[line.first_stop..line.end_stop]) |stop| {
        if (@abs(stop.x - target) < @abs(best.x - target)) best = stop;
    }

    return best.byte;
}

pub fn caret(self: *const Layout, index: usize) Caret {
    // A line break offers the same byte twice, at the end of one line
    // and at the start of the next. The later one wins.
    var found_line = self.lines[0];
    var found = self.stops[0];

    for (self.lines) |line| {
        stops: for (self.stops[line.first_stop..line.end_stop]) |stop| {
            if (stop.byte > index) continue :stops;

            found = stop;
            found_line = line;
        }
    }

    return .{
        .x = found.x / self.scale,
        .y = found_line.top / self.scale,
        .height = self.line_height / self.scale,
    };
}
