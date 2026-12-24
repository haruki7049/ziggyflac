//! `Flac(T)`, a whole FLAC stream in memory. Its shape follows `Wave(T)` of
//! haruki7049/zigggwavvv.
const std = @import("std");
const flacontainer = @import("flacontainer");
const metadata = flacontainer.metadata;
const stream = @import("./stream.zig");
const encoder = @import("./encoder.zig");

/// A FLAC stream in memory: its format, its samples as values of the floating
/// point type `T`, and its metadata blocks. `read` decodes a whole stream and
/// `write` encodes one.
pub fn Flac(comptime T: type) type {
    if (@typeInfo(T) != .float)
        @compileError("Flac(T) requires a floating point type, found " ++ @typeName(T));

    // f16 cannot represent every 16-bit sample
    if (@typeInfo(T).float.bits < 32)
        @compileError("Flac(T) requires a floating point type with at least 32 bits (f32, f64, f80 or f128), found " ++ @typeName(T));

    return struct {
        const Self = @This();

        /// The type in which samples are scaled: `T` itself when it has at
        /// least 64 bits, otherwise f64, which represents every 32-bit integer
        /// exactly.
        const Wide = if (@typeInfo(T).float.bits >= 64) T else f64;

        /// Samples per second of one channel (Hz).
        sample_rate: u32,
        /// The number of channels.
        channels: u16,
        /// Bits per sample in the stream, 4-32. `samples` always holds values
        /// of type `T`.
        bits: u16,
        /// The samples of all channels, interleaved: one sample per channel for
        /// each instant. An integer sample is divided by the largest positive
        /// integer of `bits` bits, so it lies in `-1.0..1.0`, except that the
        /// lowest integer is slightly below `-1.0`. The length is a multiple of
        /// `channels`.
        samples: []const T,
        /// Every metadata block but STREAMINFO, PADDING included, in stream
        /// order. STREAMINFO is made from the other fields when writing.
        metadata: []const metadata.Block,

        /// Frees `samples`, `metadata`, and what each block owns. `allocator`
        /// must be the one passed to `read`. Call it on a value made with
        /// `init` only if all of these were allocated with `allocator`.
        pub fn deinit(self: Self, allocator: std.mem.Allocator) void {
            allocator.free(self.samples);
            for (self.metadata) |block| block.deinit(allocator);
            allocator.free(self.metadata);
        }

        /// The fields of a `Flac(T)`, as taken by `init`.
        pub const InitOptions = struct {
            /// Samples per second of one channel (Hz).
            sample_rate: u32,
            /// The number of channels.
            channels: u16,
            /// Bits per sample (see `Flac.bits`).
            bits: u16,
            /// The interleaved samples (see `Flac.samples`). They are not copied.
            samples: []const T,
            /// The metadata blocks (see `Flac.metadata`). They are not copied.
            metadata: []const metadata.Block = &.{},
        };

        /// Creates a `Flac(T)` from `options`. This only copies the fields;
        /// `write` checks them.
        pub fn init(options: InitOptions) Self {
            return .{
                .sample_rate = options.sample_rate,
                .channels = options.channels,
                .bits = options.bits,
                .samples = options.samples,
                .metadata = options.metadata,
            };
        }

        /// Errors returned by `read`.
        pub const ReadError = flacontainer.Stream.ReadError || stream.Decoder.NextError || std.mem.Allocator.Error;

        /// Reads a whole FLAC stream from `reader`: the metadata blocks and every
        /// frame to the end of the stream.
        ///
        /// A leading ID3v2 tag is skipped, and is not part of the result. The
        /// stream is checked against its STREAMINFO block: the sample rate and
        /// bit depth of every frame, the block sizes, the frame numbers, the
        /// total sample count, the range of the samples, and the MD5 signature
        /// (see the README, "Decoding"). Both CRCs of every frame are verified.
        ///
        /// The samples are converted to `T`. With `f32`, streams of up to 25
        /// bits per sample are kept exactly: `write` gets back the integers that
        /// were read. From 26 bits on, some samples are rounded, so use `f64` or
        /// a wider type to keep them.
        ///
        /// The buffer of `reader` must hold at least 16 bytes, or
        /// `error.ReaderBufferTooSmall` is returned. A `std.Io.Reader.fixed`
        /// reader of any length is accepted.
        ///
        /// `allocator` backs the returned value, which `deinit` frees.
        pub fn read(allocator: std.mem.Allocator, reader: *std.Io.Reader) ReadError!Self {
            const meta = try flacontainer.readMetadata(reader, allocator);
            errdefer meta.deinit(allocator);

            // The stream holds no memory of its own here, so the decoder needs no `deinit`.
            var decoder: stream.Decoder = .{
                .allocator = allocator,
                .reader = reader,
                .stream = .{ .stream_info = meta.stream_info },
            };

            const bits = meta.stream_info.bits_per_sample;
            const channels: usize = meta.stream_info.channels;
            const max: Wide = @floatFromInt((@as(i64, 1) << @intCast(bits - 1)) - 1);

            // The list grows with the frames that arrive, so the total that
            // STREAMINFO declares does not size any allocation.
            var samples: std.ArrayList(T) = .empty;
            errdefer samples.deinit(allocator);
            while (try decoder.next()) |frame| {
                defer frame.deinit(allocator);
                const length = frame.samples[0].len;
                const interleaved = try samples.addManyAsSlice(allocator, length * channels);
                for (frame.samples, 0..) |channel, c| {
                    for (channel, 0..) |sample, i| {
                        interleaved[i * channels + c] = @floatCast(@as(Wide, @floatFromInt(sample)) / max);
                    }
                }
            }

            return .{
                .sample_rate = meta.stream_info.sample_rate,
                .channels = meta.stream_info.channels,
                .bits = bits,
                .samples = try samples.toOwnedSlice(allocator),
                .metadata = meta.blocks,
            };
        }

        /// Options for `write`.
        pub const WriteOptions = struct {
            /// Memory allocator for temporary buffers during writing.
            allocator: std.mem.Allocator,
            /// How every subframe is coded.
            subframe_mode: encoder.SubframeMode,
            /// Which STREAMINFO values are filled in. There is deliberately no
            /// default: callers choose between `.complete` and `.unknown`.
            stream_info_mode: encoder.StreamInfoMode,
            /// The number of samples of one channel in every frame except the
            /// last, which holds the remainder and may be shorter. Must be in
            /// 16-65535 (RFC 9639 Sections 4.1 and 8.2).
            block_size: u16 = 4096,
        };

        /// Errors returned by `write`.
        pub const WriteError = encoder.SourceError || error{
            /// There are no channels, or more than 8 (RFC 9639 Section 8.2).
            InvalidChannels,
            /// The sample rate is 0, which is only allowed for non-audio, or
            /// above 1048575 Hz (RFC 9639 Section 8.2).
            InvalidSampleRate,
            /// `bits` is outside 4-32 (RFC 9639 Section 8.2).
            UnsupportedBits,
            /// `WriteOptions.block_size` is below 16 (RFC 9639 Sections 4.1 and 8.2).
            InvalidBlockSize,
            /// The stream has more samples than STREAMINFO's 36-bit total can
            /// count (RFC 9639 Section 8.2).
            TooManySamples,
            /// The number of samples is not a multiple of the number of channels.
            InvalidSampleCount,
            /// A sample is NaN or infinite.
            NonFiniteSample,
            /// `metadata` holds more than one SEEKTABLE (RFC 9639 Section 8.5).
            DuplicateSeekTable,
            /// `metadata` holds more than one VORBIS_COMMENT (RFC 9639 Section 8.6).
            DuplicateVorbisComment,
        };

        /// Writes a complete FLAC stream to `writer`: the `fLaC` marker, a
        /// STREAMINFO block, the blocks of `metadata` in their order, and the
        /// audio frames (RFC 9639 Section 6). The stream has a fixed block size,
        /// independent channels, and no wasted bits. Compression is not a goal.
        ///
        /// A sample `s` is written as `s` times the largest positive integer of
        /// `bits` bits, rounded to the nearest integer with ties away from zero,
        /// and clamped to the signed range of `bits` bits. The lowest integer is
        /// therefore written for a value that `read` returned for it, and values
        /// beyond the range are clamped to it.
        ///
        /// Blocks are written as they are, except SEEKTABLE: each of its points
        /// is moved to the written frame that holds its sample. A point that
        /// would repeat the frame of the one before it, or whose sample is past
        /// the end, becomes a placeholder. The table keeps its size. The offsets
        /// in a CUESHEET are sample numbers and are not touched.
        ///
        /// Without samples, the stream has no frames. STREAMINFO's total sample
        /// count is then 0, which RFC 9639 also uses for "unknown".
        ///
        /// Invalid fields, samples, and metadata are rejected before anything is
        /// written. After any other error, `writer` may have received a partial
        /// stream.
        ///
        /// `writer` only receives sequential writes. Each frame is written as
        /// soon as it is encoded, except with `SubframeMode.fixed0` together with
        /// `StreamInfoMode.complete` or with a SEEKTABLE that has a point to
        /// place: the whole stream is then encoded in memory first.
        pub fn write(self: Self, writer: *std.Io.Writer, options: WriteOptions) WriteError!void {
            if (self.channels < 1 or self.channels > 8) return error.InvalidChannels;
            if (self.sample_rate == 0 or self.sample_rate > std.math.maxInt(u20)) return error.InvalidSampleRate;
            if (self.bits < 4 or self.bits > 32) return error.UnsupportedBits;
            if (options.block_size < 16) return error.InvalidBlockSize;
            if (self.samples.len % self.channels != 0) return error.InvalidSampleCount;
            const total_samples = self.samples.len / self.channels;
            if (total_samples > std.math.maxInt(u36)) return error.TooManySamples;
            for (self.samples) |sample| {
                if (!std.math.isFinite(sample)) return error.NonFiniteSample;
            }

            var seek_tables: usize = 0;
            var vorbis_comments: usize = 0;
            for (self.metadata) |block| {
                switch (block) {
                    .seek_table => seek_tables += 1,
                    .vorbis_comment => vorbis_comments += 1,
                    else => {},
                }
                _ = try block.length();
            }
            if (seek_tables > 1) return error.DuplicateSeekTable;
            if (vorbis_comments > 1) return error.DuplicateVorbisComment;

            const channels: usize = self.channels;
            const block_length: usize = @min(options.block_size, total_samples);
            const scratch = try options.allocator.alloc(i64, channels * block_length);
            defer options.allocator.free(scratch);
            var source: Source = .{
                .samples = self.samples,
                .channels = channels,
                .scratch = scratch,
                .max = @floatFromInt((@as(i64, 1) << @intCast(self.bits - 1)) - 1),
            };

            try encoder.encodeSource(options.allocator, writer, &source, channels, total_samples, self.metadata, .{
                .sample_rate = @intCast(self.sample_rate),
                .bits_per_sample = @intCast(self.bits),
                .block_size = options.block_size,
                .subframe_mode = options.subframe_mode,
                .stream_info_mode = options.stream_info_mode,
            });
        }

        /// Turns one block of interleaved samples at a time into the planar
        /// integers that the encoder takes, so that no second copy of the whole
        /// stream is needed.
        const Source = struct {
            samples: []const T,
            channels: usize,
            /// Room for one block of every channel.
            scratch: []i64,
            /// The largest positive sample of the bit depth.
            max: Wide,
            buffer: [8][]const i64 = undefined,

            pub fn block(self: *Source, start: usize, length: usize) []const []const i64 {
                for (self.buffer[0..self.channels], 0..) |*slice, c| {
                    const planar = self.scratch[c * length ..][0..length];
                    for (planar, 0..) |*sample, i| {
                        const scaled = @as(Wide, self.samples[(start + i) * self.channels + c]) * self.max;
                        sample.* = @intFromFloat(@round(std.math.clamp(scaled, -self.max - 1, self.max)));
                    }
                    slice.* = planar;
                }
                return self.buffer[0..self.channels];
            }
        };
    };
}
