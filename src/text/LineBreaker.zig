const std = @import("std");
const xenoglyph = @import("xenoglyph");

const Request = @import("Request.zig");
const Shaper = @import("Shaper.zig");
const endPen = Shaper.endPen;
const Shaped = Shaper.Shaped;

pub const Draft = struct {
    first: usize,
    end: usize,
    origin: f32,
    ink: f32,
};

const Break = enum {
    chance,
    must,
    none,
};

const Chance = struct {
    index: usize,
    pen: f32,
    ink: f32,
};

allocator: std.mem.Allocator,
breaks: std.ArrayList(Break) = .empty,
drafts: std.ArrayList(Draft) = .empty,

const LineBreaker = @This();

pub fn deinit(self: *LineBreaker) void {
    self.breaks.deinit(self.allocator);
    self.drafts.deinit(self.allocator);
}

/// The result stays valid until the next call.
pub fn split(
    self: *LineBreaker,
    string: []const u8,
    shaped: []const Shaped,
    request: Request,
) std.mem.Allocator.Error![]const Draft {
    const allocator = self.allocator;

    self.drafts.clearRetainingCapacity();
    try self.breaks.resize(allocator, string.len);

    const breaks = self.breaks.items;
    markBreaks(breaks, string);

    var chance: ?Chance = null;
    var first: usize = 0;
    var origin: f32 = 0;
    var ink: f32 = 0;

    var index: usize = 0;
    while (index < shaped.len) {
        const cluster = shaped[index].cluster;
        var end = index + 1;
        while (end < shaped.len and shaped[end].cluster == cluster)
            end += 1;

        const next_byte = if (end < shaped.len)
            shaped[end].cluster
        else
            string.len;
        const after = shaped[end - 1].pen + shaped[end - 1].advance;
        const blank = isBlank(string[cluster..]);

        // Blanks may hang past the edge; they are not seen there.
        if (request.width) |limit| {
            const overflows = after - origin > limit and index > first;
            if (!blank and overflows) {
                const cut: Chance = chance orelse .{
                    .index = index,
                    .pen = shaped[index].pen,
                    .ink = ink,
                };

                try self.drafts.append(allocator, .{
                    .first = first,
                    .end = cut.index,
                    .origin = origin,
                    .ink = @min(cut.ink, cut.pen),
                });
                first = cut.index;
                origin = cut.pen;
                ink = @max(ink, origin);
                chance = null;
                // Looked at again: what moved to the new line may be
                // too long for it as well.
                continue;
            }
        }

        if (!blank) ink = after - request.tracking;

        const verdict = breaks[next_byte - 1];
        if (verdict == .must and next_byte < string.len) {
            try self.drafts.append(allocator, .{
                .first = first,
                .end = end,
                .origin = origin,
                .ink = ink,
            });
            first = end;
            origin = after;
            ink = after;
            chance = null;
        } else if (verdict == .chance) {
            chance = .{
                .index = end,
                .pen = after,
                .ink = ink,
            };
        }

        index = end;
    }

    const end_pen = endPen(shaped);

    try self.drafts.append(allocator, .{
        .first = first,
        .end = shaped.len,
        .origin = origin,
        .ink = @max(ink, origin),
    });

    // A line feed at the very end opens a line for the caret to go to.
    if (string.len > 0 and string[string.len - 1] == '\n') {
        try self.drafts.append(allocator, .{
            .first = shaped.len,
            .end = shaped.len,
            .origin = end_pen,
            .ink = end_pen,
        });
    }

    return self.drafts.items;
}

fn markBreaks(breaks: []Break, string: []const u8) void {
    @memset(breaks, .none);

    var segments = xenoglyph.line.iterate(string);
    while (segments.nextBreak()) |segment|
        breaks[segment.span.end.raw() - 1] = if (segment.mandatory) .must else .chance;
}

fn isBlank(bytes: []const u8) bool {
    return switch (bytes[0]) {
        ' ', '\t', '\n', '\r' => true,
        else => std.mem.startsWith(u8, bytes, "\u{3000}"),
    };
}

test "a line breaks between words and never before a small kana" {
    const string = "a b\nニャー";
    var breaks: [string.len]Break = undefined;
    markBreaks(&breaks, string);

    var expected: [string.len]Break = @splat(.none);
    expected[1] = .chance;
    expected[3] = .must;
    expected[string.len - 1] = .chance;
    try std.testing.expectEqualSlices(Break, &expected, &breaks);
}

test "text that is empty or not UTF-8 is marked without failing" {
    markBreaks(&.{}, "");

    const string = "a\xff \xe3\x83";
    var breaks: [string.len]Break = undefined;
    markBreaks(&breaks, string);
    try std.testing.expectEqual(.chance, breaks[2]);
}
