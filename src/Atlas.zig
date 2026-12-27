//! Shelf packing wastes little here: glyphs of one size are close in height.

const std = @import("std");

pub const Kind = enum {
    // Premultiplied alpha.
    color,
    mask,
};

/// How far the atlas was filled at some moment.
pub const Mark = struct {
    generation: u32,
    x: u32,
    y: u32,
};

pub const Rows = struct {
    first: u32,
    end: u32,
};

pub const Slot = struct {
    x: u32,
    y: u32,
};

allocator: std.mem.Allocator,
kind: Kind,
pixels: []u8,
width: u32,
height: u32,
max_height: u32,

shelf_x: u32 = gap,
shelf_y: u32 = gap,
shelf_height: u32 = 0,
generation: u32 = 0,

const Atlas = @This();

// Sampling just outside one image never reads its neighbour.
const gap = 1;

pub const Options = struct {
    kind: Kind,
    width: u32,
    height: u32,
    max_height: u32,
};

pub fn init(
    allocator: std.mem.Allocator,
    options: Options,
) std.mem.Allocator.Error!Atlas {
    const size = options.width * options.height * stride(options.kind);
    const pixels = try allocator.alloc(u8, size);

    @memset(pixels, 0);

    return .{
        .allocator = allocator,
        .kind = options.kind,
        .pixels = pixels,
        .width = options.width,
        .height = options.height,
        .max_height = options.max_height,
    };
}

pub fn deinit(self: *Atlas) void {
    self.allocator.free(self.pixels);
}

pub fn add(
    self: *Atlas,
    source: [*]const u8,
    width: u32,
    rows: u32,
    pitch: usize,
) error{ AtlasFull, GlyphTooLarge }!Slot {
    const too_wide = width + gap * 2 > self.width;
    const too_tall = rows + gap * 2 > self.max_height;
    if (too_wide or too_tall) return error.GlyphTooLarge;

    if (self.shelf_x + width + gap > self.width) {
        self.shelf_y += self.shelf_height + gap;
        self.shelf_x = gap;
        self.shelf_height = 0;
    }

    while (self.shelf_y + rows + gap > self.height)
        if (!self.grow()) return error.AtlasFull;

    const bytes = stride(self.kind);
    const slot: Slot = .{
        .x = self.shelf_x,
        .y = self.shelf_y,
    };

    for (0..rows) |row| {
        const from = source[row * pitch ..][0 .. width * bytes];
        const start = ((slot.y + row) * self.width + slot.x) * bytes;

        @memcpy(self.pixels[start..][0 .. width * bytes], from);
    }

    self.shelf_x += width + gap;
    self.shelf_height = @max(self.shelf_height, rows);

    return slot;
}

/// Every slot handed out before is void.
pub fn clear(self: *Atlas) void {
    @memset(self.pixels, 0);
    self.shelf_x = gap;
    self.shelf_y = gap;
    self.shelf_height = 0;
    self.generation +%= 1;
}

pub fn mark(self: *const Atlas) Mark {
    return .{
        .generation = self.generation,
        .x = self.shelf_x,
        .y = self.shelf_y,
    };
}

/// Null when nothing changed.
pub fn changedSince(self: *const Atlas, seen: ?Mark) ?Rows {
    const before = seen orelse return self.allRows();
    if (before.generation != self.generation) return self.allRows();
    if (before.x == self.shelf_x and before.y == self.shelf_y) return null;

    // Shelves fill from the top down, so nothing above the one that was
    // being filled has changed.
    return .{
        .first = before.y,
        .end = self.shelf_y + self.shelf_height,
    };
}

fn allRows(self: *const Atlas) Rows {
    return .{
        .first = 0,
        .end = self.height,
    };
}

// Only the height grows, so the slots handed out before stay where
// they are.
fn grow(self: *Atlas) bool {
    if (self.height >= self.max_height) return false;

    const height = @min(self.height * 2, self.max_height);
    const bytes = self.width * stride(self.kind);
    const pixels = self.allocator.realloc(
        self.pixels,
        height * bytes,
    ) catch return false;

    @memset(pixels[self.height * bytes ..], 0);
    self.pixels = pixels;
    self.height = height;

    return true;
}

pub fn stride(kind: Kind) u32 {
    return switch (kind) {
        .color => 4,
        .mask => 1,
    };
}

test "everyone who shares an atlas sees each change" {
    var atlas: Atlas = try .init(std.testing.allocator, .{
        .kind = .mask,
        .width = 16,
        .height = 16,
        .max_height = 16,
    });
    defer atlas.deinit();

    const pixels: [16]u8 = @splat(255);
    const all: Rows = .{
        .first = 0,
        .end = 16,
    };
    try std.testing.expectEqual(all, atlas.changedSince(null));

    const seen = atlas.mark();
    try std.testing.expectEqual(null, atlas.changedSince(seen));

    const slot = try atlas.add(&pixels, 4, 4, 4);
    const added: Rows = .{
        .first = slot.y,
        .end = slot.y + 4,
    };
    for (0..2) |_|
        try std.testing.expectEqual(added, atlas.changedSince(seen));

    // Filled again to the same place, but with other images.
    const filled = atlas.mark();
    atlas.clear();
    _ = try atlas.add(&pixels, 4, 4, 4);
    for (0..2) |_|
        try std.testing.expectEqual(all, atlas.changedSince(filled));
}
