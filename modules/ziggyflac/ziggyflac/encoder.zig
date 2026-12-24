const std = @import("std");
const flacontainer = @import("flacontainer");
const audio = flacontainer.audio;
const metadata = flacontainer.metadata;
const md5 = @import("./md5.zig");

/// How each subframe is coded (RFC 9639 Section 9.2).
pub const SubframeMode = enum {
    /// Store every sample unencoded (Section 9.2.4). The simplest correct
    /// encoding: no residual coding, and no limit on sample values.
    verbatim,
    /// Use the FIXED predictor of order 0 (Section 9.2.5): the prediction is
    /// always 0, so the residual equals the samples, which are then Rice
    /// coded (Section 9.2.7). A block with a sample of -2^31 (reachable only
    /// at 32 bits per sample) is written as VERBATIM instead, because a
    /// residual may not take that value (Section 9.2.7.3).
    fixed0,
};

/// Which values are put into the STREAMINFO block (RFC 9639 Section 8.2).
pub const StreamInfoMode = enum {
    /// Fill in the minimum and maximum frame size, the total number of
    /// samples, and the MD5 signature of the unencoded audio.
    complete,
    /// Write 0 for the frame sizes and the total number of samples and an
    /// all-zero MD5 signature, which Section 8.2 defines as "not known".
    unknown,
};

/// Parameters of the stream `encode` writes.
pub const Options = struct {
    /// Sample rate in Hz. Must be in 1-1048575 (RFC 9639 Section 8.2).
    ///
    /// Frame headers state the rate, with a dedicated code or as an uncommon
    /// sample rate (Sections 9.1.2 and 9.1.7), when it is at most 65535 Hz or
    /// a multiple of 10 Hz up to 655350 Hz. Any other rate is written as a
    /// reference to STREAMINFO, which makes the stream fall outside the
    /// streamable subset (Section 7).
    sample_rate: u20,
    /// Bits per sample, 4-32 (RFC 9639 Section 8.2).
    ///
    /// Only 8, 12, 16, 20, 24, and 32 have a dedicated frame header code
    /// (Section 9.1.4). Any other depth is written as a reference to
    /// STREAMINFO, which makes the stream fall outside the streamable subset
    /// (Section 7).
    bits_per_sample: u6,
    /// The number of interchannel samples in every frame except the last,
    /// which holds the remainder and may be shorter. Must be in 16-65535
    /// (RFC 9639 Sections 4.1 and 8.2). Any value in that range is accepted.
    ///
    /// The streamable subset (Section 7) additionally requires at most 16384,
    /// and at most 4608 for sample rates up to 48000 Hz; a larger block size
    /// makes the stream fall outside it.
    block_size: u16 = 4096,
    /// How every subframe is coded.
    subframe_mode: SubframeMode,
    /// Which STREAMINFO values are filled in. There is deliberately no
    /// default: callers choose between `.complete` and `.unknown`.
    stream_info_mode: StreamInfoMode,
};

/// Errors returned by `encodeSource`.
pub const SourceError = std.mem.Allocator.Error ||
    std.Io.Writer.Error ||
    metadata.StreamInfo.WriteError ||
    audio.Frame.WriteError ||
    metadata.Block.WriteError ||
    error{
        /// The stream has more frames than a frame number can count: a frame
        /// number is at most 31 bits (RFC 9639 Section 9.1.5).
        TooManyFrames,
        /// A frame is larger than STREAMINFO's 24-bit frame size can describe
        /// (RFC 9639 Section 8.2).
        FrameTooLarge,
    };

/// Errors returned by `encode`.
pub const EncodeError = SourceError ||
    error{
        /// There are no channels, or more than 8 (RFC 9639 Section 8.2).
        InvalidChannelCount,
        /// `Options.bits_per_sample` is outside 4-32 (RFC 9639 Section 8.2).
        InvalidBitsPerSample,
        /// `Options.sample_rate` is 0, which is only allowed for non-audio
        /// (RFC 9639 Section 8.2).
        InvalidSampleRate,
        /// `Options.block_size` is below 16 (RFC 9639 Sections 4.1 and 8.2).
        InvalidBlockSize,
        /// The channels do not all hold the same number of samples.
        ChannelLengthMismatch,
        /// The channels hold no samples at all.
        EmptyStream,
        /// A sample does not fit `Options.bits_per_sample` as a signed integer.
        SampleOutOfRange,
        /// The stream has more samples than STREAMINFO's 36-bit total can
        /// count (RFC 9639 Section 8.2).
        TooManySamples,
    };

/// Encodes planar PCM `samples` (`samples[channel][index]`) as a FLAC stream
/// with no metadata block other than STREAMINFO. Every channel must hold the
/// same number of samples, at least one. Invalid input is rejected before
/// anything is written. This is `encodeSource` for samples that are already
/// planar integers, which is what the tests of the encoder use.
pub fn encode(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    samples: []const []const i64,
    options: Options,
) EncodeError!void {
    try validate(samples, options);

    var source: PlanarSource = .{ .samples = samples };
    try encodeSource(allocator, writer, &source, samples.len, samples[0].len, &.{}, options);
}

/// A sample source over planar samples that are all in memory.
const PlanarSource = struct {
    samples: []const []const i64,
    buffer: [8][]const i64 = undefined,

    fn block(self: *PlanarSource, start: usize, length: usize) []const []const i64 {
        for (self.samples, self.buffer[0..self.samples.len]) |channel, *slice| slice.* = channel[start..][0..length];
        return self.buffer[0..self.samples.len];
    }
};

/// Encodes a FLAC stream and writes it to `writer`: the `fLaC` marker, a
/// STREAMINFO block, `blocks` in their order, and the audio frames (RFC 9639
/// Section 6). The stream has a fixed block size (Section 4.1), independent
/// channel assignment (Section 9.1.3), and no wasted bits (Section 9.2.2).
///
/// `source.block(start, length)` must return the planar samples of `channels`
/// channels from index `start`, each a signed integer in the range of
/// `options.bits_per_sample`. The result only has to stay valid until the next
/// call. `total_samples` is the number of samples of each channel, and may be
/// 0, which gives a stream without frames.
///
/// A SEEKTABLE among `blocks` is not copied: its points are recomputed for the
/// frames written here (see `planSeekPoints`).
///
/// The caller checks `channels`, `options`, the samples, and `blocks`.
///
/// `writer` only ever receives sequential writes. Each frame is written as soon
/// as it is encoded, except with `SubframeMode.fixed0` when something before the
/// frames depends on their sizes: STREAMINFO with `StreamInfoMode.complete`, or
/// a seek point. The whole stream is then encoded in memory first.
pub fn encodeSource(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    source: anytype,
    channels: usize,
    total_samples: usize,
    blocks: []const metadata.Block,
    options: Options,
) SourceError!void {
    const block_size: usize = options.block_size;
    const frame_count = total_samples / block_size + @intFromBool(total_samples % block_size != 0);
    if (frame_count > @as(u64, std.math.maxInt(u31)) + 1) return error.TooManyFrames;

    var stream_info = metadata.StreamInfo{
        .min_block_size = options.block_size,
        .max_block_size = options.block_size,
        .min_frame_size = 0,
        .max_frame_size = 0,
        .sample_rate = options.sample_rate,
        .channels = @intCast(channels),
        .bits_per_sample = options.bits_per_sample,
        .total_samples = 0,
        .md5_signature = @splat(0),
    };

    // The points of the SEEKTABLE to write, if `blocks` has one. The first
    // `seek_used` of them are real; their offsets are not known yet.
    var seek_points: ?[]metadata.SeekPoint = null;
    defer if (seek_points) |points| allocator.free(points);
    var seek_used: usize = 0;
    for (blocks) |block| switch (block) {
        .seek_table => |table| {
            seek_points = try allocator.alloc(metadata.SeekPoint, table.points.len);
            seek_used = planSeekPoints(seek_points.?, table.points, total_samples, block_size);
        },
        else => {},
    };
    // How many points have their offset.
    var seek_done: usize = 0;

    // Encoded frames that are not written yet.
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(allocator);

    // The frame sizes and the seek points come before the frames. The sizes of
    // VERBATIM frames are known up front; those of FIXED frames only after
    // encoding every one.
    const complete = options.stream_info_mode == .complete;
    const buffered = options.subframe_mode == .fixed0 and (complete or seek_used > 0);
    if (complete) {
        stream_info.total_samples = @intCast(total_samples);
        stream_info.md5_signature = md5Signature(source, total_samples, block_size, options.bits_per_sample);
        if (!buffered and frame_count > 0) {
            // Full frames differ only in the length of the coded number,
            // which never shrinks as the number grows, so the first and the
            // last full frame bound them all. The last frame of the stream
            // may be shorter.
            var min_frame_size: usize = std.math.maxInt(usize);
            var max_frame_size: usize = 0;
            for ([_]usize{ 0, frame_count -| 2, frame_count - 1 }) |index| {
                const length = @min(block_size, total_samples - index * block_size);
                const header = frameHeader(channels, length, @intCast(index), options);
                const frame_size = try verbatimFrameSize(allocator, &pending, header, options.bits_per_sample);
                min_frame_size = @min(min_frame_size, frame_size);
                max_frame_size = @max(max_frame_size, frame_size);
            }
            pending.clearRetainingCapacity();
            stream_info.min_frame_size = std.math.cast(u24, min_frame_size) orelse return error.FrameTooLarge;
            stream_info.max_frame_size = std.math.cast(u24, max_frame_size) orelse return error.FrameTooLarge;
        }
    }
    if (!buffered) {
        // Only VERBATIM frames have seek points here.
        var offset: u64 = 0;
        var index: usize = 0;
        while (seek_done < seek_used) : (index += 1) {
            const point = &seek_points.?[seek_done];
            if (point.sample_number == index * block_size) {
                point.stream_offset = offset;
                seek_done += 1;
            }
            const length = @min(block_size, total_samples - index * block_size);
            const header = frameHeader(channels, length, @intCast(index), options);
            offset += try verbatimFrameSize(allocator, &pending, header, options.bits_per_sample);
        }
        pending.clearRetainingCapacity();
        try writeStreamStart(writer, stream_info, blocks, seek_points);
    }

    var min_frame_size: usize = std.math.maxInt(usize);
    var max_frame_size: usize = 0;
    var start: usize = 0;
    var frame_number: u36 = 0;
    while (start < total_samples) : ({
        start += block_size;
        frame_number += 1;
    }) {
        const length = @min(block_size, total_samples - start);
        const frame_start = pending.items.len;
        if (seek_done < seek_used and seek_points.?[seek_done].sample_number == start) {
            // Only reached when `buffered`, so `pending` holds every frame.
            seek_points.?[seek_done].stream_offset = frame_start;
            seek_done += 1;
        }
        try encodeFrame(allocator, &pending, source.block(start, length), length, frame_number, options);

        if (buffered) {
            const frame_size = pending.items.len - frame_start;
            min_frame_size = @min(min_frame_size, frame_size);
            max_frame_size = @max(max_frame_size, frame_size);
        } else {
            try writer.writeAll(pending.items);
            pending.clearRetainingCapacity();
        }
    }

    if (buffered) {
        if (complete and frame_count > 0) {
            stream_info.min_frame_size = std.math.cast(u24, min_frame_size) orelse return error.FrameTooLarge;
            stream_info.max_frame_size = std.math.cast(u24, max_frame_size) orelse return error.FrameTooLarge;
        }
        try writeStreamStart(writer, stream_info, blocks, seek_points);
        try writer.writeAll(pending.items);
    }
}

/// Fills `out`, which is as long as `points`, with the SEEKTABLE of a stream of
/// `total_samples` samples in frames of `block_size` (RFC 9639 Section 8.5.1),
/// and returns how many of its points are real. Each point of `points` moves to
/// the frame that holds its sample. A point that would repeat the frame of the
/// one before it, or whose sample is past the end, becomes a placeholder, which
/// goes to the end of the table, so the table keeps its size. The offsets of the
/// real points are left 0.
fn planSeekPoints(
    out: []metadata.SeekPoint,
    points: []const metadata.SeekPoint,
    total_samples: usize,
    block_size: usize,
) usize {
    @memset(out, .{ .sample_number = std.math.maxInt(u64), .stream_offset = 0, .frame_samples = 0 });
    var used: usize = 0;
    for (points) |point| {
        // The points ascend, with the placeholders last.
        if (point.sample_number >= total_samples) break;
        const first: usize = @intCast(point.sample_number - point.sample_number % block_size);
        if (used > 0 and out[used - 1].sample_number == first) continue;
        out[used] = .{
            .sample_number = first,
            .stream_offset = 0,
            .frame_samples = @intCast(@min(block_size, total_samples - first)),
        };
        used += 1;
    }
    return used;
}

/// Writes what precedes the frames: the `fLaC` marker, the STREAMINFO block,
/// and `blocks`, with the points of a SEEKTABLE replaced by `seek_points`
/// (RFC 9639 Sections 6 and 8).
fn writeStreamStart(
    writer: *std.Io.Writer,
    stream_info: metadata.StreamInfo,
    blocks: []const metadata.Block,
    seek_points: ?[]metadata.SeekPoint,
) SourceError!void {
    try flacontainer.writeMarker(writer);
    try (metadata.Header{
        .is_last = blocks.len == 0,
        .block_type = .stream_info,
        .length = metadata.StreamInfo.body_length,
    }).write(writer);
    try stream_info.write(writer);
    for (blocks, 0..) |block, i| {
        const written: metadata.Block = switch (block) {
            .seek_table => .{ .seek_table = .{ .points = seek_points.? } },
            else => block,
        };
        try written.write(writer, i == blocks.len - 1);
    }
}

/// Checks everything `encode` relies on before any output is produced.
fn validate(samples: []const []const i64, options: Options) EncodeError!void {
    if (samples.len < 1 or samples.len > 8) return error.InvalidChannelCount;
    if (options.bits_per_sample < 4 or options.bits_per_sample > 32) return error.InvalidBitsPerSample;
    if (options.sample_rate == 0) return error.InvalidSampleRate;
    if (options.block_size < 16) return error.InvalidBlockSize;

    const length = samples[0].len;
    for (samples) |channel| {
        if (channel.len != length) return error.ChannelLengthMismatch;
    }
    if (length == 0) return error.EmptyStream;
    if (length > std.math.maxInt(u36)) return error.TooManySamples;

    const limit: i64 = @as(i64, 1) << @intCast(options.bits_per_sample - 1);
    for (samples) |channel| {
        for (channel) |sample| {
            if (sample < -limit or sample >= limit) return error.SampleOutOfRange;
        }
    }
}

/// Appends the frame holding `length` samples of every channel of `samples` to
/// `out`.
fn encodeFrame(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    samples: []const []const i64,
    length: usize,
    frame_number: u36,
    options: Options,
) SourceError!void {
    const subframes = try allocator.alloc(audio.Subframe, samples.len);
    var built: usize = 0;
    defer {
        for (subframes[0..built]) |subframe| freeSubframe(allocator, subframe);
        allocator.free(subframes);
    }
    for (samples) |channel| {
        subframes[built] = try buildSubframe(allocator, channel, options.subframe_mode);
        built += 1;
    }

    const frame = audio.Frame{
        .header = frameHeader(samples.len, length, frame_number, options),
        .subframes = subframes,
    };
    try frame.write(allocator, out, options.bits_per_sample);
}

/// The header of the frame numbered `frame_number`, which holds `length`
/// samples of each of `channels` channels.
fn frameHeader(channels: usize, length: usize, frame_number: u36, options: Options) audio.FrameHeader {
    return .{
        .blocking_strategy = .fixed,
        .block_size = @intCast(length),
        // A rate that no code can hold, and a depth without a dedicated code,
        // refer to STREAMINFO.
        .sample_rate = if (frameHeaderHolds(options.sample_rate)) options.sample_rate else null,
        .channel_assignment = .{ .independent = @intCast(channels) },
        .bits_per_sample = if (audio.FrameHeader.bitsPerSampleCode(options.bits_per_sample) != null) options.bits_per_sample else null,
        .coded_number = frame_number,
    };
}

/// Whether a frame header can state `sample_rate` itself.
fn frameHeaderHolds(sample_rate: u20) bool {
    return audio.FrameHeader.sampleRateCode(sample_rate) != null or
        audio.FrameHeader.uncommonSampleRateCode(sample_rate) != null;
}

/// The size in bytes of the frame that `header` starts when every subframe is
/// VERBATIM. `scratch` is overwritten with the header, to measure it.
fn verbatimFrameSize(
    allocator: std.mem.Allocator,
    scratch: *std.ArrayList(u8),
    header: audio.FrameHeader,
    bits_per_sample: u6,
) SourceError!usize {
    scratch.clearRetainingCapacity();
    try header.write(allocator, scratch);
    // Each subframe is an 8-bit header (Section 9.2.1) and the samples, with
    // no extra bit for independent channels. The subframes are padded to a
    // whole byte and followed by the CRC-16 (Section 9.3).
    const subframe_bits = 8 + @as(usize, header.block_size) * bits_per_sample;
    const body_bits = header.channel_assignment.channelCount() * subframe_bits;
    return scratch.items.len + (body_bits + 7) / 8 + 2;
}

/// Builds the subframe for one channel's `block` of samples. A VERBATIM
/// subframe borrows `block` instead of copying it, so the returned subframe
/// must be freed with `freeSubframe`, not `Subframe.deinit`.
fn buildSubframe(allocator: std.mem.Allocator, block: []const i64, mode: SubframeMode) SourceError!audio.Subframe {
    if (mode == .fixed0 and fitsResidualRange(block)) {
        const values = try allocator.alloc(i32, block.len);
        errdefer allocator.free(values);
        for (values, block) |*value, sample| value.* = @intCast(sample);

        // FIXED order 0 has no warmup samples (Section 9.2.5).
        const warmup = try allocator.alloc(i64, 0);
        return .{
            .header = .{ .subframe_type = .{ .fixed = 0 }, .wasted_bits = 0 },
            .body = .{ .fixed = .{
                .warmup = warmup,
                .residual = .{ .values = values, .rice_parameter = riceParameter(values) },
            } },
        };
    }

    return .{
        .header = .{ .subframe_type = .verbatim, .wasted_bits = 0 },
        // Writing a frame only reads the samples, so the const cast is safe.
        .body = .{ .verbatim = @constCast(block) },
    };
}

/// Frees what `buildSubframe` allocated for `subframe`.
fn freeSubframe(allocator: std.mem.Allocator, subframe: audio.Subframe) void {
    switch (subframe.body) {
        // The samples belong to the caller of `encode`.
        .verbatim => {},
        else => subframe.deinit(allocator),
    }
}

/// Whether every sample of `block` is usable as a residual value as is:
/// a residual must fit a 32-bit signed integer, excluding its most negative
/// value (RFC 9639 Section 9.2.7.3).
fn fitsResidualRange(block: []const i64) bool {
    for (block) |sample| {
        if (sample <= std.math.minInt(i32) or sample > std.math.maxInt(i32)) return false;
    }
    return true;
}

/// The largest Rice parameter the 5-bit parameter coding method can carry
/// (RFC 9639 Section 9.2.7): 0b11111 is reserved as the escape code.
const max_rice_parameter = 30;

/// Chooses the Rice parameter (RFC 9639 Section 9.2.7.2) that makes the
/// Rice-coded `values` shortest, among 0 to 30. A value costs its folded
/// magnitude shifted right by the parameter (the unary part), plus 1 bit
/// for the unary terminator, plus the parameter itself (the remainder), so
/// the cost of every parameter is computed in a single pass. The smallest
/// parameter wins a tie. `values` must not contain -2^31.
pub fn riceParameter(values: []const i32) u5 {
    var costs: [max_rice_parameter + 1]u64 = @splat(0);
    for (values) |value| {
        const wide: i64 = value;
        const folded: u64 = if (wide >= 0)
            @as(u64, @intCast(wide)) << 1
        else
            (@as(u64, @intCast(-wide)) << 1) - 1;
        for (&costs, 0..) |*cost, parameter| {
            cost.* += (folded >> @intCast(parameter)) + 1 + parameter;
        }
    }

    var best: u5 = 0;
    for (costs, 0..) |cost, parameter| {
        if (cost < costs[best]) best = @intCast(parameter);
    }
    return best;
}

/// The MD5 signature of the unencoded audio (RFC 9639 Section 8.2), read from
/// `source` one block at a time.
fn md5Signature(source: anytype, total_samples: usize, block_size: usize, bits_per_sample: u6) [16]u8 {
    var hasher = std.crypto.hash.Md5.init(.{});
    var start: usize = 0;
    while (start < total_samples) : (start += block_size) {
        md5.update(&hasher, source.block(start, @min(block_size, total_samples - start)), bits_per_sample);
    }

    var signature: [16]u8 = undefined;
    hasher.final(&signature);
    return signature;
}

const testing = @import("./testing.zig");

/// Pseudo-random planar samples spanning the whole range of
/// `bits_per_sample`, with the minimum and the maximum placed first.
/// Owned by the caller; free with `freeSamples`.
fn generateSamples(allocator: std.mem.Allocator, channels: usize, length: usize, bits_per_sample: u6, seed: u64) ![][]i64 {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const limit: i64 = @as(i64, 1) << @intCast(bits_per_sample - 1);

    const samples = try allocator.alloc([]i64, channels);
    var built: usize = 0;
    errdefer {
        for (samples[0..built]) |channel| allocator.free(channel);
        allocator.free(samples);
    }
    for (samples) |*channel| {
        channel.* = try allocator.alloc(i64, length);
        built += 1;
        for (channel.*) |*sample| sample.* = random.intRangeAtMost(i64, -limit, limit - 1);
        if (length > 0) channel.*[0] = -limit;
        if (length > 1) channel.*[1] = limit - 1;
    }
    return samples;
}

fn freeSamples(allocator: std.mem.Allocator, samples: [][]i64) void {
    for (samples) |channel| allocator.free(channel);
    allocator.free(samples);
}

/// Encodes `samples` into a freshly allocated byte slice.
fn encodeToBytes(allocator: std.mem.Allocator, samples: []const []const i64, options: Options) ![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    errdefer buffer.deinit();
    try encode(allocator, &buffer.writer, samples, options);
    return buffer.toOwnedSlice();
}

/// Encodes `samples`, parses the result with this repository's own reader,
/// decodes it, and expects the original samples back unchanged.
fn expectRoundTrip(samples: []const []const i64, options: Options) !void {
    const allocator = std.testing.allocator;
    const bytes = try encodeToBytes(allocator, samples, options);
    defer allocator.free(bytes);

    const decoded = try testing.collect(allocator, bytes);
    defer decoded.deinit(allocator);

    try std.testing.expectEqual(options.sample_rate, decoded.sample_rate);
    try std.testing.expectEqual(options.bits_per_sample, decoded.bits_per_sample);
    try std.testing.expectEqual(samples.len, decoded.samples.len);
    for (samples, decoded.samples) |expected, actual| {
        try std.testing.expectEqualSlices(i64, expected, actual);
    }
}

const both_modes = [_]SubframeMode{ .verbatim, .fixed0 };

test "encode round-trips every bit depth at its extreme values, in both subframe modes" {
    // 4 and 9 have no dedicated frame header code; 8, 12, 16, 20, 24, and 32 do.
    for ([_]u6{ 4, 8, 9, 12, 16, 20, 24, 31, 32 }) |bits_per_sample| {
        for (both_modes) |mode| {
            const samples = try generateSamples(std.testing.allocator, 2, 150, bits_per_sample, bits_per_sample);
            defer freeSamples(std.testing.allocator, samples);
            try expectRoundTrip(@ptrCast(samples), .{
                .sample_rate = 44100,
                .bits_per_sample = bits_per_sample,
                .block_size = 64,
                .subframe_mode = mode,
                .stream_info_mode = .complete,
            });
        }
    }
}

test "encode round-trips every block size code and a last frame of any length" {
    // 192 is the dedicated code 0001, 576 and 4608 are in 0010-0101, 256 and
    // 4096 are in 1000-1111, 16, 100, and 255 use the 8-bit uncommon size,
    // and 300, 1000, and 65535 use the 16-bit one.
    const block_sizes = [_]u16{ 16, 100, 192, 255, 256, 300, 576, 1000, 4096, 4608, 65535 };
    // A last frame of 1-15 samples is below the minimum block size and is
    // only allowed because it is the last one (RFC 9639 Section 9.1.6).
    const remainders = [_]usize{ 1, 15, 16, 17 };
    for (block_sizes) |block_size| {
        for (remainders) |remainder| {
            for (both_modes) |mode| {
                const length = 2 * @as(usize, block_size) + remainder;
                const samples = try generateSamples(std.testing.allocator, 1, length, 8, block_size + remainder);
                defer freeSamples(std.testing.allocator, samples);
                try expectRoundTrip(@ptrCast(samples), .{
                    .sample_rate = 8000,
                    .bits_per_sample = 8,
                    .block_size = block_size,
                    .subframe_mode = mode,
                    .stream_info_mode = .complete,
                });
            }
        }
    }
}

test "encode round-trips a stream shorter than one block" {
    for ([_]usize{ 1, 5, 15, 16, 100 }) |length| {
        for (both_modes) |mode| {
            const samples = try generateSamples(std.testing.allocator, 2, length, 16, length);
            defer freeSamples(std.testing.allocator, samples);
            try expectRoundTrip(@ptrCast(samples), .{
                .sample_rate = 44100,
                .bits_per_sample = 16,
                .subframe_mode = mode,
                .stream_info_mode = .complete,
            });
        }
    }
}

test "encode round-trips one to eight channels" {
    var channels: usize = 1;
    while (channels <= 8) : (channels += 1) {
        for (both_modes) |mode| {
            const samples = try generateSamples(std.testing.allocator, channels, 100, 16, channels);
            defer freeSamples(std.testing.allocator, samples);
            try expectRoundTrip(@ptrCast(samples), .{
                .sample_rate = 48000,
                .bits_per_sample = 16,
                .block_size = 32,
                .subframe_mode = mode,
                .stream_info_mode = .complete,
            });
        }
    }
}

test "encode round-trips sample rates with and without a dedicated code" {
    const rates = [_]u20{ 8000, 11025, 12340, 12345, 16000, 22050, 24000, 32000, 37000, 44100, 48000, 88200, 96000, 176400, 192000, 655350, 1, 65537, 1048575 };
    for (rates) |rate| {
        const samples = try generateSamples(std.testing.allocator, 1, 40, 16, rate);
        defer freeSamples(std.testing.allocator, samples);
        try expectRoundTrip(@ptrCast(samples), .{
            .sample_rate = rate,
            .bits_per_sample = 16,
            .block_size = 16,
            .subframe_mode = .fixed0,
            .stream_info_mode = .unknown,
        });
    }
}

test "encode refers to STREAMINFO only for values the frame header cannot state" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { rate: u20, depth: u6, states_rate: bool = true }{
        .{ .rate = 44100, .depth = 16 },
        .{ .rate = 11025, .depth = 16 },
        .{ .rate = 65537, .depth = 16, .states_rate = false },
        .{ .rate = 44100, .depth = 9 },
    };
    for (cases) |case| {
        const samples = try generateSamples(allocator, 1, 20, case.depth, 1);
        defer freeSamples(allocator, samples);
        const bytes = try encodeToBytes(allocator, @ptrCast(samples), .{
            .sample_rate = case.rate,
            .bits_per_sample = case.depth,
            .subframe_mode = .verbatim,
            .stream_info_mode = .complete,
        });
        defer allocator.free(bytes);
        const parsed = try testing.readFrames(allocator, bytes);
        defer parsed.deinit(allocator);

        const header = parsed.items[0].header;
        const stated: ?u32 = if (case.states_rate) case.rate else null;
        try std.testing.expectEqual(stated, header.sample_rate);
        try std.testing.expectEqual(audio.FrameHeader.bitsPerSampleCode(case.depth) != null, header.bits_per_sample != null);
    }
}

test "encode numbers frames from 0 and gives only the last one a shorter block" {
    const allocator = std.testing.allocator;
    const samples = try generateSamples(allocator, 1, 3 * 32 + 5, 16, 7);
    defer freeSamples(allocator, samples);
    const bytes = try encodeToBytes(allocator, @ptrCast(samples), .{
        .sample_rate = 44100,
        .bits_per_sample = 16,
        .block_size = 32,
        .subframe_mode = .verbatim,
        .stream_info_mode = .complete,
    });
    defer allocator.free(bytes);
    const parsed = try testing.readFrames(allocator, bytes);
    defer parsed.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 4), parsed.items.len);
    for (parsed.items, 0..) |frame, index| {
        try std.testing.expectEqual(audio.BlockingStrategy.fixed, frame.header.blocking_strategy);
        try std.testing.expectEqual(@as(u36, @intCast(index)), frame.header.coded_number);
        try std.testing.expectEqual(@as(u16, if (index < 3) 32 else 5), frame.header.block_size);
        try std.testing.expectEqual(audio.ChannelAssignment{ .independent = 1 }, frame.header.channel_assignment);
    }
}

test "encode in complete mode writes the true STREAMINFO values" {
    const allocator = std.testing.allocator;
    // 8-bit mono VERBATIM frames: 2 full frames of 20 samples and a last
    // one of 7, so the frame sizes are known exactly from the byte count.
    const samples = try generateSamples(allocator, 1, 47, 8, 3);
    defer freeSamples(allocator, samples);
    const bytes = try encodeToBytes(allocator, @ptrCast(samples), .{
        .sample_rate = 22050,
        .bits_per_sample = 8,
        .block_size = 20,
        .subframe_mode = .verbatim,
        .stream_info_mode = .complete,
    });
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try flacontainer.Stream.read(&reader, allocator);
    defer parsed.deinit(allocator);
    const info = parsed.stream_info;

    try std.testing.expectEqual(@as(u16, 20), info.min_block_size);
    try std.testing.expectEqual(@as(u16, 20), info.max_block_size);
    try std.testing.expectEqual(@as(u20, 22050), info.sample_rate);
    try std.testing.expectEqual(@as(u4, 1), info.channels);
    try std.testing.expectEqual(@as(u6, 8), info.bits_per_sample);
    try std.testing.expectEqual(@as(u36, 47), info.total_samples);

    // marker (4) + metadata header (4) + STREAMINFO (34), then the frames.
    const frame_bytes = bytes.len - 42;
    try std.testing.expect(info.min_frame_size < info.max_frame_size);
    try std.testing.expectEqual(frame_bytes, 2 * @as(usize, info.max_frame_size) + info.min_frame_size);
    try std.testing.expect(!std.mem.allEqual(u8, &info.md5_signature, 0));
}

test "encode in unknown mode writes 0 for what Section 8.2 allows to be unknown" {
    const allocator = std.testing.allocator;
    const samples = try generateSamples(allocator, 2, 47, 16, 3);
    defer freeSamples(allocator, samples);
    const bytes = try encodeToBytes(allocator, @ptrCast(samples), .{
        .sample_rate = 44100,
        .bits_per_sample = 16,
        .block_size = 20,
        .subframe_mode = .fixed0,
        .stream_info_mode = .unknown,
    });
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const parsed = try flacontainer.Stream.read(&reader, allocator);
    defer parsed.deinit(allocator);
    const info = parsed.stream_info;

    // The block sizes are always known, and may not be 0 (Section 8.2).
    try std.testing.expectEqual(@as(u16, 20), info.min_block_size);
    try std.testing.expectEqual(@as(u16, 20), info.max_block_size);
    try std.testing.expectEqual(@as(u24, 0), info.min_frame_size);
    try std.testing.expectEqual(@as(u24, 0), info.max_frame_size);
    try std.testing.expectEqual(@as(u36, 0), info.total_samples);
    try std.testing.expectEqualSlices(u8, &(@as([16]u8, @splat(0))), &info.md5_signature);
}

test "encode in complete mode writes the sizes of VERBATIM frames before they are encoded" {
    const allocator = std.testing.allocator;
    // The coded number grows to 2 bytes at frame 128 and to 3 at frame 2048,
    // and the last frame is full or shorter.
    for ([_]usize{ 1, 2, 128, 129, 130, 2049, 2050 }) |frame_count| {
        for ([_]usize{ 5, 16 }) |last_length| {
            // 9 bits, 3 channels: the subframes do not end on a byte boundary.
            const samples = try generateSamples(allocator, 3, (frame_count - 1) * 16 + last_length, 9, 11);
            defer freeSamples(allocator, samples);
            const bytes = try encodeToBytes(allocator, @ptrCast(samples), .{
                .sample_rate = 12345,
                .bits_per_sample = 9,
                .block_size = 16,
                .subframe_mode = .verbatim,
                .stream_info_mode = .complete,
            });
            defer allocator.free(bytes);

            var reader: std.Io.Reader = .fixed(bytes);
            const stream = try flacontainer.Stream.read(&reader, allocator);
            defer stream.deinit(allocator);
            const parsed = try testing.readFrames(allocator, bytes);
            defer parsed.deinit(allocator);
            try std.testing.expectEqual(frame_count, parsed.items.len);

            var written: std.ArrayList(u8) = .empty;
            defer written.deinit(allocator);
            var min_frame_size: usize = std.math.maxInt(usize);
            var max_frame_size: usize = 0;
            for (parsed.items) |frame| {
                const start = written.items.len;
                try frame.write(allocator, &written, 9);
                min_frame_size = @min(min_frame_size, written.items.len - start);
                max_frame_size = @max(max_frame_size, written.items.len - start);
            }
            try std.testing.expectEqualSlices(u8, bytes[42..], written.items);
            try std.testing.expectEqual(min_frame_size, stream.stream_info.min_frame_size);
            try std.testing.expectEqual(max_frame_size, stream.stream_info.max_frame_size);
        }
    }
}

test "encode holds one frame at a time unless STREAMINFO needs the sizes of FIXED frames" {
    const samples = try generateSamples(std.testing.allocator, 2, 64 * 4096, 16, 5);
    defer freeSamples(std.testing.allocator, samples);

    const cases = [_]struct { subframe_mode: SubframeMode, stream_info_mode: StreamInfoMode }{
        .{ .subframe_mode = .verbatim, .stream_info_mode = .complete },
        .{ .subframe_mode = .verbatim, .stream_info_mode = .unknown },
        .{ .subframe_mode = .fixed0, .stream_info_mode = .unknown },
    };
    for (cases) |case| {
        // The stream is about 1 MiB; one frame is about 16 KiB.
        var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .{
            .backing_allocator = std.testing.allocator,
            .requested_memory_limit = 256 * 1024,
        };
        defer std.testing.expect(limited.deinit() == .ok) catch @panic("leak");

        var discarding: std.Io.Writer.Discarding = .init(&.{});
        try encode(limited.allocator(), &discarding.writer, @ptrCast(samples), .{
            .sample_rate = 44100,
            .bits_per_sample = 16,
            .subframe_mode = case.subframe_mode,
            .stream_info_mode = case.stream_info_mode,
        });
        try std.testing.expect(discarding.fullCount() > 1024 * 1024 / 2);
    }
}

test "encode computes the same MD5 signature as libFLAC for real files" {
    // The reference signatures come from files written by libFLAC, so this
    // checks the byte layout of Section 8.2 independently of this encoder.
    const fixtures = [_][]const u8{
        @embedFile("../testdata/tiny.flac"),
        @embedFile("../testdata/bitdepth8.flac"),
        @embedFile("../testdata/bitdepth24.flac"),
        @embedFile("../testdata/bitdepth32.flac"),
        @embedFile("../testdata/stereo.flac"),
        @embedFile("../testdata/channels8.flac"),
        @embedFile("../testdata/clipping.flac"),
        @embedFile("../testdata/midside.flac"),
    };
    const allocator = std.testing.allocator;
    for (fixtures) |flac_bytes| {
        var reader: std.Io.Reader = .fixed(flac_bytes);
        const original = try flacontainer.Stream.read(&reader, allocator);
        defer original.deinit(allocator);
        const decoded = try testing.collect(allocator, flac_bytes);
        defer decoded.deinit(allocator);
        try std.testing.expect(!std.mem.allEqual(u8, &original.stream_info.md5_signature, 0));

        const bytes = try encodeToBytes(allocator, @ptrCast(decoded.samples), .{
            .sample_rate = decoded.sample_rate,
            .bits_per_sample = decoded.bits_per_sample,
            .subframe_mode = .fixed0,
            .stream_info_mode = .complete,
        });
        defer allocator.free(bytes);
        var reencoded_reader: std.Io.Reader = .fixed(bytes);
        const reencoded = try flacontainer.Stream.read(&reencoded_reader, allocator);
        defer reencoded.deinit(allocator);

        try std.testing.expectEqualSlices(u8, &original.stream_info.md5_signature, &reencoded.stream_info.md5_signature);
        try std.testing.expectEqual(original.stream_info.total_samples, reencoded.stream_info.total_samples);
    }
}

test "encode round-trips real files decoded from libFLAC output, in both modes" {
    const fixtures = [_][]const u8{
        @embedFile("../testdata/tiny.flac"),
        @embedFile("../testdata/stereo.flac"),
        @embedFile("../testdata/bitdepth24.flac"),
        @embedFile("../testdata/bitdepth32.flac"),
        @embedFile("../testdata/multichannel.flac"),
        @embedFile("../testdata/lpcorder6.flac"),
        @embedFile("../testdata/silence.flac"),
    };
    const allocator = std.testing.allocator;
    for (fixtures) |flac_bytes| {
        const decoded = try testing.collect(allocator, flac_bytes);
        defer decoded.deinit(allocator);

        for (both_modes) |mode| {
            try expectRoundTrip(@ptrCast(decoded.samples), .{
                .sample_rate = decoded.sample_rate,
                .bits_per_sample = decoded.bits_per_sample,
                .block_size = 16,
                .subframe_mode = mode,
                .stream_info_mode = .complete,
            });
        }
    }
}

test "encode in fixed0 mode falls back to VERBATIM for a block with a sample of -2^31" {
    const allocator = std.testing.allocator;
    var channel = @as([32]i64, @splat(0));
    channel[3] = std.math.minInt(i32); // first block only
    channel[20] = std.math.maxInt(i32); // second block: still a valid residual
    const samples = [_][]const i64{&channel};
    const bytes = try encodeToBytes(allocator, &samples, .{
        .sample_rate = 44100,
        .bits_per_sample = 32,
        .block_size = 16,
        .subframe_mode = .fixed0,
        .stream_info_mode = .complete,
    });
    defer allocator.free(bytes);

    const parsed = try testing.readFrames(allocator, bytes);
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), parsed.items.len);
    try std.testing.expectEqual(audio.SubframeType.verbatim, parsed.items[0].subframes[0].header.subframe_type);
    try std.testing.expectEqual(audio.SubframeType{ .fixed = 0 }, parsed.items[1].subframes[0].header.subframe_type);

    try expectRoundTrip(&samples, .{
        .sample_rate = 44100,
        .bits_per_sample = 32,
        .block_size = 16,
        .subframe_mode = .fixed0,
        .stream_info_mode = .complete,
    });
}

test "encode rejects invalid input before writing anything" {
    const allocator = std.testing.allocator;
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);

    const ok = [_]i64{ 1, 2, 3 };
    const base = Options{
        .sample_rate = 44100,
        .bits_per_sample = 16,
        .subframe_mode = .verbatim,
        .stream_info_mode = .unknown,
    };
    const one_channel = [_][]const i64{&ok};

    try std.testing.expectError(error.InvalidChannelCount, encode(allocator, &writer, &.{}, base));
    const nine: [9][]const i64 = @splat(&ok);
    try std.testing.expectError(error.InvalidChannelCount, encode(allocator, &writer, &nine, base));

    var options = base;
    options.bits_per_sample = 3;
    try std.testing.expectError(error.InvalidBitsPerSample, encode(allocator, &writer, &one_channel, options));
    options.bits_per_sample = 33;
    try std.testing.expectError(error.InvalidBitsPerSample, encode(allocator, &writer, &one_channel, options));
    options = base;
    options.sample_rate = 0;
    try std.testing.expectError(error.InvalidSampleRate, encode(allocator, &writer, &one_channel, options));
    options = base;
    options.block_size = 15;
    try std.testing.expectError(error.InvalidBlockSize, encode(allocator, &writer, &one_channel, options));

    const short = [_]i64{1};
    const uneven = [_][]const i64{ &ok, &short };
    try std.testing.expectError(error.ChannelLengthMismatch, encode(allocator, &writer, &uneven, base));
    const empty = [_][]const i64{&.{}};
    try std.testing.expectError(error.EmptyStream, encode(allocator, &writer, &empty, base));

    const too_big = [_]i64{32768};
    const too_small = [_]i64{-32769};
    try std.testing.expectError(error.SampleOutOfRange, encode(allocator, &writer, &[_][]const i64{&too_big}, base));
    try std.testing.expectError(error.SampleOutOfRange, encode(allocator, &writer, &[_][]const i64{&too_small}, base));

    try std.testing.expectEqual(@as(usize, 0), writer.end);
}

test "riceParameter picks the parameter with the shortest code" {
    // All zeros fold to 0: parameter 0 costs 1 bit each.
    try std.testing.expectEqual(@as(u5, 0), riceParameter(&(@as([16]i32, @splat(0)))));
    try std.testing.expectEqual(@as(u5, 0), riceParameter(&.{}));

    // Brute force: no other parameter may beat the chosen one.
    var prng = std.Random.DefaultPrng.init(42);
    const random = prng.random();
    for ([_]i32{ 1, 5, 100, 5000, 1 << 20, 1 << 30 }) |magnitude| {
        var values: [64]i32 = undefined;
        for (&values) |*value| value.* = random.intRangeAtMost(i32, -magnitude, magnitude);
        const chosen = riceParameter(&values);
        for (0..max_rice_parameter + 1) |parameter| {
            try std.testing.expect(riceCost(&values, chosen) <= riceCost(&values, @intCast(parameter)));
        }
    }

    // The extremes of the allowed residual range stay in the 5-bit method.
    const extremes = [_]i32{ std.math.maxInt(i32), -std.math.maxInt(i32) };
    try std.testing.expect(riceParameter(&extremes) <= max_rice_parameter);
}

/// The length in bits of `values` Rice-coded with `parameter`.
fn riceCost(values: []const i32, parameter: u5) u64 {
    var cost: u64 = 0;
    for (values) |value| {
        const wide: i64 = value;
        const folded: u64 = if (wide >= 0) @as(u64, @intCast(wide)) << 1 else (@as(u64, @intCast(-wide)) << 1) - 1;
        cost += (folded >> parameter) + 1 + parameter;
    }
    return cost;
}
