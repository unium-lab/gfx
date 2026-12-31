const std = @import("std");
const vk = @import("vulkan");

const Gpu = @import("Gpu.zig");
const Slot = @import("frame.zig").Slot;

pub const Error = Gpu.Error ||
    vk.DeviceProxy.CreateImageError ||
    vk.DeviceProxy.BindImageMemoryError ||
    vk.DeviceProxy.CreateImageViewError ||
    vk.DeviceProxy.TransitionImageLayoutEXTError ||
    vk.DeviceProxy.CopyMemoryToImageEXTError ||
    vk.DeviceProxy.CreateBufferError ||
    vk.DeviceProxy.BindBufferMemoryError ||
    vk.DeviceProxy.MapMemoryError ||
    vk.DeviceProxy.CreateCommandPoolError ||
    vk.DeviceProxy.AllocateCommandBuffersError ||
    vk.DeviceProxy.BeginCommandBufferError ||
    vk.DeviceProxy.EndCommandBufferError ||
    vk.DeviceProxy.QueueSubmit2Error ||
    vk.DeviceProxy.QueueWaitIdleError;

pub const Layout = enum {
    attachment,
    present,
    sampled,
    undefined,

    const State = struct {
        layout: vk.ImageLayout,
        stage: vk.PipelineStageFlags2,
        access: vk.AccessFlags2,
    };

    fn state(self: Layout) State {
        return switch (self) {
            // The stage is the one the frame waits for the image at.
            .undefined => .{
                .layout = .undefined,
                .stage = .{ .color_attachment_output = true },
                .access = .{},
            },
            .attachment => .{
                .layout = .color_attachment_optimal,
                .stage = .{ .color_attachment_output = true },
                .access = .{
                    .color_attachment_read = true,
                    .color_attachment_write = true,
                },
            },
            .sampled => .{
                .layout = .shader_read_only_optimal,
                .stage = .{ .fragment_shader = true },
                .access = .{ .shader_read = true },
            },
            .present => .{
                .layout = .present_src_khr,
                .stage = .{},
                .access = .{},
            },
        };
    }
};

pub const Image = struct {
    handle: vk.Image = .null,
    view: vk.ImageView = .null,
    memory: vk.DeviceMemory = .null,
    width: u32 = 0,
    height: u32 = 0,
    level: u32 = 0,
    layout: Layout = .undefined,

    pub const Options = struct {
        width: u32,
        height: u32,
        format: vk.Format,
        usage: vk.ImageUsageFlags,
        levels: u32 = 1,
    };

    pub fn create(gpu: *Gpu, options: Options) Error!Image {
        var self: Image = .{
            .width = options.width,
            .height = options.height,
        };
        errdefer self.destroy(gpu);

        self.handle = try gpu.device.createImage(&.{
            .image_type = .@"2d",
            .format = options.format,
            .extent = .{
                .width = options.width,
                .height = options.height,
                .depth = 1,
            },
            .mip_levels = options.levels,
            .array_layers = 1,
            .samples = .{ .@"1" = true },
            .tiling = .optimal,
            .usage = options.usage,
            .sharing_mode = .exclusive,
            .initial_layout = .undefined,
        }, null);
        self.memory = try gpu.allocate(
            gpu.device.getImageMemoryRequirements(self.handle),
            .{ .device_local = true },
            .{ .image = self.handle },
        );
        try gpu.device.bindImageMemory(self.handle, self.memory, 0);
        self.view = try createView(
            gpu,
            self.handle,
            options.format,
            0,
            options.levels,
        );

        return self;
    }

    pub fn destroy(self: *Image, gpu: *Gpu) void {
        gpu.device.destroyImageView(self.view, null);
        gpu.device.destroyImage(self.handle, null);
        gpu.device.freeMemory(self.memory, null);
        self.* = .{};
    }

    /// Destroys it once no frame uses it.
    pub fn retire(self: *Image, gpu: *Gpu, slot: *Slot) void {
        if (self.handle == .null) return;

        slot.retire(gpu, .{
            .view = self.view,
            .image = self.handle,
            .memory = self.memory,
        });
        self.* = .{};
    }

    /// Not while rendering.
    pub fn use(
        self: *Image,
        gpu: *Gpu,
        commands: vk.CommandBuffer,
        wanted: Layout,
    ) void {
        if (self.layout == wanted) return;

        const from = self.layout.state();
        const to = wanted.state();

        gpu.device.cmdPipelineBarrier2(commands, &.{
            .image_memory_barrier_count = 1,
            .p_image_memory_barriers = &.{.{
                .src_stage_mask = from.stage,
                .src_access_mask = from.access,
                .dst_stage_mask = to.stage,
                .dst_access_mask = to.access,
                .old_layout = from.layout,
                .new_layout = to.layout,
                .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .image = self.handle,
                .subresource_range = levels(self.level, 1),
            }},
        });
        self.layout = wanted;
    }
};

pub fn createView(
    gpu: *Gpu,
    image: vk.Image,
    format: vk.Format,
    first_level: u32,
    level_count: u32,
) vk.DeviceProxy.CreateImageViewError!vk.ImageView {
    return gpu.device.createImageView(&.{
        .image = image,
        .view_type = .@"2d",
        .format = format,
        .components = .{
            .r = .identity,
            .g = .identity,
            .b = .identity,
            .a = .identity,
        },
        .subresource_range = levels(first_level, level_count),
    }, null);
}

fn levels(first: u32, count: u32) vk.ImageSubresourceRange {
    return .{
        .aspect_mask = .{ .color = true },
        .base_mip_level = first,
        .level_count = count,
        .base_array_layer = 0,
        .layer_count = 1,
    };
}

pub const Patch = struct {
    level: u32 = 0,
    y: u32 = 0,
    width: u32,
    height: u32,
    row_length: u32,
    pixels: [*]const u8,

    fn layers(self: Patch) vk.ImageSubresourceLayers {
        return .{
            .aspect_mask = .{ .color = true },
            .mip_level = self.level,
            .base_array_layer = 0,
            .layer_count = 1,
        };
    }

    fn offset(self: Patch) vk.Offset3D {
        return .{
            .x = 0,
            .y = @intCast(self.y),
            .z = 0,
        };
    }

    fn extent(self: Patch) vk.Extent3D {
        return .{
            .width = self.width,
            .height = self.height,
            .depth = 1,
        };
    }

    fn size(self: Patch, stride: u32) usize {
        return @as(usize, self.row_length) * self.height * stride;
    }
};

pub fn upload(
    gpu: *Gpu,
    image: *Image,
    patches: []const Patch,
    stride: u32,
) Error!void {
    if (gpu.host_copy) return copyFromHost(gpu, image, patches);

    return copyThroughBuffer(gpu, image, patches, stride);
}

fn copyFromHost(
    gpu: *Gpu,
    image: *Image,
    patches: []const Patch,
) Error!void {
    if (image.layout == .undefined) {
        try gpu.device.transitionImageLayoutEXT(&.{.{
            .image = image.handle,
            .old_layout = .undefined,
            .new_layout = .shader_read_only_optimal,
            .subresource_range = levels(0, vk.REMAINING_MIP_LEVELS),
        }});
        image.layout = .sampled;
    }

    for (patches) |patch| {
        try gpu.device.copyMemoryToImageEXT(&.{
            .dst_image = image.handle,
            .dst_image_layout = .shader_read_only_optimal,
            .region_count = 1,
            .p_regions = &.{.{
                .p_host_pointer = patch.pixels,
                .memory_row_length = patch.row_length,
                .memory_image_height = 0,
                .image_subresource = patch.layers(),
                .image_offset = patch.offset(),
                .image_extent = patch.extent(),
            }},
        });
    }
}

// Waits for the copy, so that the buffer does not outlive the call.
fn copyThroughBuffer(
    gpu: *Gpu,
    image: *Image,
    patches: []const Patch,
    stride: u32,
) Error!void {
    const device = gpu.device;
    var total: usize = 0;
    for (patches) |patch| total += patch.size(stride);

    const buffer = try device.createBuffer(&.{
        .size = total,
        .usage = .{ .transfer_src = true },
        .sharing_mode = .exclusive,
    }, null);
    defer device.destroyBuffer(buffer, null);

    const memory = try gpu.allocate(
        device.getBufferMemoryRequirements(buffer),
        .{
            .host_visible = true,
            .host_coherent = true,
        },
        .{ .buffer = buffer },
    );
    defer device.freeMemory(memory, null);
    try device.bindBufferMemory(buffer, memory, 0);

    const mapped = try device.mapMemory(memory, 0, vk.WHOLE_SIZE, .{});
    const bytes: [*]u8 = @ptrCast(mapped.?);
    var written: usize = 0;

    for (patches) |patch| {
        @memcpy(bytes[written..][0..patch.size(stride)], patch.pixels);
        written += patch.size(stride);
    }

    const pool = try device.createCommandPool(&.{
        .flags = .{ .transient = true },
        .queue_family_index = gpu.family,
    }, null);
    defer device.destroyCommandPool(pool, null);

    var commands: vk.CommandBuffer = undefined;

    try device.allocateCommandBuffers(&.{
        .command_pool = pool,
        .level = .primary,
        .command_buffer_count = 1,
    }, @ptrCast(&commands));
    try device.beginCommandBuffer(commands, &.{
        .flags = .{ .one_time_submit = true },
    });

    const drawn_from: vk.PipelineStageFlags2 = .{
        .vertex_shader = true,
        .fragment_shader = true,
    };
    var barrier: vk.ImageMemoryBarrier2 = .{
        .src_stage_mask = drawn_from,
        .src_access_mask = .{ .shader_read = true },
        .dst_stage_mask = .{ .all_transfer = true },
        .dst_access_mask = .{ .transfer_write = true },
        .old_layout = if (image.layout == .undefined)
            .undefined
        else
            .shader_read_only_optimal,
        .new_layout = .transfer_dst_optimal,
        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .image = image.handle,
        .subresource_range = levels(0, vk.REMAINING_MIP_LEVELS),
    };

    device.cmdPipelineBarrier2(commands, &.{
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = @ptrCast(&barrier),
    });

    var at: usize = 0;

    for (patches) |patch| {
        device.cmdCopyBufferToImage(
            commands,
            buffer,
            image.handle,
            .transfer_dst_optimal,
            &.{.{
                .buffer_offset = at,
                .buffer_row_length = patch.row_length,
                .buffer_image_height = 0,
                .image_subresource = patch.layers(),
                .image_offset = patch.offset(),
                .image_extent = patch.extent(),
            }},
        );
        at += patch.size(stride);
    }

    barrier.src_stage_mask = .{ .all_transfer = true };
    barrier.src_access_mask = .{ .transfer_write = true };
    barrier.dst_stage_mask = drawn_from;
    barrier.dst_access_mask = .{ .shader_read = true };
    barrier.old_layout = .transfer_dst_optimal;
    barrier.new_layout = .shader_read_only_optimal;
    device.cmdPipelineBarrier2(commands, &.{
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = @ptrCast(&barrier),
    });

    try device.endCommandBuffer(commands);
    try device.queueSubmit2(gpu.queue, &.{.{
        .command_buffer_info_count = 1,
        .p_command_buffer_infos = &.{.{
            .command_buffer = commands,
            .device_mask = 0,
        }},
    }}, .null);
    try device.queueWaitIdle(gpu.queue);
    image.layout = .sampled;
}

/// The next smaller level of an image with four channels.
pub fn halve(allocator: std.mem.Allocator, source: Patch) std.mem.Allocator.Error!Patch {
    const width = levelSize(source.width, 1);
    const height = levelSize(source.height, 1);
    const pixels: [*]const [4]u8 = @ptrCast(source.pixels);
    const halved = try allocator.alloc([4]u8, @as(usize, width) * height);

    const Channels = @Vector(4, u16);
    const two: Channels = @splat(2);
    const four: Channels = @splat(4);

    for (0..height) |y| {
        const top = pixels + y * 2 * source.width;
        const bottom = pixels + @min(y * 2 + 1, source.height - 1) * source.width;

        for (halved[y * width ..][0..width], 0..) |*pixel, x| {
            const left = x * 2;
            const right = @min(left + 1, source.width - 1);

            const upper = @as(Channels, top[left]) + @as(Channels, top[right]);
            const lower = @as(Channels, bottom[left]) + @as(Channels, bottom[right]);
            const average: @Vector(4, u8) = @intCast((upper + lower + two) / four);

            pixel.* = average;
        }
    }

    return .{
        .level = source.level + 1,
        .width = width,
        .height = height,
        .row_length = width,
        .pixels = @ptrCast(halved.ptr),
    };
}

pub fn levelSize(side: u32, level: u32) u32 {
    return @max(1, side >> @intCast(level));
}

pub fn levelCount(width: u32, height: u32) u32 {
    return std.math.log2_int(u32, @max(width, height)) + 1;
}
