pub const Adjust = @import("effects/Adjust.zig");
pub const Blur = @import("effects/Blur.zig");

pub const max_shader_params = 4;

pub const Shader = union(enum) {
    adjust: Adjust,
    blur: Blur,
    custom: Custom,

    pub const Custom = enum(u32) { _ };
};

/// The fragment stage of a Vulkan 1.3 SPIR-V shader, starting at `entry`.
pub const ShaderSource = struct {
    spirv: []const u32,
    entry: [:0]const u8 = "main",
};

pub const Effect = struct {
    shader: Shader,
    params: []const [4]f32 = &.{},
};

pub fn adjust(options: Adjust) Effect {
    return .{ .shader = .{ .adjust = options } };
}

pub fn blur(options: Blur) Effect {
    return .{ .shader = .{ .blur = options } };
}

pub const Pass = union(enum) {
    adjust: [4][4]f32,
    blur: Blur,
    shader: struct {
        shader: Shader.Custom,
        params: [max_shader_params][4]f32,
    },
};
