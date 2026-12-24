//! Tests of `Flac(T)`. Nothing here is part of the public API.
const std = @import("std");
const flacontainer = @import("flacontainer");
const metadata = flacontainer.metadata;
const Flac = @import("./flac.zig").Flac;
const encoder = @import("./encoder.zig");
const testing = @import("./testing.zig");

const allocator = std.testing.allocator;
const both_modes = [_]encoder.SubframeMode{ .verbatim, .fixed0 };
const both_info_modes = [_]encoder.StreamInfoMode{ .complete, .unknown };

/// Writes `flac` into a freshly allocated byte slice.
fn writeToBytes(flac: anytype, options: @TypeOf(flac).WriteOptions) ![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(allocator);
    errdefer buffer.deinit();
    try flac.write(&buffer.writer, options);
    return buffer.toOwnedSlice();
}

fn readFromBytes(comptime T: type, bytes: []const u8) !Flac(T) {
    var reader: std.Io.Reader = .fixed(bytes);
    return Flac(T).read(allocator, &reader);
}

/// Interleaved integer samples of `bits` bits: the two ends of the range and
/// the values next to them and to 0, then pseudo-random ones.
fn integerSamples(out: []i64, bits: u6) void {
    var prng: std.Random.DefaultPrng = .init(bits);
    const max = (@as(i64, 1) << (bits - 1)) - 1;
    const min = -max - 1;
    const edges = [_]i64{ min, max, min + 1, max - 1, 0, -1, 1 };
    for (out, 0..) |*sample, i| {
        sample.* = if (i < edges.len) edges[i] else prng.random().intRangeAtMost(i64, min, max);
    }
}

/// Expects the planar samples of `bytes` to be the interleaved `expected`.
fn expectIntegers(bytes: []const u8, expected: []const i64) !void {
    const decoded = try testing.collect(allocator, bytes);
    defer decoded.deinit(allocator);
    const channels = decoded.samples.len;
    try std.testing.expectEqual(expected.len, channels * decoded.samples[0].len);
    for (decoded.samples, 0..) |samples, c| {
        for (samples, 0..) |sample, i| try std.testing.expectEqual(expected[i * channels + c], sample);
    }
}

/// Writes `integers` as a `Flac(T)`, checks the integers in the stream, reads it
/// back, writes it again, and checks them again.
fn expectIntegerRoundTrip(comptime T: type, bits: u6, integers: []const i64, mode: encoder.SubframeMode) !void {
    const max: f64 = @floatFromInt((@as(i64, 1) << (bits - 1)) - 1);
    const samples = try allocator.alloc(T, integers.len);
    defer allocator.free(samples);
    for (samples, integers) |*sample, integer| sample.* = @floatCast(@as(f64, @floatFromInt(integer)) / max);

    const options: Flac(T).WriteOptions = .{
        .allocator = allocator,
        .subframe_mode = mode,
        .stream_info_mode = .complete,
        .block_size = 64,
    };
    const first = try writeToBytes(Flac(T).init(.{ .sample_rate = 44100, .channels = 2, .bits = bits, .samples = samples }), options);
    defer allocator.free(first);
    try expectIntegers(first, integers);

    const read = try readFromBytes(T, first);
    defer read.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 44100), read.sample_rate);
    try std.testing.expectEqual(@as(u16, 2), read.channels);
    try std.testing.expectEqual(@as(u16, bits), read.bits);
    try std.testing.expectEqualSlices(T, samples, read.samples);

    const second = try writeToBytes(read, options);
    defer allocator.free(second);
    try std.testing.expectEqualSlices(u8, first, second);
}

test "Flac(f64) keeps every integer sample at every bit depth" {
    var integers: [300]i64 = undefined;
    for (4..33) |bits| {
        integerSamples(&integers, @intCast(bits));
        for (both_modes) |mode| try expectIntegerRoundTrip(f64, @intCast(bits), &integers, mode);
    }
}

test "Flac(f32) keeps every integer sample up to 25 bits" {
    var integers: [300]i64 = undefined;
    for (4..26) |bits| {
        integerSamples(&integers, @intCast(bits));
        for (both_modes) |mode| try expectIntegerRoundTrip(f32, @intCast(bits), &integers, mode);
    }
}

test "Flac(f32) rounds some 32-bit samples" {
    const max = std.math.maxInt(i32);
    const bytes = try writeToBytes(Flac(f64).init(.{
        .sample_rate = 8000,
        .channels = 1,
        .bits = 32,
        .samples = &.{ 12345.0 / @as(f64, max), -1234567891.0 / @as(f64, max) },
    }), .{ .allocator = allocator, .subframe_mode = .verbatim, .stream_info_mode = .complete });
    defer allocator.free(bytes);
    const narrow = try readFromBytes(f32, bytes);
    defer narrow.deinit(allocator);
    try std.testing.expect(@round(@as(f64, narrow.samples[1]) * max) != -1234567891.0);
}

test "Flac.write rounds to the nearest integer and clamps to the range of the bit depth" {
    const bytes = try writeToBytes(Flac(f64).init(.{
        .sample_rate = 8000,
        .channels = 1,
        .bits = 16,
        .samples = &.{ -1.0, 1.0, -2.0, 2.0, -32768.0 / 32767.0, 0.4 / 32767.0, 0.5 / 32767.0, -0.5 / 32767.0 },
    }), .{ .allocator = allocator, .subframe_mode = .verbatim, .stream_info_mode = .complete });
    defer allocator.free(bytes);
    try expectIntegers(bytes, &.{ -32767, 32767, -32768, 32767, -32768, 0, 1, -1 });
}

test "Flac.write and Flac.read handle one to eight interleaved channels" {
    var integers: [8 * 40]i64 = undefined;
    integerSamples(&integers, 16);
    for (1..9) |channels| {
        var samples: [8 * 40]f64 = undefined;
        for (&samples, integers) |*sample, integer| sample.* = @as(f64, @floatFromInt(integer)) / 32767.0;
        const length = channels * 40;
        const bytes = try writeToBytes(Flac(f64).init(.{
            .sample_rate = 48000,
            .channels = @intCast(channels),
            .bits = 16,
            .samples = samples[0..length],
        }), .{ .allocator = allocator, .subframe_mode = .fixed0, .stream_info_mode = .unknown, .block_size = 16 });
        defer allocator.free(bytes);
        try expectIntegers(bytes, integers[0..length]);
        const read = try readFromBytes(f64, bytes);
        defer read.deinit(allocator);
        try std.testing.expectEqualSlices(f64, samples[0..length], read.samples);
    }
}

test "Flac.write writes a stream without frames for no samples, which Flac.read reads back" {
    for (both_modes) |mode| {
        for (both_info_modes) |info_mode| {
            var points = [_]metadata.SeekPoint{.{ .sample_number = 0, .stream_offset = 9, .frame_samples = 16 }};
            const blocks = [_]metadata.Block{.{ .seek_table = .{ .points = &points } }};
            const bytes = try writeToBytes(Flac(f32).init(.{
                .sample_rate = 44100,
                .channels = 2,
                .bits = 16,
                .samples = &.{},
                .metadata = &blocks,
            }), .{ .allocator = allocator, .subframe_mode = mode, .stream_info_mode = info_mode });
            defer allocator.free(bytes);
            // The marker, STREAMINFO, and a SEEKTABLE of one point.
            try std.testing.expectEqual(@as(usize, 4 + 4 + 34 + 4 + 18), bytes.len);

            const read = try readFromBytes(f32, bytes);
            defer read.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 0), read.samples.len);
            try std.testing.expectEqual(std.math.maxInt(u64), read.metadata[0].seek_table.points[0].sample_number);
        }
    }
}

/// Every kind of block, in an order that is not the order of their types.
const every_block = blocks: {
    const indices = [_]metadata.CueSheetIndex{.{ .offset = 0, .number = 1 }};
    const tracks = [_]metadata.CueSheetTrack{
        .{ .offset = 0, .number = 1, .isrc = "ABCDE1234567".*, .is_audio = false, .pre_emphasis = true, .indices = @constCast(&indices) },
        .{ .offset = 100, .number = 255, .isrc = @splat(0), .is_audio = true, .pre_emphasis = false, .indices = &.{} },
    };
    const comments = [_][]u8{ @constCast("TITLE=a title"), @constCast("ARTIST=someone") };
    break :blocks [_]metadata.Block{
        .{ .padding = 7 },
        .{ .picture = .{
            .picture_type = .front_cover,
            .mime_type = @constCast("image/png"),
            .description = @constCast("cover"),
            .width = 1,
            .height = 2,
            .depth = 24,
            .colors = 0,
            .data = @constCast("not really a PNG"),
        } },
        .{ .application = .{ .id = "test".*, .data = @constCast("data") } },
        .{ .vorbis_comment = .{ .vendor = @constCast("a vendor"), .comments = @constCast(&comments) } },
        .{ .cue_sheet = .{
            .media_catalog_number = @splat('1'),
            .lead_in_samples = 88200,
            .is_cd = false,
            .tracks = @constCast(&tracks),
        } },
        .{ .application = .{ .id = "more".*, .data = &.{} } },
        .{ .padding = 0 },
    };
};

test "Flac keeps every metadata block, in order" {
    const flac = Flac(f64).init(.{
        .sample_rate = 44100,
        .channels = 1,
        .bits = 16,
        .samples = &@as([100]f64, @splat(0.25)),
        .metadata = &every_block,
    });
    const options: Flac(f64).WriteOptions = .{ .allocator = allocator, .subframe_mode = .fixed0, .stream_info_mode = .complete };
    const first = try writeToBytes(flac, options);
    defer allocator.free(first);

    const read = try readFromBytes(f64, first);
    defer read.deinit(allocator);
    try std.testing.expectEqualDeep(@as([]const metadata.Block, &every_block), read.metadata);

    const second = try writeToBytes(read, options);
    defer allocator.free(second);
    try std.testing.expectEqualSlices(u8, first, second);

    // The blocks are also what `flacontainer.Stream` reads, without the PADDING.
    var reader: std.Io.Reader = .fixed(first);
    const container = try flacontainer.Stream.read(&reader, allocator);
    defer container.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), container.applications.len);
    try std.testing.expectEqual(@as(usize, 1), container.cue_sheets.len);
    try std.testing.expectEqual(@as(usize, 1), container.pictures.len);
    try std.testing.expectEqualStrings("a vendor", container.vorbis_comment.?.vendor);
}

/// Expects every real point of the SEEKTABLE of `bytes` to give the offset and
/// the length of a frame of `bytes` that starts at its sample.
fn expectSeekPointsMatchFrames(bytes: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    const container = try flacontainer.Stream.read(&reader, allocator);
    defer container.deinit(allocator);
    const first_frame = reader.seek;

    for (container.seek_table.?.points) |point| {
        if (point.sample_number == std.math.maxInt(u64)) continue;
        var frames: std.Io.Reader = .fixed(bytes[first_frame + @as(usize, @intCast(point.stream_offset)) ..]);
        const frame = (try container.nextFrame(&frames, allocator)).?;
        defer frame.deinit(allocator);
        try std.testing.expectEqual(point.sample_number, @as(u64, frame.header.coded_number) * container.stream_info.max_block_size);
        try std.testing.expectEqual(point.frame_samples, @as(u16, @intCast(frame.header.block_size)));
    }
}

test "Flac.write moves the seek points to the frames it writes" {
    // 300 frames, so the frame numbers grow from one byte to two.
    const length = 300 * 16 + 5;
    const samples = try allocator.alloc(f64, length);
    defer allocator.free(samples);
    var prng: std.Random.DefaultPrng = .init(1);
    // Some frames are loud and some quiet, so that FIXED frames differ in size.
    for (samples, 0..) |*sample, i| {
        sample.* = (prng.random().float(f64) - 0.5) * @as(f64, if (i / 64 % 2 == 0) 1.0 else 0.001);
    }

    const placeholder = std.math.maxInt(u64);
    // Stale offsets and lengths, two points that fall in one frame, a point past
    // the end, and a placeholder.
    var points = [_]metadata.SeekPoint{
        .{ .sample_number = 0, .stream_offset = 999, .frame_samples = 1 },
        .{ .sample_number = 100, .stream_offset = 999, .frame_samples = 1 },
        .{ .sample_number = 105, .stream_offset = 999, .frame_samples = 1 },
        .{ .sample_number = 4000, .stream_offset = 999, .frame_samples = 1 },
        .{ .sample_number = length - 1, .stream_offset = 999, .frame_samples = 1 },
        .{ .sample_number = length, .stream_offset = 999, .frame_samples = 1 },
        .{ .sample_number = placeholder, .stream_offset = 0, .frame_samples = 0 },
    };
    const blocks = [_]metadata.Block{ .{ .padding = 3 }, .{ .seek_table = .{ .points = &points } }, .{ .padding = 5 } };

    for (both_modes) |mode| {
        for (both_info_modes) |info_mode| {
            const bytes = try writeToBytes(Flac(f64).init(.{
                .sample_rate = 44100,
                .channels = 1,
                .bits = 16,
                .samples = samples,
                .metadata = &blocks,
            }), .{ .allocator = allocator, .subframe_mode = mode, .stream_info_mode = info_mode, .block_size = 16 });
            defer allocator.free(bytes);
            try expectSeekPointsMatchFrames(bytes);

            const read = try readFromBytes(f64, bytes);
            defer read.deinit(allocator);
            const written = read.metadata[1].seek_table.points;
            const expected = [_]u64{ 0, 96, 4000, length - 5, placeholder, placeholder, placeholder };
            try std.testing.expectEqual(expected.len, written.len);
            for (expected, written) |sample_number, point| {
                try std.testing.expectEqual(sample_number, point.sample_number);
            }
            try std.testing.expectEqual(@as(u16, 5), written[3].frame_samples);
            // The unknown STREAMINFO values stay unknown when a seek point makes
            // the encoder hold the whole stream.
            var reader: std.Io.Reader = .fixed(bytes);
            const container = try flacontainer.Stream.read(&reader, allocator);
            defer container.deinit(allocator);
            try std.testing.expectEqual(info_mode == .unknown, container.stream_info.max_frame_size == 0);
            // The caller's table is not changed.
            try std.testing.expectEqual(@as(u64, 999), points[0].stream_offset);
        }
    }
}

test "Flac.write rejects invalid input before writing anything" {
    var two_points = [_]metadata.SeekPoint{
        .{ .sample_number = 16, .stream_offset = 0, .frame_samples = 16 },
        .{ .sample_number = 16, .stream_offset = 0, .frame_samples = 16 },
    };
    const comments = [_][]u8{@constCast("T\n=x")};
    const seek_table: metadata.Block = .{ .seek_table = .{ .points = two_points[0..1] } };
    const vorbis_comment: metadata.Block = .{ .vorbis_comment = .{ .vendor = @constCast("v"), .comments = &.{} } };

    const Case = struct {
        expected: anyerror,
        sample_rate: u32 = 44100,
        channels: u16 = 1,
        bits: u16 = 16,
        samples: []const f32 = &.{ 0, 0 },
        blocks: []const metadata.Block = &.{},
        block_size: u16 = 4096,
    };
    const cases = [_]Case{
        .{ .expected = error.InvalidChannels, .channels = 0 },
        .{ .expected = error.InvalidChannels, .channels = 9 },
        .{ .expected = error.InvalidSampleRate, .sample_rate = 0 },
        .{ .expected = error.InvalidSampleRate, .sample_rate = 1 << 20 },
        .{ .expected = error.UnsupportedBits, .bits = 3 },
        .{ .expected = error.UnsupportedBits, .bits = 33 },
        .{ .expected = error.InvalidBlockSize, .block_size = 15 },
        .{ .expected = error.InvalidSampleCount, .channels = 2, .samples = &.{ 0, 0, 0 } },
        .{ .expected = error.NonFiniteSample, .samples = &.{ 0, std.math.nan(f32) } },
        .{ .expected = error.NonFiniteSample, .samples = &.{std.math.inf(f32)} },
        .{ .expected = error.DuplicateSeekTable, .blocks = &.{ seek_table, seek_table } },
        .{ .expected = error.DuplicateVorbisComment, .blocks = &.{ vorbis_comment, vorbis_comment } },
        .{ .expected = error.InvalidSeekPointOrder, .blocks = &.{.{ .seek_table = .{ .points = &two_points } }} },
        .{ .expected = error.InvalidCommentFieldName, .blocks = &.{.{ .vorbis_comment = .{ .vendor = @constCast("v"), .comments = @constCast(&comments) } }} },
        .{ .expected = error.InvalidCueSheet, .blocks = &.{.{ .cue_sheet = .{ .media_catalog_number = @splat(0), .lead_in_samples = 0, .is_cd = false, .tracks = &.{} } }} },
        .{ .expected = error.InvalidMimeType, .blocks = &.{.{ .picture = .{ .picture_type = .other, .mime_type = @constCast("a\n"), .description = &.{}, .width = 0, .height = 0, .depth = 0, .colors = 0, .data = &.{} } }} },
        .{ .expected = error.InvalidBlockLength, .blocks = &.{.{ .application = .{ .id = "test".*, .data = @constCast(&@as([(1 << 24) - 4]u8, @splat(0))) } }} },
    };
    for (cases) |case| {
        var buffer: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        const flac = Flac(f32).init(.{
            .sample_rate = case.sample_rate,
            .channels = case.channels,
            .bits = case.bits,
            .samples = case.samples,
            .metadata = case.blocks,
        });
        try std.testing.expectError(case.expected, flac.write(&writer, .{
            .allocator = allocator,
            .subframe_mode = .fixed0,
            .stream_info_mode = .complete,
            .block_size = case.block_size,
        }));
        try std.testing.expectEqual(@as(usize, 0), writer.end);
    }
}

test "Flac.write holds one frame at a time besides the samples" {
    const samples = try allocator.alloc(f32, 2 * 64 * 4096);
    defer allocator.free(samples);
    @memset(samples, 0.5);

    var peak: testing.PeakAllocator = .{ .child = allocator };
    var discarding: std.Io.Writer.Discarding = .init(&.{});
    try Flac(f32).init(.{ .sample_rate = 44100, .channels = 2, .bits = 16, .samples = samples })
        .write(&discarding.writer, .{ .allocator = peak.allocator(), .subframe_mode = .verbatim, .stream_info_mode = .complete });
    // Far below the 4 MiB that the whole stream would take as 64-bit integers.
    try std.testing.expect(peak.peak < 256 * 1024);
}

test "Flac.read reads a file written by libFLAC" {
    const read = try readFromBytes(f64, @embedFile("./../testdata/stereo.flac"));
    defer read.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 2), read.channels);
    try std.testing.expectEqual(@as(u16, 16), read.bits);
    const pcm = @embedFile("./../testdata/stereo.pcm");
    try std.testing.expectEqual(pcm.len / 2, read.samples.len);
    for (read.samples, 0..) |sample, i| {
        const expected = std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little);
        try std.testing.expectEqual(@as(f64, @floatFromInt(expected)) / 32767.0, sample);
    }
}
