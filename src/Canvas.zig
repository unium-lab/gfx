const std = @import("std");

const Color = @import("Color.zig");
const effects_zig = @import("effects.zig");
const Effect = effects_zig.Effect;
const max_shader_params = effects_zig.max_shader_params;
const Pass = effects_zig.Pass;
const Shader = effects_zig.Shader;
const ShaderSource = effects_zig.ShaderSource;
const geometry = @import("geometry.zig");
const Bounds = geometry.Bounds;
const Corners = geometry.Corners;
const Extent = geometry.Extent;
const image_zig = @import("image.zig");
const Image = image_zig.Image;
const ImageData = image_zig.ImageData;
const Picture = image_zig.Picture;
const Instance = @import("Instance.zig");
const layer_zig = @import("layer.zig");
const Composite = layer_zig.Composite;
const Layer = layer_zig.Layer;
const max_depth = layer_zig.max_depth;
const max_effects = layer_zig.max_effects;
const material_zig = @import("material.zig");
const Material = material_zig.Material;
const MaterialFill = material_zig.MaterialFill;
const MaterialPass = material_zig.MaterialPass;
const MaterialSource = material_zig.MaterialSource;
const shape = @import("shape.zig");
const Circle = shape.Circle;
const Rect = shape.Rect;
const Surface = @import("surface.zig").Surface;
const text_zig = @import("text.zig");
const Font = text_zig.Font;
const FontOptions = text_zig.FontOptions;
const Text = text_zig.Text;
const TextLayout = text_zig.Layout;
const TextStyle = text_zig.TextStyle;
const Typesetter = text_zig.Typesetter;
const Backend = @import("vk.zig").Backend;

pub const Error = Backend.Error || text_zig.Error;

const max_instances = 16384;
const max_layers = 1024;
const max_image_changes = 2048;
const max_passes = 1024;
// Each one doubles the room, so this is more than there can be.
const max_growths = 16;

pub const Options = struct {
    surface: Surface,
    // Has to outlive the canvas.
    texts: ?*Typesetter = null,
    // Shows what is behind the window through the parts left unpainted.
    transparent: bool = false,
};

pub const Frame = struct {
    width: u32,
    height: u32,
    scale: f32 = 1,
    background: Color = .black,
    time: f32 = 0,
    vsync: bool = true,
};

const nowhere: [4]f32 = .{
    std.math.inf(f32),
    std.math.inf(f32),
    -std.math.inf(f32),
    -std.math.inf(f32),
};

// Left, top, right, bottom in pixels, and the radii clockwise from the top left.
const Clip = struct {
    bounds: [4]f32,
    radii: [4]f32 = .{ 0, 0, 0, 0 },

    // Each corner of the result is rounded like the corner it shares with
    // `self` or `other`, and square where two edges only happen to cross.
    fn intersect(self: Clip, other: Clip) Clip {
        const bounds = overlap(self.bounds, other.bounds);
        // The horizontal and the vertical edge that meet at each corner.
        const edges = [4][2]usize{
            .{ 0, 1 },
            .{ 2, 1 },
            .{ 2, 3 },
            .{ 0, 3 },
        };
        var radii: [4]f32 = undefined;
        for (&radii, edges, 0..) |*radius, edge, corner| {
            radius.* = 0;

            for ([_]Clip{ self, other }) |source| {
                const x = source.bounds[edge[0]] == bounds[edge[0]];
                const y = source.bounds[edge[1]] == bounds[edge[1]];
                if (x and y) radius.* = @max(radius.*, source.radii[corner]);
            }
        }

        return .{
            .bounds = bounds,
            .radii = radii,
        };
    }
};

fn unite(a: [4]f32, b: [4]f32) [4]f32 {
    return .{
        @min(a[0], b[0]),
        @min(a[1], b[1]),
        @max(a[2], b[2]),
        @max(a[3], b[3]),
    };
}

fn overlap(a: [4]f32, b: [4]f32) [4]f32 {
    return .{
        @max(a[0], b[0]),
        @max(a[1], b[1]),
        @min(a[2], b[2]),
        @min(a[3], b[3]),
    };
}

fn isEmpty(bounds: [4]f32) bool {
    return bounds[2] <= bounds[0] or bounds[3] <= bounds[1];
}

const State = struct {
    x: f32,
    y: f32,
    clip: Clip,
    layer: usize,
    // A separate layer is moved, scaled or blurred after it is drawn, so
    // what lies outside its clip may still reach what is inside.
    cull: bool = true,
    bounds: [4]f32 = nowhere,

    fn hides(self: State, box: [4]f32) bool {
        if (!self.cull) return false;

        const clip = self.clip.bounds;

        return box[2] <= clip[0] or
            box[0] >= clip[2] or
            box[3] <= clip[1] or
            box[1] >= clip[3];
    }
};

const LayerRecord = struct {
    effects: [max_effects]Pass = undefined,
    effect_count: usize = 0,
    separate: bool,
    how: Composite,

    fn passes(self: *const LayerRecord) []const Pass {
        return self.effects[0..self.effect_count];
    }
};

const Command = struct {
    kind: Kind,
    index: usize,
    at: usize,

    const Kind = enum {
        growth,
        image,
        layer_begin,
        layer_end,
        material,
    };
};

const Spread = struct {
    blur: f32,
    reach: f32,
};

allocator: std.mem.Allocator,
backend: Backend,
texts: *Typesetter,
owns_texts: bool,
materials: std.AutoHashMapUnmanaged(Material, Spread) = .empty,
bound_image: u32 = 0,
image_changes: usize = 0,
scale: f32 = 1,

instances: []Instance = &.{},
instance_count: usize = 0,
growth_count: usize = 0,
layers: []LayerRecord,
layer_count: usize = 0,
commands: []Command,
command_count: usize = 0,
passes: []MaterialPass,
pass_count: usize = 0,
states: [max_depth]State = undefined,
depth: usize = 0,

const Canvas = @This();

pub fn init(allocator: std.mem.Allocator, options: Options) Error!Canvas {
    const layers = try allocator.alloc(LayerRecord, max_layers);
    errdefer allocator.free(layers);

    const command_count = max_layers * 2 + max_image_changes + max_passes + max_growths;
    const commands = try allocator.alloc(Command, command_count);
    errdefer allocator.free(commands);

    const passes = try allocator.alloc(MaterialPass, max_passes);
    errdefer allocator.free(passes);

    const owns_texts = options.texts == null;
    const texts = options.texts orelse try allocator.create(Typesetter);
    errdefer if (owns_texts) allocator.destroy(texts);
    if (owns_texts) texts.* = try .init(allocator);
    errdefer if (owns_texts) texts.deinit();

    return .{
        .allocator = allocator,
        .backend = try .init(
            allocator,
            options.surface,
            options.transparent,
        ),
        .texts = texts,
        .owns_texts = owns_texts,
        .layers = layers,
        .commands = commands,
        .passes = passes,
    };
}

pub fn deinit(self: *Canvas) void {
    self.materials.deinit(self.allocator);
    self.backend.deinit();

    if (self.owns_texts) {
        self.texts.deinit();
        self.allocator.destroy(self.texts);
    }

    self.allocator.free(self.passes);
    self.allocator.free(self.commands);
    self.allocator.free(self.layers);
}

pub fn begin(self: *Canvas, frame: Frame) void {
    self.scale = frame.scale;
    self.instance_count = 0;
    self.growth_count = 0;
    self.bound_image = 0;
    self.image_changes = 0;
    self.layer_count = 0;
    self.command_count = 0;
    self.pass_count = 0;
    self.depth = 0;
    self.states[0] = .{
        .x = 0,
        .y = 0,
        .clip = .{
            .bounds = .{
                0,
                0,
                @floatFromInt(frame.width),
                @floatFromInt(frame.height),
            },
        },
        .layer = 0,
    };

    const instances = self.backend.beginFrame(.{
        .width = frame.width,
        .height = frame.height,
        .background = vector(frame.background),
        .time = frame.time,
        .vsync = frame.vsync,
    });

    self.instances = instances[0..@min(instances.len, max_instances)];
}

pub fn end(self: *Canvas) Error!void {
    std.debug.assert(self.depth == 0);
    defer self.texts.endFrame();

    const backend = &self.backend;
    try backend.updateAtlas(&self.texts.glyphs.masks);
    try backend.updateAtlas(&self.texts.glyphs.colors);

    if (!try backend.start(self.instance_count)) return;
    errdefer backend.abandon();

    var replay: Replay = .{};
    for (self.commands[0..self.command_count]) |command|
        try self.replayCommand(&replay, command);

    replay.flush(backend, self.instance_count);
    try backend.finish();
}

const Replay = struct {
    drawn: usize = 0,
    bound: u32 = 0,
    // How many layers are open, counted from one that shows nothing.
    hidden: usize = 0,

    fn flush(self: *Replay, backend: *Backend, until: usize) void {
        if (self.hidden == 0)
            backend.draw(self.drawn, until - self.drawn, self.bound);

        self.drawn = until;
    }
};

fn replayCommand(
    self: *Canvas,
    replay: *Replay,
    command: Command,
) Error!void {
    const backend = &self.backend;
    switch (command.kind) {
        .growth => {
            replay.flush(backend, command.at);
            backend.bindInstances(command.index);
        },
        .image => {
            replay.flush(backend, command.at);
            replay.bound = @intCast(command.index);
        },
        .layer_begin => {
            const layer = &self.layers[command.index];
            if (!layer.separate) return;

            replay.flush(backend, command.at);

            if (replay.hidden > 0 or isEmpty(layer.how.region))
                replay.hidden += 1
            else
                try backend.beginLayer(layer.how, swapsImages(layer.passes()));
        },
        .layer_end => {
            const layer = &self.layers[command.index];
            if (!layer.separate) return;

            replay.flush(backend, command.at);

            if (replay.hidden > 0)
                replay.hidden -= 1
            else
                try backend.endLayer(layer.passes());
        },
        .material => {
            replay.flush(backend, command.at);
            if (replay.hidden > 0) return;

            const filled = self.passes[command.index];
            const spread = self.materials.get(filled.material).?;

            try backend.material(filled, .{ .sigma = spread.blur * self.scale });
        },
    }
}

pub fn createImage(self: *Canvas, data: ImageData) Error!Image {
    const size = @as(usize, data.width) * data.height * 4;
    std.debug.assert(data.pixels.len == size);

    const allocator = self.allocator;

    // Everything is blended with premultiplied alpha, so the image is
    // brought into that form once, here.
    const pixels = try allocator.alloc([4]u8, data.pixels.len / 4);
    defer allocator.free(pixels);

    const Channels = @Vector(4, u16);
    const half: Channels = @splat(127);
    const whole: Channels = @splat(255);

    for (pixels, std.mem.bytesAsSlice([4]u8, data.pixels)) |*pixel, straight| {
        const color: Channels = straight;
        const alpha: Channels = .{ color[3], color[3], color[3], 255 };
        const multiplied: @Vector(4, u8) = @intCast((color * alpha + half) / whole);

        pixel.* = multiplied;
    }

    const made = try self.backend.createImage(
        data.width,
        data.height,
        std.mem.sliceAsBytes(pixels),
    );

    return @fromBackingInt(made);
}

pub fn createShader(self: *Canvas, source: ShaderSource) Error!Shader {
    const made = try self.backend.createShader(.effect, source);

    return .{ .custom = @fromBackingInt(made) };
}

/// Not while a frame that runs the shader is still open.
pub fn destroyShader(self: *Canvas, handle: Shader) void {
    self.backend.destroyShader(@backingInt(handle.custom));
}

pub fn createMaterial(
    self: *Canvas,
    source: MaterialSource,
) Error!Material {
    const made = try self.backend.createShader(.material, .{
        .spirv = source.spirv,
        .entry = source.entry,
    });
    errdefer self.backend.destroyShader(made);

    const handle: Material = @fromBackingInt(made);
    try self.materials.put(self.allocator, handle, .{
        .blur = source.blur,
        .reach = source.reach,
    });

    return handle;
}

/// Not while a frame that uses the material is still open.
pub fn destroyMaterial(self: *Canvas, handle: Material) void {
    self.backend.destroyShader(@backingInt(handle));
    _ = self.materials.remove(handle);
}

/// Not while a frame that draws the image is still open.
pub fn destroyImage(self: *Canvas, handle: Image) void {
    self.backend.destroyImage(@backingInt(handle));
}

pub fn imageSize(self: *Canvas, handle: Image) Extent {
    return self.backend.imageSize(@backingInt(handle));
}

/// Whether something drawn at `box` now would be seen, so that work for
/// what is scrolled away can be left out.
pub fn shows(self: *const Canvas, box: Bounds) bool {
    const state = self.states[self.depth];
    const left = state.x + box.x * self.scale;
    const top = state.y + box.y * self.scale;

    return !state.hides(.{
        left,
        top,
        left + box.width * self.scale,
        top + box.height * self.scale,
    });
}

pub fn image(self: *Canvas, picture: Picture) void {
    const state = self.states[self.depth];
    const s = self.scale;
    const left = state.x + picture.x * s;
    const top = state.y + picture.y * s;
    const hidden = state.hides(.{
        left,
        top,
        left + picture.width * s,
        top + picture.height * s,
    });
    if (hidden or !self.hasRoom()) return;

    const size = self.imageSize(picture.image);

    if (size.width == 0 or
        picture.width <= 0 or
        picture.height <= 0) return;

    var box: Bounds = .{
        .x = picture.x,
        .y = picture.y,
        .width = picture.width,
        .height = picture.height,
    };
    var uv: [4]f32 = .{ 0, 0, 1, 1 };

    fit(picture, size, &box, &uv);

    if (!self.bindImage(@backingInt(picture.image))) return;

    const width = box.width * s;
    const height = box.height * s;

    self.add(.{
        .rect = .{
            state.x + box.x * s,
            state.y + box.y * s,
            width,
            height,
        },
        .fill = bytes(Color.white.alpha(picture.opacity)),
        .radii = self.pixelRadii(picture.corners, width, height),
        .border_color = bytes(picture.border.color),
        .clip = state.clip.bounds,
        .clip_radii = state.clip.radii,
        .border_width = picture.border.width * s,
        .uv = uv,
        .kind = .image,
    });
}

fn bindImage(self: *Canvas, backend: u32) bool {
    if (self.bound_image == backend) return true;

    if (self.image_changes == max_image_changes) {
        std.log.err(
            "canvas: more than {d} changes of image in one frame",
            .{max_image_changes},
        );

        return false;
    }
    self.image_changes += 1;
    self.bound_image = backend;
    self.record(.image, backend);

    return true;
}

pub fn loadFont(
    self: *Canvas,
    path: [:0]const u8,
    options: FontOptions,
) Error!Font {
    return self.texts.loadFont(path, options);
}

/// The canvas keeps the layout only while it is asked for every few frames,
/// so call this each frame rather than holding on to the result.
pub fn textLayout(
    self: *Canvas,
    string: []const u8,
    style: TextStyle,
) ?*TextLayout {
    return self.texts.cached(string, style, self.scale);
}

/// Create the layout again when the scale of the frame changes, or it is
/// drawn at the wrong size.
pub fn createTextLayout(
    self: *Canvas,
    string: []const u8,
    style: TextStyle,
) Error!*TextLayout {
    return self.texts.create(string, style, self.scale);
}

pub fn destroyTextLayout(self: *Canvas, layout: *TextLayout) void {
    self.texts.destroy(layout);
}

pub fn text(self: *Canvas, t: Text) void {
    const layout = t.layout;
    self.texts.prepare(layout);

    // Glyphs are drawn for whole pixels, so the layout starts on one.
    const state = self.states[self.depth];
    const left = @round(state.x + t.x * self.scale);
    const top = @round(state.y + t.y * self.scale);
    // A glyph may reach beyond the box of the layout by a little.
    const reach = layout.line_height;
    const hidden = state.hides(.{
        left - reach,
        top - reach,
        left + layout.width * self.scale + reach,
        top + layout.height * self.scale + reach,
    });
    if (hidden) return;

    const fill = bytes(t.color);

    for (layout.glyphs) |glyph| {
        const raster = glyph.image orelse continue;
        const x = left + glyph.x + raster.left;
        const y = top + glyph.y - raster.top;
        const width: f32 = @floatFromInt(raster.width);
        const height: f32 = @floatFromInt(raster.height);
        const atlas_x: f32 = @floatFromInt(raster.x);
        const atlas_y: f32 = @floatFromInt(raster.y);
        if (state.hides(.{ x, y, x + width, y + height })) continue;
        if (!self.hasRoom()) return;

        self.add(.{
            .rect = .{ x, y, width, height },
            .fill = fill,
            .clip = state.clip.bounds,
            .clip_radii = state.clip.radii,
            .uv = .{
                atlas_x,
                atlas_y,
                atlas_x + width,
                atlas_y + height,
            },
            .kind = raster.kind,
        });
    }
}

pub fn rect(self: *Canvas, r: Rect) void {
    const state = self.states[self.depth];
    const s = self.scale;
    const width = r.width * s;
    const height = r.height * s;
    const left = state.x + r.x * s;
    const top = state.y + r.y * s;
    const box: [4]f32 = .{ left, top, left + width, top + height };
    if (state.hides(box)) return;

    const corner_radii = self.pixelRadii(r.corners, width, height);
    // A material fills the shape from what is drawn so far, and the
    // border, if any, is drawn over it as a shape with nothing inside.
    var fill = bytes(r.color);

    if (r.material) |material| {
        self.fillWithMaterial(material, box, corner_radii, state);

        if (r.border.width <= 0) return;

        fill = .{ 0, 0, 0, 0 };
    }
    if (!self.hasRoom()) return;

    self.add(.{
        .rect = .{ left, top, width, height },
        .fill = fill,
        .radii = corner_radii,
        .border_color = bytes(r.border.color),
        .clip = state.clip.bounds,
        .clip_radii = state.clip.radii,
        .border_width = r.border.width * s,
    });
}

pub fn circle(self: *Canvas, c: Circle) void {
    self.rect(.{
        .x = c.x - c.radius,
        .y = c.y - c.radius,
        .width = c.radius * 2,
        .height = c.radius * 2,
        .color = c.color,
        .material = c.material,
        .corners = .all(c.radius),
        .border = c.border,
    });
}

fn pixelRadii(
    self: *const Canvas,
    corners: Corners,
    width: f32,
    height: f32,
) [4]f32 {
    const s = self.scale;
    const limit = @min(width, height) / 2;

    return .{
        @min(corners.top_left * s, limit),
        @min(corners.top_right * s, limit),
        @min(corners.bottom_right * s, limit),
        @min(corners.bottom_left * s, limit),
    };
}

fn fillWithMaterial(
    self: *Canvas,
    fill: MaterialFill,
    box: [4]f32,
    corner_radii: [4]f32,
    state: State,
) void {
    if (self.pass_count == max_passes) {
        std.log.err(
            "canvas: more than {d} shapes filled with a material in one frame",
            .{max_passes},
        );

        return;
    }
    const spread = self.materials.get(fill.material).?;

    // The backdrop reaches past the shape as far as the material reads
    // and the blur spreads, but not past the frame, on whole pixels.
    const reach = (spread.reach + spread.blur * 3) * self.scale + 1;
    const frame = self.states[0].clip.bounds;

    self.passes[self.pass_count] = .{
        .material = fill.material,
        .params = padded(fill.params),
        .rect = box,
        .radii = corner_radii,
        .clip = state.clip.bounds,
        .clip_radii = state.clip.radii,
        .region = .{
            @max(frame[0], @floor(box[0] - reach)),
            @max(frame[1], @floor(box[1] - reach)),
            @min(frame[2], @ceil(box[2] + reach)),
            @min(frame[3], @ceil(box[3] + reach)),
        },
        .scale = self.scale,
    };
    self.record(.material, self.pass_count);
    self.pass_count += 1;
    self.cover(box);
}

fn hasRoom(self: *Canvas) bool {
    return self.instance_count < self.instances.len or self.makeRoom();
}

fn makeRoom(self: *Canvas) bool {
    // Called this rarely, it must not cost the loops over shapes their registers.
    @branchHint(.cold);

    const count = self.instance_count;
    if (count < max_instances) {
        if (self.backend.growInstances()) |instances| {
            const limit = @min(instances.len, max_instances);
            self.instances = instances[0..limit];
            self.growth_count += 1;
            self.record(.growth, self.growth_count);

            return true;
        }
    }
    std.log.err("canvas: more than {d} shapes in one frame", .{count});

    return false;
}

fn add(self: *Canvas, instance: Instance) void {
    self.instances[self.instance_count] = instance;
    self.instance_count += 1;

    const box = instance.rect;

    self.cover(.{
        box[0],
        box[1],
        box[0] + box[2],
        box[1] + box[3],
    });
}

fn cover(self: *Canvas, box: [4]f32) void {
    const bounds = &self.states[self.depth].bounds;

    // One pixel around the box holds its antialiased edge.
    bounds.* = unite(bounds.*, .{
        box[0] - 1,
        box[1] - 1,
        box[2] + 1,
        box[3] + 1,
    });
}

pub fn push(self: *Canvas, layer: Layer) void {
    std.debug.assert(self.depth + 1 < max_depth);
    std.debug.assert(self.layer_count < max_layers);

    const parent = self.states[self.depth];
    const frame = self.states[0].clip;
    const s = self.scale;
    const x = parent.x + layer.x * s;
    const y = parent.y + layer.y * s;

    var own = frame;

    if (layer.clip) |clip| {
        const left = x + clip.x * s;
        const top = y + clip.y * s;
        const width = clip.width * s;
        const height = clip.height * s;

        own = .{
            .bounds = .{
                left,
                top,
                left + width,
                top + height,
            },
            .radii = self.pixelRadii(layer.corners, width, height),
        };
    }

    const separate = layer.opacity < 1 or
        layer.scale != 1 or
        layer.rotation != 0;
    const record_index = self.layer_count;

    self.layers[record_index] = .{
        .separate = separate,
        .how = .{
            .region = nowhere,
            .clip = own.bounds,
            .clip_radii = own.radii,
            .outer_clip = parent.clip.bounds,
            .outer_clip_radii = parent.clip.radii,
            .opacity = layer.opacity,
            .scale = layer.scale,
            .rotation = layer.rotation,
            .origin = .{
                x + layer.origin.x * s,
                y + layer.origin.y * s,
            },
        },
    };
    self.layer_count += 1;
    self.record(.layer_begin, record_index);

    self.depth += 1;
    self.states[self.depth] = .{
        .x = x,
        .y = y,
        // A separate layer is clipped when it is laid over the rest, so
        // nothing inside it has to be.
        .clip = if (separate) frame else parent.clip.intersect(own),
        .layer = record_index,
        .cull = parent.cull and !separate,
    };
}

pub fn pop(self: *Canvas) void {
    std.debug.assert(self.depth > 0);

    const state = self.states[self.depth];
    const layer = &self.layers[state.layer];

    self.record(.layer_end, state.layer);
    self.depth -= 1;

    const parent = &self.states[self.depth];
    if (!layer.separate) {
        parent.bounds = unite(parent.bounds, state.bounds);

        return;
    }

    const how = &layer.how;
    how.region = self.regionOf(layer.passes(), state.bounds);

    if (isEmpty(how.region)) return;

    const shown = how.bounds(overlap(how.region, how.clip));
    parent.bounds = unite(parent.bounds, overlap(shown, how.outer_clip));
}

fn regionOf(
    self: *Canvas,
    effects: []const Pass,
    bounds: [4]f32,
) [4]f32 {
    const frame = self.states[0].clip.bounds;
    // A shader can put a color anywhere.
    if (runsShader(effects)) return frame;
    if (isEmpty(bounds)) return nowhere;

    var spread: f32 = 0;
    var grid: f32 = 1;

    for (effects) |pass| {
        if (pass != .blur) continue;

        spread += pass.blur.sigma * 3;

        const gathered: f32 = @floatFromInt(pass.blur.grid());
        grid = @max(grid, gathered);
    }

    // A blur gathers a grid of pixels into one, so the region starts on the
    // grid. Otherwise the blur flickers as the region moves.
    return overlap(frame, .{
        @floor((bounds[0] - spread) / grid) * grid,
        @floor((bounds[1] - spread) / grid) * grid,
        @ceil((bounds[2] + spread) / grid) * grid,
        @ceil((bounds[3] + spread) / grid) * grid,
    });
}

/// Before drawing into the layer of the innermost `push`.
pub fn effect(self: *Canvas, added: Effect) void {
    std.debug.assert(self.depth > 0);

    const state = &self.states[self.depth];
    const layer = &self.layers[state.layer];
    std.debug.assert(layer.effect_count < max_effects);
    layer.effects[layer.effect_count] = switch (added.shader) {
        .adjust => |options| .{ .adjust = options.matrix() },
        .blur => |options| .{
            .blur = .{ .sigma = options.sigma * self.scale },
        },
        .custom => |handle| shader: {
            std.debug.assert(self.backend.hasShader(@backingInt(handle)));

            break :shader .{
                .shader = .{
                    .shader = handle,
                    .params = padded(added.params),
                },
            };
        },
    };
    layer.effect_count += 1;

    layer.separate = true;
    state.clip = self.states[0].clip;
    state.cull = false;
}

fn record(self: *Canvas, kind: Command.Kind, index: usize) void {
    self.commands[self.command_count] = .{
        .kind = kind,
        .index = index,
        .at = self.instance_count,
    };
    self.command_count += 1;
}

fn fit(picture: Picture, size: Extent, box: *Bounds, uv: *[4]f32) void {
    const image_ratio = size.width / size.height;
    const box_ratio = picture.width / picture.height;

    switch (picture.fit) {
        .fill => {},
        .contain => if (image_ratio > box_ratio) {
            box.height = picture.width / image_ratio;
            box.y += (picture.height - box.height) / 2;
        } else {
            box.width = picture.height * image_ratio;
            box.x += (picture.width - box.width) / 2;
        },
        .cover => if (image_ratio > box_ratio) {
            const shown = box_ratio / image_ratio;
            uv[0] = (1 - shown) / 2;
            uv[2] = 1 - uv[0];
        } else {
            const shown = image_ratio / box_ratio;
            uv[1] = (1 - shown) / 2;
            uv[3] = 1 - uv[1];
        },
    }
}

fn swapsImages(effects: []const Pass) bool {
    for (effects) |pass|
        if (pass != .blur) return true;

    return false;
}

fn runsShader(effects: []const Pass) bool {
    for (effects) |pass|
        if (pass == .shader) return true;

    return false;
}

fn padded(params: []const [4]f32) [max_shader_params][4]f32 {
    var all: [max_shader_params][4]f32 = @splat(.{ 0, 0, 0, 0 });
    const count = @min(params.len, all.len);

    @memcpy(all[0..count], params[0..count]);

    return all;
}

fn bytes(color: Color) [4]u8 {
    return .{
        color.r,
        color.g,
        color.b,
        color.a,
    };
}

fn vector(color: Color) [4]f32 {
    return .{
        @as(f32, @floatFromInt(color.r)) / 255.0,
        @as(f32, @floatFromInt(color.g)) / 255.0,
        @as(f32, @floatFromInt(color.b)) / 255.0,
        @as(f32, @floatFromInt(color.a)) / 255.0,
    };
}
