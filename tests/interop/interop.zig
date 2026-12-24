//! Interoperability tests: streams written by `ziggyflac.Flac(T).write` are
//! decoded by the reference `flac` decoder, and the PCM it writes is compared
//! with the samples that were written. In the other direction, files written by
//! the reference `flac` encoder, with its seek table, tags, and sample rates,
//! are read back by `ziggyflac.Flac(T).read` and written again.
//!
//! `write` is otherwise only checked against this repository's own reader, so a
//! stream that both misread in the same way would go unnoticed.
//! `flac` checks the frame CRCs and, when STREAMINFO carries one, the MD5
//! signature of the audio, so a stream it accepts is well formed.
//!
//! `flac` is only a test-time tool. If it is not on `PATH`, the tests are
//! skipped, unless the build option `-Dflac-interop=required` is given, in
//! which case they fail.
//!
//! The parameter space is covered in layers rather than as a full Cartesian
//! product, whose size would explode:
//!
//! - Layer A: every value of one axis at a time, the other axes at a baseline.
//! - Layer B: every bit depth x channel count x subframe mode x STREAMINFO mode.
//! - Layer C: every content kind x length kind, applied to every Layer A case.
//! - Layer D: a fixed-seed pseudo-random sample of further combinations.
const std = @import("std");
const flacontainer = @import("flacontainer");
const ziggyflac = @import("ziggyflac");
const build_options = @import("build_options");

const SubframeMode = ziggyflac.SubframeMode;
const StreamInfoMode = ziggyflac.StreamInfoMode;
/// f64 keeps every integer sample up to 32 bits.
const Flac = ziggyflac.Flac(f64);

/// What the samples of a test stream contain.
const Content = enum { silence, max, min, noise, ramp };

/// How long a test stream is, relative to its block size.
const Length = enum {
    /// Shorter than one block, so there is a single, short frame.
    shorter_than_block,
    /// Exactly two blocks.
    block_multiple,
    /// Two blocks and a shorter last frame.
    short_last_frame,
};

/// One `write` to be checked against `flac`.
const Case = struct {
    channels: u4 = baseline.channels,
    bits_per_sample: u6 = baseline.bits_per_sample,
    block_size: u16 = baseline.block_size,
    sample_rate: u20 = baseline.sample_rate,
    subframe_mode: SubframeMode = .fixed0,
    stream_info_mode: StreamInfoMode = .complete,
    content: Content = .noise,
    length: Length = .short_last_frame,
    /// Seeds the pseudo-random content.
    seed: u64 = 1,

    /// The number of interchannel samples in the stream.
    fn sampleCount(case: Case) usize {
        const block_size: usize = case.block_size;
        return switch (case.length) {
            .shorter_than_block => @max(1, block_size / 2),
            .block_multiple => 2 * block_size,
            .short_last_frame => 2 * block_size + @max(1, block_size / 3),
        };
    }
};

/// The value of every axis that a Layer A case does not vary.
const baseline = struct {
    const channels: u4 = 2;
    const bits_per_sample: u6 = 16;
    const block_size: u16 = 576;
    const sample_rate: u20 = 44100;
};

/// Block sizes at the boundaries of every block size code, and both escape
/// codes (RFC 9639 Section 9.1.1).
const block_sizes = [_]u16{ 16, 192, 255, 256, 257, 576, 4096, 4608, 16384, 32768, 65535 };

/// Sample rates with a dedicated frame header code (RFC 9639 Section 9.1.2)...
const coded_sample_rates = [_]u20{ 8000, 16000, 22050, 24000, 32000, 44100, 48000, 88200, 96000, 176400, 192000 };
/// ... rates at the limits of the uncommon sample rate codes (in kHz, in tens
/// of Hz, and in Hz)...
const uncommon_sample_rates = [_]u20{ 1, 11025, 12340, 37000, 65535, 255000, 256000, 655350 };
/// ... and rates that are written as a reference to STREAMINFO.
const referenced_sample_rates = [_]u20{ 65537, 655360, 1048575 };

const subframe_modes = [_]SubframeMode{ .verbatim, .fixed0 };
const stream_info_modes = [_]StreamInfoMode{ .complete, .unknown };

/// The SEEKTABLE among the metadata of `flac`.
fn seekTable(flac: Flac) flacontainer.metadata.SeekTable {
    for (flac.metadata) |block| switch (block) {
        .seek_table => |table| return table,
        else => {},
    };
    @panic("no SEEKTABLE");
}

/// Prints the case that failed, so that a failure can be reproduced.
fn reportFailure(case: Case) void {
    std.debug.print("interop case failed: {any}\n", .{case});
}

/// Fails the test when `flac` is required but missing, and skips it when
/// `flac` is missing but not required.
fn requireFlac() !void {
    const result = std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "flac", "--version" },
    }) catch |err| switch (err) {
        error.FileNotFound => return missingFlac(),
        else => |e| return e,
    };
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    if (!result.term.success()) return error.FlacVersionFailed;
}

fn missingFlac() error{ FlacNotFound, SkipZigTest } {
    if (build_options.flac_required) {
        std.debug.print("`flac` was not found on PATH, but -Dflac-interop=required was given\n", .{});
        return error.FlacNotFound;
    }
    return error.SkipZigTest;
}

/// The smallest value of a signed `bits_per_sample`-bit sample.
fn minSample(bits_per_sample: u6) i64 {
    return -(@as(i64, 1) << (bits_per_sample - 1));
}

/// The largest value of a signed `bits_per_sample`-bit sample.
fn maxSample(bits_per_sample: u6) i64 {
    return (@as(i64, 1) << (bits_per_sample - 1)) - 1;
}

/// Allocates planar samples (`samples[channel][index]`) for `case`. Free them
/// with `freeSamples`.
fn generateSamples(allocator: std.mem.Allocator, case: Case) ![][]i64 {
    const length = case.sampleCount();
    const min = minSample(case.bits_per_sample);
    const max = maxSample(case.bits_per_sample);
    const range: u64 = @as(u64, 1) << case.bits_per_sample;
    const step: u64 = @max(1, range / 1000);

    const channels = try allocator.alloc([]i64, case.channels);
    var built: usize = 0;
    errdefer {
        for (channels[0..built]) |channel| allocator.free(channel);
        allocator.free(channels);
    }
    var prng: std.Random.DefaultPrng = .init(case.seed);
    for (channels, 0..) |*channel, channel_index| {
        channel.* = try allocator.alloc(i64, length);
        built += 1;
        for (channel.*, 0..) |*sample, index| {
            sample.* = switch (case.content) {
                .silence => 0,
                .max => max,
                .min => min,
                .noise => prng.random().intRangeAtMost(i64, min, max),
                .ramp => min + @as(i64, @intCast((index * step + channel_index * 7) % range)),
            };
        }
    }
    return channels;
}

fn freeSamples(allocator: std.mem.Allocator, samples: [][]i64) void {
    for (samples) |channel| allocator.free(channel);
    allocator.free(samples);
}

/// Writes planar integer `samples` with `Flac.write`, as `case` says, with the
/// metadata `blocks`. Free the result with `allocator`.
fn writeCase(
    allocator: std.mem.Allocator,
    samples: []const []const i64,
    case: Case,
) ![]u8 {
    const max: f64 = @floatFromInt(maxSample(case.bits_per_sample));
    const interleaved = try allocator.alloc(f64, samples.len * samples[0].len);
    defer allocator.free(interleaved);
    for (samples, 0..) |channel, c| {
        for (channel, 0..) |sample, i| interleaved[i * samples.len + c] = @as(f64, @floatFromInt(sample)) / max;
    }

    var written: std.Io.Writer.Allocating = .init(allocator);
    errdefer written.deinit();
    try Flac.init(.{
        .sample_rate = case.sample_rate,
        .channels = @intCast(samples.len),
        .bits = case.bits_per_sample,
        .samples = interleaved,
    }).write(&written.writer, .{
        .allocator = allocator,
        .block_size = case.block_size,
        .subframe_mode = case.subframe_mode,
        .stream_info_mode = case.stream_info_mode,
    });
    return written.toOwnedSlice();
}

/// Writes `case`, has `flac` decode the stream, and compares the PCM it writes
/// with the samples that were written. The stream is also read by `Flac.read`,
/// which must accept what `flac` accepts here.
/// `dir` holds the temporary files.
fn checkCase(dir: std.Io.Dir, case: Case) !void {
    errdefer reportFailure(case);
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const samples = try generateSamples(allocator, case);
    defer freeSamples(allocator, samples);

    const encoded = try writeCase(allocator, @ptrCast(samples), case);
    defer allocator.free(encoded);
    try dir.writeFile(io, .{ .sub_path = "in.flac", .data = encoded });

    // WAVE output is used because raw output only supports 8, 16, 24, and 32
    // bits per sample. WAVE has no such limit: a sample is stored in the
    // smallest whole number of bytes that holds it, shifted to the most
    // significant bits.
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ "flac", "--decode", "--silent", "--force", "--output-name=out.wav", "in.flac" },
        .cwd = .{ .dir = dir },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("flac rejected the stream ({any}): {s}\n", .{ result.term, result.stderr });
        return error.FlacRejectedStream;
    }

    const wave = try dir.readFileAlloc(io, "out.wav", allocator, .unlimited);
    defer allocator.free(wave);
    const actual = try waveData(wave);
    const expected = try wavePcm(allocator, samples, case.bits_per_sample);
    defer allocator.free(expected);
    try std.testing.expectEqual(expected.len, actual.len);
    try std.testing.expect(std.mem.eql(u8, expected, actual));

    try checkRead(encoded, samples);
}

/// Reads `bytes` with `Flac.read` and compares the samples with the planar
/// integers `expected`.
fn checkRead(bytes: []const u8, expected: []const []const i64) !void {
    const allocator = std.testing.allocator;
    var reader: std.Io.Reader = .fixed(bytes);
    const flac = try Flac.read(allocator, &reader);
    defer flac.deinit(allocator);

    try std.testing.expectEqual(expected.len, flac.channels);
    try std.testing.expectEqual(expected.len * expected[0].len, flac.samples.len);
    const max: f64 = @floatFromInt(maxSample(@intCast(flac.bits)));
    for (expected, 0..) |channel, c| {
        for (channel, 0..) |sample, i| {
            try std.testing.expectEqual(@as(f64, @floatFromInt(sample)) / max, flac.samples[i * expected.len + c]);
        }
    }
}

/// The contents of the `data` chunk of a WAVE file.
fn waveData(wave: []const u8) ![]const u8 {
    if (wave.len < 12 or !std.mem.eql(u8, wave[0..4], "RIFF") or !std.mem.eql(u8, wave[8..12], "WAVE")) {
        return error.NotWave;
    }
    var position: usize = 12;
    while (position + 8 <= wave.len) {
        const size = std.mem.readInt(u32, wave[position + 4 ..][0..4], .little);
        const body = position + 8;
        if (std.mem.eql(u8, wave[position..][0..4], "data")) {
            if (body + size > wave.len) return error.TruncatedWave;
            return wave[body..][0..size];
        }
        // Chunks are padded to an even size.
        position = body + size + (size & 1);
    }
    return error.NoDataChunk;
}

/// The PCM that `flac --decode` writes into the `data` chunk of a WAVE file
/// for `samples`: interleaved and little-endian, in the smallest whole number
/// of bytes that holds a sample, shifted to its most significant bits. A
/// one-byte sample is unsigned, the rest are signed. Free the result with
/// `allocator`.
fn wavePcm(allocator: std.mem.Allocator, samples: []const []const i64, bits_per_sample: u6) ![]u8 {
    const bytes_per_sample: usize = (@as(usize, bits_per_sample) + 7) / 8;
    const shift: u6 = @intCast(8 * bytes_per_sample - bits_per_sample);
    const length = samples[0].len;
    const pcm = try allocator.alloc(u8, length * samples.len * bytes_per_sample);
    var position: usize = 0;
    for (0..length) |index| {
        for (samples) |channel| {
            var value = channel[index] << shift;
            if (bytes_per_sample == 1) value += 128;
            const unsigned: u64 = @bitCast(value);
            for (0..bytes_per_sample) |byte| {
                pcm[position] = @truncate(unsigned >> @intCast(8 * byte));
                position += 1;
            }
        }
    }
    return pcm;
}

/// Every Layer A case: one axis varies over all its values, the others stay at
/// the baseline. Free the result with `allocator`.
fn layerA(allocator: std.mem.Allocator) ![]Case {
    var cases: std.ArrayList(Case) = .empty;
    errdefer cases.deinit(allocator);
    for (4..33) |bits_per_sample| {
        try cases.append(allocator, .{ .bits_per_sample = @intCast(bits_per_sample) });
    }
    for (1..9) |channels| {
        try cases.append(allocator, .{ .channels = @intCast(channels) });
    }
    for (block_sizes) |block_size| {
        try cases.append(allocator, .{ .block_size = block_size });
    }
    for (coded_sample_rates ++ uncommon_sample_rates ++ referenced_sample_rates) |sample_rate| {
        try cases.append(allocator, .{ .sample_rate = sample_rate });
    }
    return cases.toOwnedSlice(allocator);
}

test "Layer A: every value of each axis, the others at a baseline" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cases = try layerA(std.testing.allocator);
    defer std.testing.allocator.free(cases);
    for (cases) |case| try checkCase(tmp.dir, case);
}

test "Layer B: every bit depth x channel count x subframe mode x STREAMINFO mode" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for (4..33) |bits_per_sample| {
        for (1..9) |channels| {
            for (subframe_modes) |subframe_mode| {
                for (stream_info_modes) |stream_info_mode| {
                    try checkCase(tmp.dir, .{
                        .bits_per_sample = @intCast(bits_per_sample),
                        .channels = @intCast(channels),
                        .block_size = 256,
                        .subframe_mode = subframe_mode,
                        .stream_info_mode = stream_info_mode,
                        .seed = bits_per_sample * 16 + channels,
                    });
                }
            }
        }
    }
}

test "Layer C: every content and length, for every Layer A case" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cases = try layerA(std.testing.allocator);
    defer std.testing.allocator.free(cases);
    for (cases) |base| {
        for (std.enums.values(Content)) |content| {
            for (std.enums.values(Length)) |length| {
                var case = base;
                case.content = content;
                case.length = length;
                try checkCase(tmp.dir, case);
            }
        }
    }
}

/// How many pseudo-random combinations Layer D tries.
const layer_d_count = 300;
/// The seed of Layer D. It is fixed so that a failure is reproducible.
const layer_d_seed = 0x5eed_f1ac;

test "Layer D: a fixed-seed pseudo-random sample of further combinations" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var prng: std.Random.DefaultPrng = .init(layer_d_seed);
    const random = prng.random();
    for (0..layer_d_count) |_| {
        const block_size = if (random.boolean())
            random.intRangeAtMost(u16, 16, 4608)
        else
            random.intRangeAtMost(u16, 16, 65535);
        try checkCase(tmp.dir, .{
            .channels = random.intRangeAtMost(u4, 1, 8),
            .bits_per_sample = random.intRangeAtMost(u6, 4, 32),
            .block_size = block_size,
            .sample_rate = if (random.boolean())
                random.intRangeAtMost(u20, 1, std.math.maxInt(u20))
            else
                coded_sample_rates[random.uintLessThan(usize, coded_sample_rates.len)],
            .subframe_mode = random.enumValue(SubframeMode),
            .stream_info_mode = random.enumValue(StreamInfoMode),
            .content = random.enumValue(Content),
            .length = random.enumValue(Length),
            .seed = random.int(u64),
        });
    }
}

test "Flac.read accepts a seek table written by flac, with placeholders" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 40960 samples, which is 10 frames of the 4096 samples `flac` puts in one.
    const samples = try generateSamples(allocator, .{ .block_size = 20480, .content = .ramp, .length = .block_multiple });
    defer freeSamples(allocator, samples);

    const encoded = try writeCase(allocator, @ptrCast(samples), .{ .block_size = 4096 });
    defer allocator.free(encoded);
    try tmp.dir.writeFile(io, .{ .sub_path = "in.flac", .data = encoded });

    // Asking for more points than there are frames makes several of them fall
    // in one frame, and `flac` turns the duplicates into placeholders.
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ "flac", "--silent", "--force", "--seekpoint=100x", "--output-name=seek.flac", "in.flac" },
        .cwd = .{ .dir = tmp.dir },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("flac could not write the seek table ({any}): {s}\n", .{ result.term, result.stderr });
        return error.FlacFailed;
    }
    const bytes = try tmp.dir.readFileAlloc(io, "seek.flac", allocator, .unlimited);
    defer allocator.free(bytes);

    var reader: std.Io.Reader = .fixed(bytes);
    const flac = try Flac.read(allocator, &reader);
    defer flac.deinit(allocator);

    var points: usize = 0;
    var placeholders: usize = 0;
    for (seekTable(flac).points) |point| {
        if (point.sample_number == std.math.maxInt(u64)) placeholders += 1 else points += 1;
    }
    try std.testing.expect(points > 1);
    try std.testing.expect(placeholders > 0);

    try checkRead(bytes, samples);
}

/// Sample rates for `flac` to write: one with a dedicated frame header code,
/// one for each of the uncommon sample rate codes (in kHz, in tens of Hz, and
/// in Hz), and one that none of them can hold, so that the frame header refers
/// to STREAMINFO (RFC 9639 Section 9.1.2).
const flac_sample_rates = [_]struct { sample_rate: u20, in_frame_header: bool }{
    .{ .sample_rate = 44100, .in_frame_header = true },
    .{ .sample_rate = 11000, .in_frame_header = true },
    .{ .sample_rate = 100010, .in_frame_header = true },
    .{ .sample_rate = 12345, .in_frame_header = true },
    .{ .sample_rate = 1048575, .in_frame_header = false },
};

test "Flac.read accepts the sample rates that flac writes, and rejects a STREAMINFO that differs" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // 16-bit stereo, the baseline, as interleaved little-endian raw PCM.
    const samples = try generateSamples(allocator, .{});
    defer freeSamples(allocator, samples);
    const pcm = try allocator.alloc(u8, samples.len * samples[0].len * 2);
    defer allocator.free(pcm);
    for (samples, 0..) |channel, channel_index| {
        for (channel, 0..) |sample, index| {
            const offset = (index * samples.len + channel_index) * 2;
            std.mem.writeInt(i16, pcm[offset..][0..2], @intCast(sample), .little);
        }
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "in.raw", .data = pcm });

    for (flac_sample_rates) |case| {
        errdefer std.debug.print("sample rate case failed: {any}\n", .{case});

        var rate_buffer: [32]u8 = undefined;
        const rate_argument = try std.fmt.bufPrint(&rate_buffer, "--sample-rate={d}", .{case.sample_rate});
        // `--lax` permits rates outside the streamable subset.
        const result = try std.process.run(allocator, io, .{
            .argv = &.{
                "flac",
                "--silent",
                "--force",
                "--lax",
                "--force-raw-format",
                "--endian=little",
                "--sign=signed",
                "--channels=2",
                "--bps=16",
                rate_argument,
                "--output-name=rate.flac",
                "in.raw",
            },
            .cwd = .{ .dir = tmp.dir },
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (!result.term.success()) {
            std.debug.print("flac could not encode ({any}): {s}\n", .{ result.term, result.stderr });
            return error.FlacFailed;
        }
        const bytes = try tmp.dir.readFileAlloc(io, "rate.flac", allocator, .unlimited);
        defer allocator.free(bytes);

        // Make sure that `flac` wrote the frame header form this case is about.
        var reader: std.Io.Reader = .fixed(bytes);
        const container = try flacontainer.Stream.read(&reader, allocator);
        defer container.deinit(allocator);
        const frame = (try container.nextFrame(&reader, allocator)).?;
        defer frame.deinit(allocator);
        const stated: ?u32 = if (case.in_frame_header) case.sample_rate else null;
        try std.testing.expectEqual(stated, frame.header.sample_rate);

        try checkRead(bytes, samples);

        // Flip the lowest bit of STREAMINFO's sample rate, which follows the
        // marker, the block header, and the block and frame size bounds.
        bytes[20] ^= 0x10;
        if (case.in_frame_header) {
            try std.testing.expectError(error.SampleRateMismatch, checkRead(bytes, samples));
        } else {
            try checkRead(bytes, samples);
        }
    }
}

test "Flac.read accepts a file written by flac, at every bit depth" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // `flac` writes the bit depth into the frame headers where a code exists,
    // and refers to STREAMINFO otherwise, so this covers both. `--lax` is needed
    // for the bit depths outside the streamable subset.
    for (4..33) |bits_per_sample| {
        const case: Case = .{ .bits_per_sample = @intCast(bits_per_sample) };
        const samples = try generateSamples(allocator, case);
        defer freeSamples(allocator, samples);

        const encoded = try writeCase(allocator, @ptrCast(samples), case);
        defer allocator.free(encoded);
        try tmp.dir.writeFile(io, .{ .sub_path = "in.flac", .data = encoded });

        const result = try std.process.run(allocator, io, .{
            .argv = &.{ "flac", "--silent", "--force", "--lax", "--output-name=out.flac", "in.flac" },
            .cwd = .{ .dir = tmp.dir },
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (!result.term.success()) {
            std.debug.print("flac could not encode {} bits ({any}): {s}\n", .{ bits_per_sample, result.term, result.stderr });
            return error.FlacFailed;
        }
        const bytes = try tmp.dir.readFileAlloc(io, "out.flac", allocator, .unlimited);
        defer allocator.free(bytes);

        try checkRead(bytes, samples);
    }
}

/// Runs `argv` in `dir` and returns what it writes to stdout. Free the result
/// with `allocator`.
fn run(allocator: std.mem.Allocator, dir: std.Io.Dir, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);
    if (!result.term.success()) {
        std.debug.print("{s} failed ({any}): {s}\n", .{ argv[0], result.term, result.stderr });
        return error.CommandFailed;
    }
    return result.stdout;
}

test "flac seeks and reads the metadata in a file written again after flac wrote it" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // Noise, then silence, so that the FIXED frames differ in size.
    const samples = try generateSamples(allocator, .{ .block_size = 32768, .length = .block_multiple });
    defer freeSamples(allocator, samples);
    for (samples) |channel| @memset(channel[20000..40000], 0);

    const source = try writeCase(allocator, @ptrCast(samples), .{});
    defer allocator.free(source);
    try tmp.dir.writeFile(io, .{ .sub_path = "in.flac", .data = source });
    allocator.free(try run(allocator, tmp.dir, &.{
        "flac",
        "--silent",
        "--force",
        "--seekpoint=20x",
        "--padding=100",
        "--tag=TITLE=a title",
        "--output-name=libflac.flac",
        "in.flac",
    }));
    const original = try tmp.dir.readFileAlloc(io, "libflac.flac", allocator, .unlimited);
    defer allocator.free(original);

    var reader: std.Io.Reader = .fixed(original);
    const flac = try Flac.read(allocator, &reader);
    defer flac.deinit(allocator);

    for (subframe_modes) |subframe_mode| {
        for (stream_info_modes) |stream_info_mode| {
            var written: std.Io.Writer.Allocating = .init(allocator);
            defer written.deinit();
            // A block size that differs from the one of `flac`, so every point moves.
            try flac.write(&written.writer, .{
                .allocator = allocator,
                .subframe_mode = subframe_mode,
                .stream_info_mode = stream_info_mode,
                .block_size = 1000,
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "out.flac", .data = written.written() });

            // `flac` seeks with the SEEKTABLE to reach `--skip`, which it only
            // accepts when STREAMINFO states the total sample count.
            if (stream_info_mode == .complete) {
                const skip = 50001;
                allocator.free(try run(allocator, tmp.dir, &.{
                    "flac",
                    "--decode",
                    "--silent",
                    "--force",
                    "--skip=50001",
                    "--output-name=out.wav",
                    "out.flac",
                }));
                const wave = try tmp.dir.readFileAlloc(io, "out.wav", allocator, .unlimited);
                defer allocator.free(wave);
                const expected = try wavePcm(allocator, &.{ samples[0][skip..], samples[1][skip..] }, baseline.bits_per_sample);
                defer allocator.free(expected);
                try std.testing.expectEqualSlices(u8, expected, try waveData(wave));
            } else {
                allocator.free(try run(allocator, tmp.dir, &.{ "flac", "--test", "--silent", "out.flac" }));
            }

            const tags = try run(allocator, tmp.dir, &.{ "metaflac", "--export-tags-to=-", "out.flac" });
            defer allocator.free(tags);
            try std.testing.expectEqualStrings("TITLE=a title\n", tags);
        }
    }
}

test "flac accepts a stream without samples" {
    try requireFlac();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const allocator = std.testing.allocator;

    for (subframe_modes) |subframe_mode| {
        for (stream_info_modes) |stream_info_mode| {
            const none = [_][]const i64{ &.{}, &.{} };
            const written = try writeCase(allocator, &none, .{ .subframe_mode = subframe_mode, .stream_info_mode = stream_info_mode });
            defer allocator.free(written);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "in.flac", .data = written });
            allocator.free(try run(allocator, tmp.dir, &.{ "flac", "--test", "--silent", "in.flac" }));
        }
    }
}
