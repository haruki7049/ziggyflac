//! Helpers for the tests of this module. Nothing here is part of the public API.
const std = @import("std");
const flacontainer = @import("flacontainer");
const stream = @import("./stream.zig");

/// Every sample of a stream, collected from `stream.Decoder.next`.
pub const Collected = struct {
    sample_rate: u20,
    channels: u4,
    bits_per_sample: u6,
    /// Planar PCM samples: `samples[channel][index]`.
    samples: [][]i64,

    pub fn deinit(self: Collected, allocator: std.mem.Allocator) void {
        for (self.samples) |channel_samples| allocator.free(channel_samples);
        allocator.free(self.samples);
    }
};

/// Decodes the FLAC stream `bytes` to its end with `stream.Decoder`.
pub fn collect(allocator: std.mem.Allocator, bytes: []const u8) !Collected {
    var reader: std.Io.Reader = .fixed(bytes);
    var decoder = try stream.Decoder.init(allocator, &reader);
    defer decoder.deinit();
    const stream_info = decoder.stream.stream_info;

    const buffers = try allocator.alloc(std.ArrayList(i64), stream_info.channels);
    for (buffers) |*buffer| buffer.* = .empty;
    defer {
        for (buffers) |*buffer| buffer.deinit(allocator);
        allocator.free(buffers);
    }

    while (try decoder.next()) |frame| {
        defer frame.deinit(allocator);
        for (buffers, frame.samples) |*buffer, samples| try buffer.appendSlice(allocator, samples);
    }

    const samples = try allocator.alloc([]i64, buffers.len);
    var filled: usize = 0;
    errdefer {
        for (samples[0..filled]) |channel_samples| allocator.free(channel_samples);
        allocator.free(samples);
    }
    for (buffers, samples) |*buffer, *channel_samples| {
        channel_samples.* = try buffer.toOwnedSlice(allocator);
        filled += 1;
    }

    return .{
        .sample_rate = stream_info.sample_rate,
        .channels = stream_info.channels,
        .bits_per_sample = stream_info.bits_per_sample,
        .samples = samples,
    };
}

/// Every parsed frame of a stream, for tests that look at how it was coded.
pub const Frames = struct {
    items: []flacontainer.audio.Frame,

    pub fn deinit(self: Frames, allocator: std.mem.Allocator) void {
        for (self.items) |frame| frame.deinit(allocator);
        allocator.free(self.items);
    }
};

/// Parses every frame of the FLAC stream `bytes`.
pub fn readFrames(allocator: std.mem.Allocator, bytes: []const u8) !Frames {
    var reader: std.Io.Reader = .fixed(bytes);
    const container_stream = try flacontainer.Stream.read(&reader, allocator);
    defer container_stream.deinit(allocator);

    var frames: std.ArrayList(flacontainer.audio.Frame) = .empty;
    errdefer {
        for (frames.items) |frame| frame.deinit(allocator);
        frames.deinit(allocator);
    }
    while (try container_stream.nextFrame(&reader, allocator)) |frame| {
        errdefer frame.deinit(allocator);
        try frames.append(allocator, frame);
    }
    return .{ .items = try frames.toOwnedSlice(allocator) };
}

/// An allocator wrapper that records the peak number of live bytes.
pub const PeakAllocator = struct {
    child: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,

    pub fn allocator(self: *PeakAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
        };
    }

    fn record(self: *PeakAllocator, old_len: usize, new_len: usize) void {
        self.live = self.live - old_len + new_len;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ptr));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.record(0, len);
        return memory;
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ptr));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.record(memory.len, new_len);
        return true;
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ptr));
        const new_memory = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.record(memory.len, new_len);
        return new_memory;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ptr));
        self.child.rawFree(memory, alignment, ret_addr);
        self.record(memory.len, 0);
    }
};
