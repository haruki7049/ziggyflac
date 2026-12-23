const std = @import("std");
const flacontainer = @import("flacontainer");
const subframe = @import("./subframe.zig");
const channel = @import("./channel.zig");
const encoder = @import("./encoder.zig");
const md5 = @import("./md5.zig");
const testing = @import("./testing.zig");

/// The PCM samples of one frame, as returned by `Decoder.next`.
///
/// This type is owned by `ziggyflac`; it deliberately does not match any
/// other project's PCM type (see the `ziggyflac: Decode a FLAC stream into
/// PCM samples` issue for why that integration is deferred).
pub const DecodedFrame = struct {
    /// Planar PCM samples: `samples[channel][index]` holds the frame's samples
    /// of that channel, in playback order. Every channel has the same length,
    /// the frame's block size. Owned by this `DecodedFrame` and freed by
    /// `deinit`.
    samples: [][]i64,

    /// Frees `samples`. `allocator` must be the one passed to `Decoder.init`.
    pub fn deinit(self: DecodedFrame, allocator: std.mem.Allocator) void {
        for (self.samples) |channel_samples| allocator.free(channel_samples);
        allocator.free(self.samples);
    }
};

/// Errors of turning a parsed frame into samples.
pub const DecodeError = subframe.DecodeError || channel.DecodeError || error{
    /// A frame's channel count, after undoing its channel decorrelation,
    /// did not match STREAMINFO's declared channel count.
    ChannelCountMismatch,
    /// A frame header declared a bit depth other than STREAMINFO's (RFC 9639
    /// Section 9 lets a decoder stop decoding on such a change).
    BitsPerSampleMismatch,
    /// A decoded sample does not fit the frame's bit depth, which makes the
    /// frame invalid (RFC 9639 Section 5).
    SampleOutOfRange,
};

/// Decodes a FLAC stream one frame at a time, so that memory use does not grow
/// with the length of the stream.
///
/// The format of the samples is STREAMINFO's, found in `stream.stream_info`.
/// A frame header must refer to STREAMINFO's sample rate or state the same one,
/// and likewise for the bit depth, so a stream that changes either is rejected.
/// Each frame's samples must fit that bit depth.
/// Each frame's block size is checked against STREAMINFO's minimum and maximum
/// block sizes (RFC 9639 Section 8.2).
/// The STREAMINFO MD5 signature is compared with the decoded samples at the end
/// of the stream, unless it is all zeros (unknown).
/// The total sample count is compared with them, unless it is 0 (unknown).
/// Every frame's coded number must match its position in the stream.
/// A fixed block size stream must have equal minimum and maximum block sizes in
/// STREAMINFO.
pub const Decoder = struct {
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    /// The metadata of the stream. Owned by this `Decoder` and freed by `deinit`.
    stream: flacontainer.Stream,
    /// The number of interchannel samples of the frames decoded so far.
    samples_decoded: u64 = 0,
    /// Whether a frame below STREAMINFO's minimum block size was decoded,
    /// which only the last frame of a stream may be.
    short_frame_decoded: bool = false,
    /// The blocking strategy of the first frame, or `null` before it has been
    /// read. Every later frame must have the same one.
    blocking_strategy: ?flacontainer.audio.BlockingStrategy = null,
    /// The number of frames decoded so far.
    frames_decoded: u64 = 0,
    /// The MD5 state over the samples decoded so far. Left empty if
    /// STREAMINFO's MD5 signature is unknown.
    md5_hasher: std.crypto.hash.Md5 = .init(.{}),

    /// Errors returned by `init`.
    pub const InitError = flacontainer.Stream.ReadError;

    /// Errors returned by `next`.
    pub const NextError = flacontainer.Stream.NextFrameError || DecodeError || error{
        /// The frames did not hold the number of interchannel samples that
        /// STREAMINFO declares (RFC 9639 Section 8.2), for example because
        /// the stream was cut at a frame boundary.
        SampleCountMismatch,
        /// A frame's blocking strategy bit differed from the first frame's.
        /// The bit must not change during a stream (RFC 9639 Section 9.1).
        BlockingStrategyChanged,
        /// The frames say fixed block size, but STREAMINFO's minimum and
        /// maximum block sizes differ. RFC 9639 Section 8.2 says that equal
        /// sizes mean a fixed block size stream, but it does not require a
        /// decoder to reject a fixed block size stream with unequal ones.
        BlockingStrategyMismatch,
        /// A frame's coded number is not the number of frames (fixed block
        /// size) or interchannel samples (variable block size) preceding it
        /// (RFC 9639 Section 9.1.5), for example because frames are missing,
        /// repeated, or out of order.
        CodedNumberMismatch,
        /// The MD5 signature of the decoded samples differs from STREAMINFO's
        /// (RFC 9639 Section 8.2), so the audio is not what was encoded.
        Md5Mismatch,
        /// A frame header's sample rate differed from STREAMINFO's. RFC 9639
        /// Sections 8.2 and 9 let a decoder stop on such a stream.
        SampleRateMismatch,
    };

    /// Reads the marker and the metadata blocks from `reader` (see
    /// `flacontainer.Stream.read`). `reader` must outlive the `Decoder`, and
    /// must not be read by anything else while the `Decoder` is in use.
    ///
    /// The buffer of `reader` must hold at least 16 bytes, or
    /// `error.ReaderBufferTooSmall` is returned. A `std.Io.Reader.fixed` reader
    /// of any length is accepted.
    ///
    /// `allocator` backs the metadata, every parsed frame, and every
    /// `DecodedFrame`. The returned value must be freed with `deinit`.
    pub fn init(allocator: std.mem.Allocator, reader: *std.Io.Reader) InitError!Decoder {
        return .{
            .allocator = allocator,
            .reader = reader,
            .stream = try flacontainer.Stream.read(reader, allocator),
        };
    }

    /// Frees the metadata. Frames returned by `next` are not freed: each one
    /// belongs to the caller.
    pub fn deinit(self: *Decoder) void {
        self.stream.deinit(self.allocator);
    }

    /// Reads and decodes the next frame - subframe prediction, wasted bits,
    /// and channel decorrelation (RFC 9639 Sections 9.2 and 4.2) - or returns
    /// `null` at the end of the stream. A truncated frame or a CRC mismatch is
    /// an error. After an error, no further frame can be read.
    ///
    /// Returns `error.BlockingStrategyChanged` for a frame whose blocking
    /// strategy bit differs from the first frame's.
    ///
    /// Returns `error.BlockingStrategyMismatch` for a fixed block size frame if
    /// STREAMINFO's minimum and maximum block sizes differ. This is stricter
    /// than RFC 9639: Section 8.2 says that equal sizes mean a fixed block size
    /// stream, not that a fixed block size stream must have equal sizes, and
    /// Section 9.1 makes the blocking strategy bit what tells the two apart.
    /// Such a STREAMINFO block is usually damaged, and reference `flac` reads
    /// the coded numbers of such a stream as sample numbers.
    ///
    /// Returns `error.SampleRateMismatch` for a frame whose header states a
    /// sample rate other than STREAMINFO's, including any rate when
    /// STREAMINFO's is 0. A header that refers to STREAMINFO is accepted.
    ///
    /// Returns `error.BitsPerSampleMismatch` for a frame whose header declares
    /// a bit depth other than STREAMINFO's. A header that takes the bit depth
    /// from STREAMINFO (code 0b000) always matches.
    ///
    /// Returns `error.SampleOutOfRange` for a frame with a decoded sample
    /// outside the signed range of the bit depth.
    ///
    /// Returns `error.InvalidBlockSize` for a frame above STREAMINFO's maximum
    /// block size. Only the last frame may be below the minimum block size,
    /// which includes every frame of 1 to 15 samples (RFC 9639 Section 9.1.6).
    /// A short frame is known not to be the last one only when another frame
    /// follows it, so the short frame is returned, and the error is returned by
    /// the call that reads the following frame.
    ///
    /// Returns `error.CodedNumberMismatch` for a frame whose coded number is
    /// not the number of frames (fixed block size) or interchannel samples
    /// (variable block size) preceding it, counted from the first frame of
    /// `reader`. A stream that starts in the middle of a longer one without
    /// renumbered frames is therefore rejected.
    ///
    /// Unless STREAMINFO's total sample count is 0 (unknown), returns
    /// `error.SampleCountMismatch` for a frame that exceeds that count, and at
    /// the end of a stream that holds fewer samples.
    ///
    /// Unless STREAMINFO's MD5 signature is all zeros (unknown), returns
    /// `error.Md5Mismatch` at the end of the stream, in place of `null`, if the
    /// decoded samples do not match it. Every frame has been returned by then,
    /// so samples must not be trusted before `next` has returned `null`. The
    /// samples are hashed at STREAMINFO's bit depth.
    ///
    /// The caller owns the returned frame and must free it with
    /// `DecodedFrame.deinit`. The `Decoder` keeps no reference to it.
    pub fn next(self: *Decoder) NextError!?DecodedFrame {
        const stream_info = self.stream.stream_info;
        const total_samples = stream_info.total_samples;
        const frame = try self.stream.nextFrame(self.reader, self.allocator) orelse {
            if (total_samples != 0 and self.samples_decoded != total_samples) return error.SampleCountMismatch;
            if (hasMd5(stream_info)) {
                // `final` consumes the state, so finalize a copy: `next` may be
                // called again after the end of the stream.
                var hasher = self.md5_hasher;
                var signature: [16]u8 = undefined;
                hasher.final(&signature);
                if (!std.mem.eql(u8, &signature, &stream_info.md5_signature)) return error.Md5Mismatch;
            }
            return null;
        };
        const blocking_strategy = self.blocking_strategy orelse frame.header.blocking_strategy;
        if (frame.header.blocking_strategy != blocking_strategy) {
            frame.deinit(self.allocator);
            return error.BlockingStrategyChanged;
        }
        self.blocking_strategy = blocking_strategy;
        if (blocking_strategy == .fixed and stream_info.min_block_size != stream_info.max_block_size) {
            frame.deinit(self.allocator);
            return error.BlockingStrategyMismatch;
        }
        const expected_number = switch (frame.header.blocking_strategy) {
            .fixed => self.frames_decoded,
            .variable => self.samples_decoded,
        };
        if (frame.header.coded_number != expected_number) {
            frame.deinit(self.allocator);
            return error.CodedNumberMismatch;
        }
        if (frame.header.sample_rate) |sample_rate| {
            if (sample_rate != stream_info.sample_rate) {
                frame.deinit(self.allocator);
                return error.SampleRateMismatch;
            }
        }
        const block_size = frame.header.block_size;
        if (self.short_frame_decoded or block_size > stream_info.max_block_size) {
            frame.deinit(self.allocator);
            return error.InvalidBlockSize;
        }
        const decoded = try decodeFrame(self.allocator, frame, stream_info);
        errdefer decoded.deinit(self.allocator);
        self.frames_decoded += 1;
        self.samples_decoded += decoded.samples[0].len;
        if (total_samples != 0 and self.samples_decoded > total_samples) return error.SampleCountMismatch;
        if (hasMd5(stream_info)) md5.update(&self.md5_hasher, decoded.samples, stream_info.bits_per_sample);
        self.short_frame_decoded = block_size < stream_info.min_block_size;
        return decoded;
    }
};

/// Whether STREAMINFO carries an MD5 signature: all zeros means that it is not
/// known (RFC 9639 Section 8.2).
fn hasMd5(stream_info: flacontainer.metadata.StreamInfo) bool {
    return !std.mem.allEqual(u8, &stream_info.md5_signature, 0);
}

/// Turns `frame` into samples. Takes ownership of `frame`, and frees it before
/// undoing the channel decorrelation, so that no more than the parsed frame and
/// one set of samples, or two sets of samples, are alive at once.
fn decodeFrame(
    allocator: std.mem.Allocator,
    frame: flacontainer.audio.Frame,
    stream_info: flacontainer.metadata.StreamInfo,
) DecodeError!DecodedFrame {
    var frame_alive = true;
    defer if (frame_alive) frame.deinit(allocator);

    // A header without a bit depth takes STREAMINFO's (RFC 9639 Section 9.1.4).
    const bits_per_sample = stream_info.bits_per_sample;
    if (frame.header.bits_per_sample) |frame_bits| {
        if (frame_bits != bits_per_sample) return error.BitsPerSampleMismatch;
    }

    const subframe_samples = try allocator.alloc([]i64, frame.subframes.len);
    var subframes_filled: usize = 0;
    defer {
        for (subframe_samples[0..subframes_filled]) |samples| allocator.free(samples);
        allocator.free(subframe_samples);
    }
    for (frame.subframes) |sub| {
        subframe_samples[subframes_filled] = try subframe.decode(allocator, sub, frame.header.block_size);
        subframes_filled += 1;
    }

    const channel_assignment = frame.header.channel_assignment;
    frame.deinit(allocator);
    frame_alive = false;

    const result: DecodedFrame = .{ .samples = try channel.decode(allocator, channel_assignment, subframe_samples) };
    errdefer result.deinit(allocator);
    if (result.samples.len != stream_info.channels) return error.ChannelCountMismatch;
    try verifySampleRange(result.samples, bits_per_sample);
    return result;
}

/// Checks that every sample is in the signed range of `bits_per_sample` bits.
///
/// Checking the restored channels also covers the subframes: a side or mid
/// sample that does not fit its subframe cannot restore two channels that both
/// fit, and the wasted-bits shift has already been undone.
fn verifySampleRange(channels: []const []const i64, bits_per_sample: u6) error{SampleOutOfRange}!void {
    const max = (@as(i64, 1) << (bits_per_sample - 1)) - 1;
    const min = -max - 1;
    for (channels) |samples| {
        for (samples) |sample| {
            if (sample < min or sample > max) return error.SampleOutOfRange;
        }
    }
}

fn testStreamInfo(channels: u4, sample_rate: u20, bits_per_sample: u6) flacontainer.metadata.StreamInfo {
    return .{
        .min_block_size = 16,
        .max_block_size = 16,
        .min_frame_size = 0,
        .max_frame_size = 0,
        .sample_rate = sample_rate,
        .channels = channels,
        .bits_per_sample = bits_per_sample,
        .total_samples = 0,
        .md5_signature = @splat(0),
    };
}

/// Builds a frame of VERBATIM subframes, one per channel, from `raws`, and
/// appends it to `out` as the first frame of a stream, for tests only.
fn appendVerbatimFrame(
    out: *std.ArrayList(u8),
    channel_assignment: flacontainer.audio.ChannelAssignment,
    raws: []const []const i64,
) !void {
    try appendNumberedFrame(out, .fixed, 0, channel_assignment, raws);
}

/// Like `appendVerbatimFrame`, with the frame's blocking strategy and coded
/// number, for tests only.
fn appendNumberedFrame(
    out: *std.ArrayList(u8),
    blocking_strategy: flacontainer.audio.BlockingStrategy,
    coded_number: u36,
    channel_assignment: flacontainer.audio.ChannelAssignment,
    raws: []const []const i64,
) !void {
    try appendRatedFrame(out, blocking_strategy, coded_number, null, channel_assignment, raws);
}

/// Like `appendNumberedFrame`, with the sample rate that the frame header
/// states, or `null` to refer to STREAMINFO, for tests only.
fn appendRatedFrame(
    out: *std.ArrayList(u8),
    blocking_strategy: flacontainer.audio.BlockingStrategy,
    coded_number: u36,
    sample_rate: ?u32,
    channel_assignment: flacontainer.audio.ChannelAssignment,
    raws: []const []const i64,
) !void {
    const allocator = std.testing.allocator;
    var subframes: [8]flacontainer.audio.Subframe = undefined;
    for (subframes[0..raws.len], raws) |*sub, raw| {
        sub.* = .{
            .header = .{ .subframe_type = .verbatim, .wasted_bits = 0 },
            .body = .{ .verbatim = @constCast(raw) },
        };
    }
    const frame: flacontainer.audio.Frame = .{
        .header = .{
            .blocking_strategy = blocking_strategy,
            .block_size = @intCast(raws[0].len),
            .sample_rate = sample_rate,
            .channel_assignment = channel_assignment,
            .bits_per_sample = null,
            .coded_number = coded_number,
        },
        .subframes = subframes[0..raws.len],
    };
    try frame.write(allocator, out, 16);
}

/// The bytes of a 16-bit stream of `channels` channels up to its first frame,
/// for tests only.
fn testStreamStart(channels: u4) !std.ArrayList(u8) {
    return testStreamStartWithTotal(channels, 0);
}

/// Like `testStreamStart`, with STREAMINFO declaring `total_samples`, for
/// tests only.
fn testStreamStartWithTotal(channels: u4, total_samples: u36) !std.ArrayList(u8) {
    var stream_info = testStreamInfo(channels, 8_000, 16);
    stream_info.total_samples = total_samples;
    return testStreamStartWithInfo(stream_info);
}

/// The marker and `stream_info` as the only metadata block, for tests only.
fn testStreamStartWithInfo(stream_info: flacontainer.metadata.StreamInfo) !std.ArrayList(u8) {
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer buffer.deinit();
    try flacontainer.writeMarker(&buffer.writer);
    try (flacontainer.metadata.Header{
        .is_last = true,
        .block_type = .stream_info,
        .length = flacontainer.metadata.StreamInfo.body_length,
    }).write(&buffer.writer);
    try stream_info.write(&buffer.writer);
    return buffer.toArrayList();
}

test "Decoder accepts a frame header that agrees with or refers to STREAMINFO's sample rate" {
    // STREAMINFO declares 8 kHz.
    var bytes = try testStreamStart(1);
    defer bytes.deinit(std.testing.allocator);
    const samples: [16]i64 = @splat(1);
    for ([_]?u32{ 8_000, null }, 0..) |sample_rate, number| {
        try appendRatedFrame(&bytes, .fixed, @intCast(number), sample_rate, .{ .independent = 1 }, &.{&samples});
    }

    var reader: std.Io.Reader = .fixed(bytes.items);
    var decoder = try Decoder.init(std.testing.allocator, &reader);
    defer decoder.deinit();

    for (0..2) |_| {
        const frame = (try decoder.next()).?;
        frame.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(null, try decoder.next());
}

test "Decoder rejects a frame whose sample rate differs from STREAMINFO's" {
    for ([_]u20{ 8_000, 0 }) |declared| {
        var bytes = try testStreamStartWithInfo(testStreamInfo(1, declared, 16));
        defer bytes.deinit(std.testing.allocator);
        const samples: [16]i64 = @splat(1);
        try appendRatedFrame(&bytes, .fixed, 0, null, .{ .independent = 1 }, &.{&samples});
        try appendRatedFrame(&bytes, .fixed, 1, 16_000, .{ .independent = 1 }, &.{&samples});

        var reader: std.Io.Reader = .fixed(bytes.items);
        var decoder = try Decoder.init(std.testing.allocator, &reader);
        defer decoder.deinit();

        const frame = (try decoder.next()).?;
        frame.deinit(std.testing.allocator);
        try std.testing.expectError(error.SampleRateMismatch, decoder.next());
    }
}

test "Decoder returns one frame at a time" {
    var bytes = try testStreamStart(2);
    defer bytes.deinit(std.testing.allocator);
    for ([_][2]i64{ .{ 1, 10 }, .{ 2, 20 } }, 0..) |values, number| {
        const left: [16]i64 = @splat(values[0]);
        const right: [16]i64 = @splat(values[1]);
        try appendNumberedFrame(&bytes, .fixed, @intCast(number), .{ .independent = 2 }, &.{ &left, &right });
    }

    var reader: std.Io.Reader = .fixed(bytes.items);
    var decoder = try Decoder.init(std.testing.allocator, &reader);
    defer decoder.deinit();

    for ([_][2]i64{ .{ 1, 10 }, .{ 2, 20 } }) |values| {
        const frame = (try decoder.next()).?;
        defer frame.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 2), frame.samples.len);
        try std.testing.expectEqualSlices(i64, &@as([16]i64, @splat(values[0])), frame.samples[0]);
        try std.testing.expectEqualSlices(i64, &@as([16]i64, @splat(values[1])), frame.samples[1]);
    }
    try std.testing.expectEqual(null, try decoder.next());
}

test "Decoder rejects a stream that ends with fewer samples than STREAMINFO declares" {
    var bytes = try testStreamStartWithTotal(1, 4);
    defer bytes.deinit(std.testing.allocator);
    try appendVerbatimFrame(&bytes, .{ .independent = 1 }, &.{&.{ 1, 2 }});

    var reader: std.Io.Reader = .fixed(bytes.items);
    var decoder = try Decoder.init(std.testing.allocator, &reader);
    defer decoder.deinit();

    const frame = (try decoder.next()).?;
    frame.deinit(std.testing.allocator);
    try std.testing.expectError(error.SampleCountMismatch, decoder.next());
}

test "Decoder rejects a frame that exceeds STREAMINFO's total sample count" {
    var bytes = try testStreamStartWithTotal(1, 24);
    defer bytes.deinit(std.testing.allocator);
    const samples: [16]i64 = @splat(1);
    try appendVerbatimFrame(&bytes, .{ .independent = 1 }, &.{&samples});
    try appendNumberedFrame(&bytes, .fixed, 1, .{ .independent = 1 }, &.{&samples});

    var reader: std.Io.Reader = .fixed(bytes.items);
    var decoder = try Decoder.init(std.testing.allocator, &reader);
    defer decoder.deinit();

    const frame = (try decoder.next()).?;
    frame.deinit(std.testing.allocator);
    try std.testing.expectError(error.SampleCountMismatch, decoder.next());
}

test "Decoder rejects a frame number that does not follow the previous one" {
    const block: [16]i64 = @splat(1);
    // A gap, a repeated number, and a step back.
    const cases = [_][3]u36{ .{ 0, 2, 3 }, .{ 0, 0, 1 }, .{ 0, 1, 0 } };
    for (cases) |numbers| {
        var bytes = try testStreamStart(1);
        defer bytes.deinit(std.testing.allocator);
        for (numbers) |number| {
            try appendNumberedFrame(&bytes, .fixed, number, .{ .independent = 1 }, &.{&block});
        }

        try std.testing.expectError(error.CodedNumberMismatch, testing.collect(std.testing.allocator, bytes.items));
    }
}

test "Decoder rejects a stream whose first frame is not number 0" {
    const block: [16]i64 = @splat(1);
    for ([_]flacontainer.audio.BlockingStrategy{ .fixed, .variable }) |blocking_strategy| {
        var bytes = try testStreamStart(1);
        defer bytes.deinit(std.testing.allocator);
        try appendNumberedFrame(&bytes, blocking_strategy, 1, .{ .independent = 1 }, &.{&block});

        try std.testing.expectError(error.CodedNumberMismatch, testing.collect(std.testing.allocator, bytes.items));
    }
}

test "Decoder accepts variable block size frames numbered by sample" {
    const first: [16]i64 = @splat(1);
    const second: [32]i64 = @splat(2);
    var stream_info = testStreamInfo(1, 8_000, 16);
    stream_info.max_block_size = 32;
    var bytes = try testStreamStartWithInfo(stream_info);
    defer bytes.deinit(std.testing.allocator);
    try appendNumberedFrame(&bytes, .variable, 0, .{ .independent = 1 }, &.{&first});
    try appendNumberedFrame(&bytes, .variable, 16, .{ .independent = 1 }, &.{&second});
    try appendNumberedFrame(&bytes, .variable, 48, .{ .independent = 1 }, &.{&.{3}});

    const decoded = try testing.collect(std.testing.allocator, bytes.items);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqualSlices(i64, &(first ++ second ++ [_]i64{3}), decoded.samples[0]);
}

test "Decoder rejects a variable block size frame numbered by frame" {
    const block: [16]i64 = @splat(1);
    var bytes = try testStreamStart(1);
    defer bytes.deinit(std.testing.allocator);
    try appendNumberedFrame(&bytes, .variable, 0, .{ .independent = 1 }, &.{&block});
    try appendNumberedFrame(&bytes, .variable, 1, .{ .independent = 1 }, &.{&block});

    try std.testing.expectError(error.CodedNumberMismatch, testing.collect(std.testing.allocator, bytes.items));
}

test "Decoder rejects a real FLAC file cut at a frame boundary" {
    const bytes = @embedFile("../testdata/multiframe.flac");
    var reader: std.Io.Reader = .fixed(bytes);
    const container_stream = try flacontainer.Stream.read(&reader, std.testing.allocator);
    defer container_stream.deinit(std.testing.allocator);
    // Skip to the end of the third frame: 96 of the 100 samples.
    for (0..3) |_| {
        const frame = (try container_stream.nextFrame(&reader, std.testing.allocator)).?;
        frame.deinit(std.testing.allocator);
    }

    try std.testing.expectError(error.SampleCountMismatch, testing.collect(std.testing.allocator, bytes[0..reader.seek]));
}

test "Decoder undoes a frame's channel decorrelation" {
    var bytes = try testStreamStart(2);
    defer bytes.deinit(std.testing.allocator);
    try appendVerbatimFrame(&bytes, .left_side, &.{ &.{ 10, 20 }, &.{ 3, 5 } });

    const decoded = try testing.collect(std.testing.allocator, bytes.items);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqualSlices(i64, &.{ 10, 20 }, decoded.samples[0]);
    try std.testing.expectEqualSlices(i64, &.{ 7, 15 }, decoded.samples[1]);
}

test "Decoder rejects a frame whose channel count differs from STREAMINFO" {
    var bytes = try testStreamStart(2);
    defer bytes.deinit(std.testing.allocator);
    try appendVerbatimFrame(&bytes, .{ .independent = 1 }, &.{&.{5}});

    try std.testing.expectError(error.ChannelCountMismatch, testing.collect(std.testing.allocator, bytes.items));
}

test "Decoder undoes the decorrelation frame by frame, not once for the whole stream" {
    // Frame 0 is independent; frame 1 is left_side. If the decoder assumed a
    // single stream-wide channel assignment (e.g. read from the first frame
    // only), it would misinterpret frame 1's samples.
    var bytes = try testStreamStart(2);
    defer bytes.deinit(std.testing.allocator);
    const fives: [16]i64 = @splat(5);
    const minus_fives: [16]i64 = @splat(-5);
    try appendVerbatimFrame(&bytes, .{ .independent = 2 }, &.{ &fives, &minus_fives });
    try appendNumberedFrame(&bytes, .fixed, 1, .left_side, &.{ &.{ 10, 20 }, &.{ 3, 5 } });

    const decoded = try testing.collect(std.testing.allocator, bytes.items);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqualSlices(i64, &(fives ++ [_]i64{ 10, 20 }), decoded.samples[0]);
    try std.testing.expectEqualSlices(i64, &(minus_fives ++ [_]i64{ 7, 15 }), decoded.samples[1]);
}

/// Like `appendVerbatimFrame`, with one FIXED order 2 subframe per element of
/// `warmups`, each followed by zero residuals, for tests only.
fn appendFixedFrame(
    out: *std.ArrayList(u8),
    wasted_bits: u6,
    warmups: []const [2]i64,
) !void {
    const allocator = std.testing.allocator;
    var residual = [_]i32{ 0, 0 };
    var warmup_buffers: [8][2]i64 = undefined;
    var subframes: [8]flacontainer.audio.Subframe = undefined;
    for (subframes[0..warmups.len], warmup_buffers[0..warmups.len], warmups) |*sub, *buffer, warmup| {
        buffer.* = warmup;
        sub.* = .{
            .header = .{ .subframe_type = .{ .fixed = 2 }, .wasted_bits = wasted_bits },
            .body = .{ .fixed = .{ .warmup = buffer, .residual = .{ .values = &residual, .rice_parameter = 0 } } },
        };
    }
    const frame: flacontainer.audio.Frame = .{
        .header = .{
            .blocking_strategy = .fixed,
            .block_size = 4,
            .sample_rate = null,
            .channel_assignment = .{ .independent = @intCast(warmups.len) },
            .bits_per_sample = null,
            .coded_number = 0,
        },
        .subframes = subframes[0..warmups.len],
    };
    try frame.write(allocator, out, 16);
}

test "Decoder rejects a predicted sample that exceeds the bit depth" {
    // The order 2 predictor extrapolates the warmup samples to twice the step.
    const cases = [_]struct { wasted_bits: u6, warmup: [2]i64 }{
        .{ .wasted_bits = 0, .warmup = .{ 0, 32767 } },
        .{ .wasted_bits = 0, .warmup = .{ 0, -32768 } },
        // The samples fit before the wasted bits are added back, not after.
        .{ .wasted_bits = 2, .warmup = .{ 0, 8191 } },
    };
    for (cases) |case| {
        var bytes = try testStreamStart(1);
        defer bytes.deinit(std.testing.allocator);
        try appendFixedFrame(&bytes, case.wasted_bits, &.{case.warmup});

        try std.testing.expectError(error.SampleOutOfRange, testing.collect(std.testing.allocator, bytes.items));
    }
}

test "Decoder rejects a decorrelated sample that exceeds the bit depth" {
    // Every subframe sample fits its subframe, the restored left or right
    // channel does not.
    const cases = [_]struct { assignment: flacontainer.audio.ChannelAssignment, first: i64, second: i64 }{
        .{ .assignment = .left_side, .first = 32767, .second = -1 },
        .{ .assignment = .right_side, .first = 1, .second = 32767 },
        .{ .assignment = .mid_side, .first = 32767, .second = 2 },
    };
    for (cases) |case| {
        var bytes = try testStreamStart(2);
        defer bytes.deinit(std.testing.allocator);
        try appendVerbatimFrame(&bytes, case.assignment, &.{ &.{case.first}, &.{case.second} });

        try std.testing.expectError(error.SampleOutOfRange, testing.collect(std.testing.allocator, bytes.items));
    }
}

test "Decoder accepts decorrelated samples at both ends of the bit depth" {
    var bytes = try testStreamStart(2);
    defer bytes.deinit(std.testing.allocator);
    try appendVerbatimFrame(&bytes, .left_side, &.{ &.{ -32768, 32767 }, &.{ -65535, 65535 } });

    const decoded = try testing.collect(std.testing.allocator, bytes.items);
    defer decoded.deinit(std.testing.allocator);

    try std.testing.expectEqualSlices(i64, &.{ -32768, 32767 }, decoded.samples[0]);
    try std.testing.expectEqualSlices(i64, &.{ 32767, -32768 }, decoded.samples[1]);
}

/// Appends a one-sample mono frame whose header declares `header_bits` as its
/// bit depth, or takes STREAMINFO's if it is `null`, for tests only. The sample
/// is written with `sample_width` bits.
fn appendDepthFrame(out: *std.ArrayList(u8), header_bits: ?u6, sample_width: u6) !void {
    var samples = [_]i64{5};
    var subframes = [_]flacontainer.audio.Subframe{
        .{ .header = .{ .subframe_type = .verbatim, .wasted_bits = 0 }, .body = .{ .verbatim = &samples } },
    };
    const frame: flacontainer.audio.Frame = .{
        .header = .{
            .blocking_strategy = .fixed,
            .block_size = 1,
            .sample_rate = null,
            .channel_assignment = .{ .independent = 1 },
            .bits_per_sample = header_bits,
            .coded_number = 0,
        },
        .subframes = &subframes,
    };
    try frame.write(std.testing.allocator, out, sample_width);
}

test "Decoder rejects a frame whose bit depth differs from STREAMINFO" {
    // Both a lower and a higher bit depth than STREAMINFO's 16 bits.
    for ([_]u6{ 8, 24 }) |bits_per_sample| {
        var bytes = try testStreamStart(1);
        defer bytes.deinit(std.testing.allocator);
        try appendDepthFrame(&bytes, bits_per_sample, bits_per_sample);

        try std.testing.expectError(error.BitsPerSampleMismatch, testing.collect(std.testing.allocator, bytes.items));
    }
}

test "Decoder accepts a frame that declares STREAMINFO's bit depth or takes it from there" {
    for ([_]?u6{ 16, null }) |header_bits| {
        var bytes = try testStreamStart(1);
        defer bytes.deinit(std.testing.allocator);
        try appendDepthFrame(&bytes, header_bits, 16);

        const decoded = try testing.collect(std.testing.allocator, bytes.items);
        defer decoded.deinit(std.testing.allocator);

        try std.testing.expectEqualSlices(i64, &.{5}, decoded.samples[0]);
    }
}

/// A mono 16-bit stream whose STREAMINFO declares `min_block_size` and
/// `max_block_size`, holding one silent frame per element of `frame_sizes`,
/// for tests only. The frames are fixed block size ones if the two sizes are
/// equal, and variable block size ones otherwise.
fn testStreamWithFrameSizes(
    min_block_size: u16,
    max_block_size: u16,
    frame_sizes: []const u16,
) !std.ArrayList(u8) {
    var stream_info = testStreamInfo(1, 8_000, 16);
    stream_info.min_block_size = min_block_size;
    stream_info.max_block_size = max_block_size;
    var bytes = try testStreamStartWithInfo(stream_info);
    errdefer bytes.deinit(std.testing.allocator);
    const silence: [192]i64 = @splat(0);
    const blocking_strategy: flacontainer.audio.BlockingStrategy = if (min_block_size == max_block_size) .fixed else .variable;
    var samples_written: u36 = 0;
    for (frame_sizes, 0..) |frame_size, number| {
        const coded_number: u36 = switch (blocking_strategy) {
            .fixed => @intCast(number),
            .variable => samples_written,
        };
        try appendNumberedFrame(&bytes, blocking_strategy, coded_number, .{ .independent = 1 }, &.{silence[0..frame_size]});
        samples_written += frame_size;
    }
    return bytes;
}

test "Decoder rejects a frame above STREAMINFO's maximum block size" {
    const cases = [_][]const u16{ &.{32}, &.{ 16, 32 }, &.{ 32, 16 } };
    for (cases) |frame_sizes| {
        var bytes = try testStreamWithFrameSizes(16, 16, frame_sizes);
        defer bytes.deinit(std.testing.allocator);

        try std.testing.expectError(error.InvalidBlockSize, testing.collect(std.testing.allocator, bytes.items));
    }
}

test "Decoder rejects a frame below the minimum block size that another frame follows" {
    // RFC 9639 Section 9.1.6 allows 1 to 15 samples in the last frame only,
    // and Section 8.2 the same for any size below STREAMINFO's minimum.
    const cases = [_]struct { min: u16, frame_sizes: []const u16 }{
        .{ .min = 16, .frame_sizes = &.{ 192, 4, 192 } },
        .{ .min = 16, .frame_sizes = &.{ 4, 4 } },
        .{ .min = 64, .frame_sizes = &.{ 16, 64 } },
        .{ .min = 64, .frame_sizes = &.{ 64, 63, 1 } },
        // A fixed block size stream.
        .{ .min = 192, .frame_sizes = &.{ 192, 4, 192 } },
    };
    for (cases) |case| {
        var bytes = try testStreamWithFrameSizes(case.min, 192, case.frame_sizes);
        defer bytes.deinit(std.testing.allocator);

        try std.testing.expectError(error.InvalidBlockSize, testing.collect(std.testing.allocator, bytes.items));
    }
}

test "Decoder accepts a last frame below the minimum block size" {
    const cases = [_]struct { min: u16, frame_sizes: []const u16 }{
        .{ .min = 16, .frame_sizes = &.{1} },
        .{ .min = 16, .frame_sizes = &.{ 192, 15 } },
        .{ .min = 64, .frame_sizes = &.{ 64, 16 } },
        // Every size between the minimum and the maximum, in any order.
        .{ .min = 16, .frame_sizes = &.{ 16, 192, 17, 4 } },
        // A fixed block size stream.
        .{ .min = 192, .frame_sizes = &.{ 192, 192, 15 } },
    };
    for (cases) |case| {
        var bytes = try testStreamWithFrameSizes(case.min, 192, case.frame_sizes);
        defer bytes.deinit(std.testing.allocator);

        const decoded = try testing.collect(std.testing.allocator, bytes.items);
        defer decoded.deinit(std.testing.allocator);

        var total: usize = 0;
        for (case.frame_sizes) |frame_size| total += frame_size;
        try std.testing.expectEqual(total, decoded.samples[0].len);
    }
}

test "Decoder reports data after a short last frame as a broken frame" {
    var bytes = try testStreamWithFrameSizes(16, 16, &.{ 16, 4 });
    defer bytes.deinit(std.testing.allocator);
    // The start of an ID3v1 tag, which is not a frame.
    try bytes.appendSlice(std.testing.allocator, "TAG");

    try std.testing.expectError(error.InvalidSyncCode, testing.collect(std.testing.allocator, bytes.items));
}

test "Decoder rejects a fixed block size stream whose STREAMINFO block sizes differ" {
    const block: [16]i64 = @splat(0);
    const cases = [_]struct { min: u16, max: u16 }{
        .{ .min = 16, .max = 17 },
        .{ .min = 16, .max = 65535 },
    };
    for (cases) |case| {
        var stream_info = testStreamInfo(1, 8_000, 16);
        stream_info.min_block_size = case.min;
        stream_info.max_block_size = case.max;
        var bytes = try testStreamStartWithInfo(stream_info);
        defer bytes.deinit(std.testing.allocator);
        try appendVerbatimFrame(&bytes, .{ .independent = 1 }, &.{&block});

        try std.testing.expectError(error.BlockingStrategyMismatch, testing.collect(std.testing.allocator, bytes.items));
    }
}

test "Decoder accepts a flac file with a short last frame, but not with its maximum block size damaged" {
    // Encoded by reference libFLAC 1.5.0 with a block size of 32: three frames
    // of 32 samples and a last frame of 4.
    const flac_bytes = @embedFile("../testdata/multiframe.flac");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqual(flacontainer.audio.BlockingStrategy.fixed, parsed.items[0].header.blocking_strategy);
    try std.testing.expectEqual(@as(u16, 4), parsed.items[parsed.items.len - 1].header.block_size);

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 100), decoded.samples[0].len);

    // The maximum block size follows the marker (4 bytes), the block header (4)
    // and the minimum block size (2).
    var damaged = flac_bytes.*;
    try std.testing.expectEqual(@as(u16, 32), std.mem.readInt(u16, damaged[10..12], .big));
    std.mem.writeInt(u16, damaged[10..12], 65312, .big);
    try std.testing.expectError(error.BlockingStrategyMismatch, testing.collect(std.testing.allocator, &damaged));
}

test "Decoder rejects a stream that changes its blocking strategy" {
    const block: [16]i64 = @splat(0);
    // The coded number of the second frame is the one its own strategy asks
    // for: the sample number 16, or the frame number 1.
    const cases = [_]struct {
        first: flacontainer.audio.BlockingStrategy,
        second: flacontainer.audio.BlockingStrategy,
        coded_number: u36,
    }{
        .{ .first = .fixed, .second = .variable, .coded_number = 16 },
        .{ .first = .variable, .second = .fixed, .coded_number = 1 },
    };
    for (cases) |case| {
        var bytes = try testStreamStart(1);
        defer bytes.deinit(std.testing.allocator);
        try appendNumberedFrame(&bytes, case.first, 0, .{ .independent = 1 }, &.{&block});
        try appendNumberedFrame(&bytes, case.second, case.coded_number, .{ .independent = 1 }, &.{&block});

        var reader: std.Io.Reader = .fixed(bytes.items);
        var decoder = try Decoder.init(std.testing.allocator, &reader);
        defer decoder.deinit();

        const frame = (try decoder.next()).?;
        frame.deinit(std.testing.allocator);
        try std.testing.expectError(error.BlockingStrategyChanged, decoder.next());
    }
}

/// Reads `bytes` as interleaved little-endian `SampleType`-wide PCM and
/// splits it into `channel_count` planar `i64` sample arrays, for comparing
/// against `testing.Collected.samples` in tests. Owned by the caller and freed
/// the same way as `testing.Collected.samples`.
fn readReferencePcm(comptime SampleType: type, allocator: std.mem.Allocator, bytes: []const u8, channel_count: usize) ![][]i64 {
    const bytes_per_sample = @divExact(@typeInfo(SampleType).int.bits, 8);
    const sample_count = bytes.len / (channel_count * bytes_per_sample);

    const channels = try allocator.alloc([]i64, channel_count);
    var filled: usize = 0;
    errdefer {
        for (channels[0..filled]) |samples| allocator.free(samples);
        allocator.free(channels);
    }
    for (channels) |*samples| {
        samples.* = try allocator.alloc(i64, sample_count);
        filled += 1;
    }

    for (0..sample_count) |i| {
        for (channels, 0..) |samples, ch| {
            const offset = (i * channel_count + ch) * bytes_per_sample;
            samples[i] = std.mem.readInt(SampleType, bytes[offset..][0..bytes_per_sample], .little);
        }
    }
    return channels;
}

test "Decoder reconstructs a real mono FLAC file's PCM samples" {
    // 100 samples, 8 kHz, mono, 16-bit sine wave, from reference libFLAC
    // 1.5.0 (same fixture as flacontainer's "tiny.flac" test); tiny.pcm is
    // its reference PCM output, decoded independently via sox.
    const flac_bytes = @embedFile("../testdata/tiny.flac");
    const pcm_bytes = @embedFile("../testdata/tiny.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a real FLAC file spanning multiple frames, including FIXED, VERBATIM, and wasted bits" {
    // The exact same 100-sample sine wave as "tiny.flac", but encoded with a
    // 32-sample blocksize so it spans 4 frames instead of 1: three 32-sample
    // FIXED-order-4 frames and a final 4-sample VERBATIM frame with
    // wasted_bits=1 (confirmed by inspecting the parsed frames directly).
    // Byte-identical to tiny.flac's own PCM when decoded independently via
    // sox, so tiny.pcm doubles as its reference here too.
    const flac_bytes = @embedFile("../testdata/multiframe.flac");
    const pcm_bytes = @embedFile("../testdata/tiny.pcm");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expect(parsed.items.len > 1);

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a real FLAC file's silence via a real CONSTANT subframe" {
    // 50 samples of digital silence, 8 kHz, mono, 16-bit, from reference
    // libFLAC 1.5.0 (same fixture as flacontainer's "silence.flac" test).
    // The reference is trivially all zeros, so no separate PCM fixture is
    // needed.
    const flac_bytes = @embedFile("../testdata/silence.flac");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(flacontainer.audio.SubframeType.constant, parsed.items[0].subframes[0].header.subframe_type);

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = @as([50]i64, @splat(0));
    try std.testing.expectEqualSlices(i64, &expected, decoded.samples[0]);
}

test "Decoder reconstructs a real FLAC file using left_side channel assignment" {
    // 50 samples, 8 kHz, 2 channels, 16-bit: a mono tone duplicated into both
    // channels, encoded by SoX 14.4.2. Identical channels reliably make SoX's
    // FLAC writer pick left_side (confirmed by inspecting the parsed frame
    // directly) - previously, the only real-encoder stereo fixture
    // (stereo.flac) happened to use independent channel assignment, so
    // left_side/right_side were only exercised by channel.zig's synthetic
    // unit tests.
    const flac_bytes = @embedFile("../testdata/leftside.flac");
    const pcm_bytes = @embedFile("../testdata/leftside.pcm");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(flacontainer.audio.ChannelAssignment.left_side, parsed.items[0].header.channel_assignment);

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 2);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
    try std.testing.expectEqualSlices(i64, expected[1], decoded.samples[1]);
}

test "Decoder reconstructs a real FLAC file using right_side channel assignment" {
    // 50 samples, 8 kHz, 2 channels, 16-bit: the same tone on both channels,
    // one inverted in phase, encoded by SoX 14.4.2. Inverted-phase channels
    // reliably make SoX's FLAC writer pick right_side (confirmed by
    // inspecting the parsed frame directly).
    const flac_bytes = @embedFile("../testdata/rightside.flac");
    const pcm_bytes = @embedFile("../testdata/rightside.pcm");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(flacontainer.audio.ChannelAssignment.right_side, parsed.items[0].header.channel_assignment);

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 2);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
    try std.testing.expectEqualSlices(i64, expected[1], decoded.samples[1]);
}

test "Decoder reconstructs a real FLAC file using mid_side channel assignment" {
    // 400 samples, 8 kHz, 2 channels, 16-bit: two tones (300 Hz, 700 Hz) each
    // mixed into both channels at a roughly 2:1 ratio (so neither channel is
    // simply a scaled or phase-shifted copy of the other, unlike the
    // left_side/right_side fixtures above), encoded by the reference `flac`
    // 1.5.0 encoder at --best. SoX's FLAC writer never picked mid_side for
    // any stereo signal shape tried; the reference encoder did, but only
    // once enough samples (400) were present for its per-frame bit-cost
    // estimate to favor it over left_side/right_side/independent - shorter
    // (50-sample) versions of the same signal picked one of those instead.
    // Channel assignment confirmed by inspecting the parsed frame directly.
    const flac_bytes = @embedFile("../testdata/midside.flac");
    const pcm_bytes = @embedFile("../testdata/midside.pcm");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(flacontainer.audio.ChannelAssignment.mid_side, parsed.items[0].header.channel_assignment);

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 2);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
    try std.testing.expectEqualSlices(i64, expected[1], decoded.samples[1]);
}

test "Decoder reconstructs a real stereo FLAC file's PCM samples, undoing channel decorrelation" {
    // 100 samples, 8 kHz, 2 channels, 16-bit, two different sine tones, from
    // reference libFLAC 1.5.0 (same fixture as flacontainer's "stereo.flac"
    // test); stereo.pcm is its reference PCM output, decoded independently
    // via sox.
    const flac_bytes = @embedFile("../testdata/stereo.flac");
    const pcm_bytes = @embedFile("../testdata/stereo.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 2);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
    try std.testing.expectEqualSlices(i64, expected[1], decoded.samples[1]);
}

test "Decoder reconstructs an 8-bit FLAC file's PCM samples" {
    // 50 samples, 8 kHz, mono, 8-bit sine wave, encoded by SoX 14.4.2 (a
    // different encoder than the other fixtures, and libFLAC's smallest
    // supported bit depth).
    const flac_bytes = @embedFile("../testdata/bitdepth8.flac");
    const pcm_bytes = @embedFile("../testdata/bitdepth8.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i8, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqual(@as(u6, 8), decoded.bits_per_sample);
    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a 24-bit FLAC file's PCM samples" {
    // 50 samples, 8 kHz, mono, 24-bit sine wave, encoded by SoX 14.4.2.
    const flac_bytes = @embedFile("../testdata/bitdepth24.flac");
    const pcm_bytes = @embedFile("../testdata/bitdepth24.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i24, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqual(@as(u6, 24), decoded.bits_per_sample);
    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a 32-bit FLAC file's PCM samples" {
    // 50 samples, 8 kHz, mono, 32-bit sine wave. SoX cannot write FLAC above
    // 24-bit, so this was generated as raw signed 32-bit little-endian PCM
    // and encoded with the reference libFLAC 1.5.0 encoder's
    // `--force-raw-format` (run ad hoc via `nix run nixpkgs#flac --`, not
    // added as a project dependency). Verified independently by decoding
    // back to raw PCM with sox, confirmed byte-identical to the original
    // generated samples.
    //
    // 12-bit and 20-bit (the other bits-per-sample values RFC 9639 Section
    // 9.1.4's frame-header code can express directly) are not covered here:
    // neither SoX nor the reference flac encoder's raw-PCM import accepts
    // any bit depth other than 8/16/24/32 (byte-aligned containers only), so
    // producing them would require hand-crafting a bitstream with a
    // test-only bit-writer that doesn't exist yet in this repo - judged not
    // worth building for this one case.
    const flac_bytes = @embedFile("../testdata/bitdepth32.flac");
    const pcm_bytes = @embedFile("../testdata/bitdepth32.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i32, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqual(@as(u6, 32), decoded.bits_per_sample);
    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a FLAC file with a block size requiring the 16-bit escape code" {
    // 1000 samples, 8 kHz, mono, 16-bit, encoded as a single 1000-sample
    // frame via the reference flac 1.5.0 encoder's `--blocksize=1000` (run ad
    // hoc via `nix run nixpkgs#flac --`, not added as a project dependency).
    // RFC 9639 Section 9.1.1's block-size code has direct entries only for
    // specific sizes (192; 576-4608 by doubling; 256-32768 by doubling) plus
    // an 8-bit escape (up to 256) and a 16-bit escape; 1000 matches none of
    // the direct codes and exceeds the 8-bit escape's range, so flacontainer
    // must have used the 16-bit escape to parse this frame's header at all -
    // confirmed by inspecting the parsed frame's block_size directly before
    // committing the fixture. `multiframe.flac` (see #74) already exercises
    // the 8-bit escape (a 32-sample blocksize).
    const flac_bytes = @embedFile("../testdata/largeblocksize.flac");
    const pcm_bytes = @embedFile("../testdata/largeblocksize.pcm");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u16, 1000), parsed.items[0].header.block_size);

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a 4-channel independent FLAC file's PCM samples" {
    // 50 samples, 8 kHz, 4 independent channels (each a different sine
    // tone), encoded by SoX 14.4.2. Independent channel assignment was
    // previously only exercised with 1-2 channels.
    const flac_bytes = @embedFile("../testdata/multichannel.flac");
    const pcm_bytes = @embedFile("../testdata/multichannel.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 4);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqual(@as(u4, 4), decoded.channels);
    for (expected, decoded.samples) |expected_channel, actual_channel| {
        try std.testing.expectEqualSlices(i64, expected_channel, actual_channel);
    }
}

test "Decoder reconstructs an 8-channel independent FLAC file's PCM samples" {
    // 50 samples, 8 kHz, 8 independent channels (each a different sine
    // tone), encoded by SoX 14.4.2. 8 is the format's maximum channel count
    // (ChannelAssignment.independent's count is a u4); channel.decode's
    // independent branch has no channel-count-specific logic, so this
    // exercises only the upper boundary beyond the 4-channel case above.
    const flac_bytes = @embedFile("../testdata/channels8.flac");
    const pcm_bytes = @embedFile("../testdata/channels8.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 8);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqual(@as(u4, 8), decoded.channels);
    for (expected, decoded.samples) |expected_channel, actual_channel| {
        try std.testing.expectEqualSlices(i64, expected_channel, actual_channel);
    }
}

test "Decoder reconstructs a 44.1 kHz FLAC file's PCM samples" {
    // 200 samples, 44.1 kHz, mono, 16-bit sine wave, encoded by SoX 14.4.2.
    // Every other fixture uses 8 kHz; this exercises a different STREAMINFO
    // sample rate.
    const flac_bytes = @embedFile("../testdata/samplerate44100.flac");
    const pcm_bytes = @embedFile("../testdata/samplerate44100.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqual(@as(u20, 44_100), decoded.sample_rate);
    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a real FLAC file with samples clipped to the exact 16-bit boundaries" {
    // 50 samples, 8 kHz, mono, 16-bit: a sine wave heavily overdriven (+20 dB)
    // so it repeatedly hard-clips to exactly i16's minimum (-32768) and
    // maximum (32767), encoded by SoX 14.4.2. Every other sine-wave fixture's
    // samples rarely land on the exact integer boundary; this catches any
    // off-by-one or overflow bug specific to those extremes.
    const flac_bytes = @embedFile("../testdata/clipping.flac");
    const pcm_bytes = @embedFile("../testdata/clipping.pcm");

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expect(std.mem.indexOfScalar(i64, expected[0], std.math.minInt(i16)) != null);
    try std.testing.expect(std.mem.indexOfScalar(i64, expected[0], std.math.maxInt(i16)) != null);
    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a real FLAC file exercising FIXED orders 0 through 3" {
    // 200 samples, 8 kHz, mono, 16-bit, four 50-sample frames each chosen to
    // make a specific FIXED order optimal: white noise (order 0), a sawtooth
    // (order 1), a 100 Hz sine (order 2), and a 300 Hz sine (order 3),
    // encoded with the reference flac 1.5.0 encoder's `-l 0` (LPC disabled,
    // so only FIXED predictors are considered; run ad hoc via
    // `nix run nixpkgs#flac --`, not added as a project dependency). Every
    // other real-encoder fixture that happens to use FIXED (multiframe.flac,
    // #74) uses order 4; orders 0-3 were previously only exercised by
    // subframe.zig's synthetic unit tests. Orders confirmed by inspecting
    // each parsed frame's subframe type directly before committing the
    // fixture.
    const flac_bytes = @embedFile("../testdata/fixedorders.flac");
    const pcm_bytes = @embedFile("../testdata/fixedorders.pcm");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), parsed.items.len);
    for (parsed.items, 0..) |frame, order| {
        try std.testing.expectEqual(
            flacontainer.audio.SubframeType{ .fixed = @intCast(order) },
            frame.subframes[0].header.subframe_type,
        );
    }

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a real FLAC file using a non-default LPC order" {
    // 50 samples, 8 kHz, mono, 16-bit, 440 Hz sine, encoded with the
    // reference flac 1.5.0 encoder's `-l 2 -e` (max LPC order 2, exhaustive
    // model search). Every other real-encoder fixture that uses LPC
    // (tiny.flac, stereo.flac, seektable.flac) happens to use order 4; order
    // 2 was previously only exercised by subframe.zig's synthetic unit
    // tests. Order confirmed by inspecting the parsed frame directly.
    const flac_bytes = @embedFile("../testdata/lpcorder2.flac");
    const pcm_bytes = @embedFile("../testdata/lpcorder2.pcm");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(
        flacontainer.audio.SubframeType{ .lpc = 2 },
        parsed.items[0].subframes[0].header.subframe_type,
    );

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

test "Decoder reconstructs a real FLAC file using a higher non-default LPC order" {
    // 100 samples, 8 kHz, mono, 16-bit, four summed sine tones (300, 700,
    // 1100, 1900 Hz), encoded with the reference flac 1.5.0 encoder's
    // `-l 6 -e` (max LPC order 6, exhaustive model search). The richer
    // multi-tone content makes a higher order actually pay off, unlike a
    // pure sine. Order confirmed by inspecting the parsed frame directly.
    const flac_bytes = @embedFile("../testdata/lpcorder6.flac");
    const pcm_bytes = @embedFile("../testdata/lpcorder6.pcm");

    const parsed = try testing.readFrames(std.testing.allocator, flac_bytes);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(
        flacontainer.audio.SubframeType{ .lpc = 6 },
        parsed.items[0].subframes[0].header.subframe_type,
    );

    const decoded = try testing.collect(std.testing.allocator, flac_bytes);
    defer decoded.deinit(std.testing.allocator);

    const expected = try readReferencePcm(i16, std.testing.allocator, pcm_bytes, 1);
    defer {
        for (expected) |samples| std.testing.allocator.free(samples);
        std.testing.allocator.free(expected);
    }

    try std.testing.expectEqualSlices(i64, expected[0], decoded.samples[0]);
}

/// Encodes a long stream of noise, decodes it to the end with `Decoder`, and
/// expects the peak of live bytes to stay within one parsed frame and its
/// decoded samples.
fn expectBoundedDecoding(
    comptime channel_count: u4,
    bits_per_sample: u6,
    block_size: u16,
    subframe_mode: encoder.SubframeMode,
) !void {
    const allocator = std.testing.allocator;
    const frame_count = 32;
    const length = @as(usize, block_size) * frame_count;
    const limit = @as(i64, 1) << @intCast(bits_per_sample - 1);

    var prng: std.Random.DefaultPrng = .init(0x123);
    const noise = try allocator.alloc(i64, length * channel_count);
    defer allocator.free(noise);
    for (noise) |*sample| sample.* = prng.random().intRangeAtMost(i64, -limit, limit - 1);
    var samples: [channel_count][]const i64 = undefined;
    for (&samples, 0..) |*channel_samples, i| channel_samples.* = noise[i * length ..][0..length];

    var encoded: std.Io.Writer.Allocating = .init(allocator);
    defer encoded.deinit();
    try encoder.encode(allocator, &encoded.writer, &samples, .{
        .sample_rate = 44_100,
        .bits_per_sample = bits_per_sample,
        .block_size = block_size,
        .subframe_mode = subframe_mode,
        .stream_info_mode = .complete,
    });

    // One parsed frame (its subframes, each holding at most one `i64` per
    // sample) and its decoded samples (one `i64` slice per channel).
    const channel_bytes = @as(usize, block_size) * @sizeOf(i64);
    const parsed_frame = channel_count * (@sizeOf(flacontainer.audio.Subframe) + channel_bytes);
    const decoded_frame = channel_count * (@sizeOf([]i64) + channel_bytes);
    const bound = parsed_frame + decoded_frame;

    var peak: testing.PeakAllocator = .{ .child = allocator };
    var reader: std.Io.Reader = .fixed(encoded.written());
    var decoder = try Decoder.init(peak.allocator(), &reader);
    defer decoder.deinit();

    var decoded_length: usize = 0;
    while (try decoder.next()) |frame| {
        defer frame.deinit(peak.allocator());
        for (samples, frame.samples) |expected, actual| {
            try std.testing.expectEqualSlices(i64, expected[decoded_length..][0..actual.len], actual);
        }
        decoded_length += frame.samples[0].len;
    }
    try std.testing.expectEqual(length, decoded_length);

    std.testing.expect(peak.peak <= bound) catch |err| {
        std.debug.print("peak of {} bytes exceeds the bound of {} bytes\n", .{ peak.peak, bound });
        return err;
    };
}

// Every file below was made by the reference `flac` encoder, which fills in the
// MD5 signature. channels3/5/6/7.flac: 32 samples per channel of a 16-bit sine
// wave, 8 kHz, from raw PCM. bitdepth12/20.flac: 32 mono samples of a sine wave
// that starts at the most negative value, 8 kHz, from a WAVE_FORMAT_EXTENSIBLE
// file with 12 or 20 valid bits. All with `--no-padding --no-seektable`.
test "Decoder verifies the MD5 signature of files made by flac" {
    const cases = [_]struct { bytes: []const u8, channels: u4, bits_per_sample: u6 }{
        .{ .bytes = @embedFile("../testdata/bitdepth8.flac"), .channels = 1, .bits_per_sample = 8 },
        .{ .bytes = @embedFile("../testdata/bitdepth12.flac"), .channels = 1, .bits_per_sample = 12 },
        .{ .bytes = @embedFile("../testdata/tiny.flac"), .channels = 1, .bits_per_sample = 16 },
        .{ .bytes = @embedFile("../testdata/bitdepth20.flac"), .channels = 1, .bits_per_sample = 20 },
        .{ .bytes = @embedFile("../testdata/bitdepth24.flac"), .channels = 1, .bits_per_sample = 24 },
        .{ .bytes = @embedFile("../testdata/bitdepth32.flac"), .channels = 1, .bits_per_sample = 32 },
        .{ .bytes = @embedFile("../testdata/stereo.flac"), .channels = 2, .bits_per_sample = 16 },
        .{ .bytes = @embedFile("../testdata/channels3.flac"), .channels = 3, .bits_per_sample = 16 },
        .{ .bytes = @embedFile("../testdata/multichannel.flac"), .channels = 4, .bits_per_sample = 16 },
        .{ .bytes = @embedFile("../testdata/channels5.flac"), .channels = 5, .bits_per_sample = 16 },
        .{ .bytes = @embedFile("../testdata/channels6.flac"), .channels = 6, .bits_per_sample = 16 },
        .{ .bytes = @embedFile("../testdata/channels7.flac"), .channels = 7, .bits_per_sample = 16 },
        .{ .bytes = @embedFile("../testdata/channels8.flac"), .channels = 8, .bits_per_sample = 16 },
    };
    for (cases) |case| {
        var reader: std.Io.Reader = .fixed(case.bytes);
        var decoder = try Decoder.init(std.testing.allocator, &reader);
        defer decoder.deinit();
        try std.testing.expectEqual(case.channels, decoder.stream.stream_info.channels);
        try std.testing.expectEqual(case.bits_per_sample, decoder.stream.stream_info.bits_per_sample);
        try std.testing.expect(hasMd5(decoder.stream.stream_info));

        while (try decoder.next()) |frame| frame.deinit(std.testing.allocator);
    }
}

test "Decoder reports an MD5 mismatch after returning every frame" {
    const block: [16]i64 = @splat(1);
    var stream_info = testStreamInfo(1, 8_000, 16);
    stream_info.md5_signature = @splat(0xaa);
    var bytes = try testStreamStartWithInfo(stream_info);
    defer bytes.deinit(std.testing.allocator);
    try appendNumberedFrame(&bytes, .fixed, 0, .{ .independent = 1 }, &.{&block});
    try appendNumberedFrame(&bytes, .fixed, 1, .{ .independent = 1 }, &.{&block});

    var reader: std.Io.Reader = .fixed(bytes.items);
    var decoder = try Decoder.init(std.testing.allocator, &reader);
    defer decoder.deinit();

    for (0..2) |_| {
        const frame = (try decoder.next()).?;
        defer frame.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(i64, &block, frame.samples[0]);
    }
    try std.testing.expectError(error.Md5Mismatch, decoder.next());
}

test "Decoder does not verify an all-zero MD5 signature" {
    const bytes = try std.testing.allocator.dupe(u8, @embedFile("../testdata/tiny.flac"));
    defer std.testing.allocator.free(bytes);
    // STREAMINFO's MD5 signature follows the marker, the block header, and 18
    // bytes of the block.
    @memset(bytes[26..42], 0);

    var reader: std.Io.Reader = .fixed(bytes);
    var decoder = try Decoder.init(std.testing.allocator, &reader);
    defer decoder.deinit();

    while (try decoder.next()) |frame| frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, try decoder.next());
}

test "Decoder keeps returning null after a matching MD5 signature" {
    var reader: std.Io.Reader = .fixed(@embedFile("../testdata/tiny.flac"));
    var decoder = try Decoder.init(std.testing.allocator, &reader);
    defer decoder.deinit();

    while (try decoder.next()) |frame| frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, try decoder.next());
}

test "Decoder never holds more than one parsed frame and its decoded samples" {
    for ([_]encoder.SubframeMode{ .verbatim, .fixed0 }) |mode| {
        try expectBoundedDecoding(1, 16, 4096, mode);
        try expectBoundedDecoding(2, 16, 4096, mode);
        try expectBoundedDecoding(8, 24, 4096, mode);
        try expectBoundedDecoding(2, 32, 4096, mode);
        try expectBoundedDecoding(2, 16, 192, mode);
    }
}
