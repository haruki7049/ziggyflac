# ziggyflac

A [FLAC](https://xiph.org/flac/) (Free Lossless Audio Codec) library written in Zig, following [RFC 9639](https://www.rfc-editor.org/rfc/rfc9639). It is pure Zig: it has no C dependencies (such as `libFLAC`) and no Zig dependencies.

It is made of two modules, one layered on the other:

- **`flacontainer`**: the low-level container layer. It parses and writes the raw structure of a FLAC stream (the `fLaC` marker, metadata blocks, and audio frames with their subframes) without interpreting the audio.
- **`ziggyflac`**: the high-level sample layer. It reads a whole stream into floating point samples, and writes them back. It builds on `flacontainer`.

Writing is deliberately minimal: it produces correct streams, not small ones (see [Encoding](#encoding)).

## Requirements

Zig 0.17.1. This is the `minimum_zig_version` in `build.zig.zon`, and the version the tests are run with.

## Installation

Add the package to your `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/haruki7049/ziggyflac
```

Then import the modules in your `build.zig`. Import `flacontainer` as well as `ziggyflac` if your code uses its types:

```zig
const ziggyflac_dep = b.dependency("ziggyflac", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("flacontainer", ziggyflac_dep.module("flacontainer"));
exe.root_module.addImport("ziggyflac", ziggyflac_dep.module("ziggyflac"));
```

## Usage

`ziggyflac.Flac(T)` is a FLAC stream in memory, in the same shape as `Wave(T)` of [zigggwavvv](https://github.com/haruki7049/zigggwavvv). `T` is the floating point type of the samples (`f32`, `f64`, `f80`, or `f128`), and the fields are:

- `sample_rate`: samples per second of one channel (`u32`).
- `channels`: the number of channels (`u16`).
- `bits`: bits per sample in the stream, 4 to 32 (`u16`).
- `samples`: the samples of all channels, interleaved (`[]const T`). An integer sample is divided by the largest positive integer of `bits` bits, so it lies in `-1.0..1.0`, except that the lowest integer is slightly below `-1.0`.
- `metadata`: every metadata block but STREAMINFO, PADDING included, in stream order (`[]const flacontainer.metadata.Block`).

With `f32`, streams of up to 25 bits per sample are kept exactly. From 26 bits on, some samples are rounded, so use `f64` or a wider type.

`read` takes any `*std.Io.Reader`, and `write` any `*std.Io.Writer`. Both work on the whole stream: there is no function that decodes or encodes it piece by piece.

### Reading example

```zig
const std = @import("std");
const ziggyflac = @import("ziggyflac");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var file = try std.Io.Dir.cwd().openFile(init.io, "input.flac", .{});
    defer file.close(init.io);
    var buffer: [4096]u8 = undefined;
    var file_reader = file.reader(init.io, &buffer);

    const flac = try ziggyflac.Flac(f32).read(allocator, &file_reader.interface);
    defer flac.deinit(allocator);

    std.debug.print("{} Hz, {} channels, {} bits per sample, {} samples per channel\n", .{
        flac.sample_rate,
        flac.channels,
        flac.bits,
        flac.samples.len / flac.channels,
    });
}
```

### Writing example

This example writes one second of a stereo sine wave to a file.

```zig
const std = @import("std");
const ziggyflac = @import("ziggyflac");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const sample_rate = 44100;

    // Interleaved: left, right, left, right, ...
    const samples = try allocator.alloc(f32, sample_rate * 2);
    defer allocator.free(samples);
    for (0..sample_rate) |i| {
        const seconds = @as(f32, @floatFromInt(i)) / sample_rate;
        const value = @sin(2 * std.math.pi * 440 * seconds) * 0.6;
        samples[2 * i] = value;
        samples[2 * i + 1] = -value;
    }

    const flac = ziggyflac.Flac(f32).init(.{
        .sample_rate = sample_rate,
        .channels = 2,
        .bits = 16,
        .samples = samples,
    });

    var file = try std.Io.Dir.cwd().createFile(init.io, "output.flac", .{});
    defer file.close(init.io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(init.io, &buffer);

    try flac.write(&file_writer.interface, .{
        .allocator = allocator,
        .subframe_mode = .fixed0,
        .stream_info_mode = .complete,
    });
    try file_writer.interface.flush();
}
```

## Decoding

What `flacontainer.Stream` and `ziggyflac.Flac(T).read` support:

- **Stream**: native FLAC (`fLaC` marker). A leading ID3v2 tag is skipped if present.
- **Metadata blocks**: STREAMINFO, APPLICATION, SEEKTABLE, VORBIS_COMMENT, CUESHEET, and PICTURE are parsed and exposed on `flacontainer.Stream`, which skips PADDING. `flacontainer.readMetadata` and `Flac(T).metadata` keep every block in stream order, PADDING included.
- **STREAMINFO values**: `flacontainer.metadata.StreamInfo.read`, and so `flacontainer.Stream` and `Flac(T).read`, returns `error.InvalidBlockSize` for a minimum or maximum block size below 16 or a minimum above the maximum, and `error.InvalidBitsPerSample` for a bit depth below 4. A sample rate of 0 is accepted, because RFC 9639 permits it for data that is not audio.
- **CUESHEET values**: `flacontainer.metadata.CueSheet.read`, and so `flacontainer.Stream` and `Flac(T).read`, returns `error.InvalidCueSheet` for a cuesheet that breaks a requirement of RFC 9639 Section 8.7: a missing or misplaced lead-out track, a track number that is forbidden or used twice, a track without index points (or a lead-out track with them), index point numbers that do not start at 0 or 1 and increase by 1, or a non-zero reserved bit. With the CD-DA flag set, the track numbers, the number of index points, and the 588-sample alignment of the offsets are checked too. The media catalog number, the ISRCs, and the number of lead-in samples are not checked. This check can reject a file written by the reference `flac` encoder: with `--cuesheet` on 44.1 kHz, 16-bit stereo input whose length is not a multiple of 588 samples, flac 1.5.0 clears the CD-DA flag but keeps the lead-out track number 170, while Section 8.7 requires 255 for a cuesheet that is not CD-DA.
- **Vorbis comment field names**: `flacontainer.metadata.VorbisComment.read`, and so `flacontainer.Stream` and `Flac(T).read`, returns `error.InvalidCommentFieldName` for a field whose name, the part before the first `=` or the whole field if it has none, has a byte outside 0x20-0x7E. A field without a `=` and with a valid name is accepted. The field contents and the vendor string are not checked to be valid UTF-8.
- **PICTURE media type**: `flacontainer.metadata.Picture.read`, and so `flacontainer.Stream` and `Flac(T).read`, returns `error.InvalidMimeType` for a media type with a byte outside 0x20-0x7E, a trailing NUL included. An empty media type is accepted. The description is not checked to be valid UTF-8.
- **Frames**: fixed and variable block size streams, with all block size and sample rate codes of the frame header, including the uncommon ones. The CRC-8 of every frame header and the CRC-16 of every frame are verified. `Flac(T).read` returns `error.BlockingStrategyChanged` for a frame whose blocking strategy bit differs from the first frame's, and `error.BlockingStrategyMismatch` for a fixed block size stream whose STREAMINFO minimum and maximum block sizes differ. RFC 9639 does not require the latter rejection. `flacontainer.Stream` makes neither check. `Flac(T).read` also returns `error.SampleRateMismatch` for a frame whose header states a sample rate other than STREAMINFO's; a header that refers to STREAMINFO is accepted.
- **Subframes**: CONSTANT, VERBATIM, FIXED (orders 0 to 4), and LPC (orders 1 to 32), including wasted bits.
- **Channels**: independent (1 to 8 channels), left/side, right/side, and mid/side. Decorrelation is undone, so the result always holds the channels themselves.
- **Output**: interleaved samples of type `T` (see [Usage](#usage)). Bit depths up to 32 are supported; the tests cover 8, 12, 16, 20, 24, and 32 bits per sample. `Flac(T).read` returns `error.BitsPerSampleMismatch` for a frame whose header declares a bit depth other than STREAMINFO's, so a stream that changes its bit depth is rejected (RFC 9639 permits this), and `error.SampleOutOfRange` for a frame with a decoded sample that does not fit the bit depth. `flacontainer.Stream` does not make these checks.
- **Frame length**: `Flac(T).read` returns `error.InvalidBlockSize` for a frame above STREAMINFO's maximum block size, and for a frame below the minimum block size (every frame of 1 to 15 samples included) that another frame follows. Only the last frame may be that short. `flacontainer.Stream` does not make this check.
- **Total sample count**: unless STREAMINFO declares it as 0 (unknown), `Flac(T).read` returns `error.SampleCountMismatch` for a frame that exceeds it, and at the end of a stream that holds fewer samples, such as a file cut at a frame boundary. `flacontainer.Stream` does not make this check.
- **MD5 signature**: unless STREAMINFO's MD5 signature is all zeros (unknown), `Flac(T).read` compares it with the decoded samples and returns `error.Md5Mismatch` at the end of a stream that does not match it. `flacontainer.Stream` does not make this check.
- **Frame and sample numbers**: `Flac(T).read` returns `error.CodedNumberMismatch` for a frame whose coded number is not the number of frames (fixed block size) or samples (variable block size) preceding it, so missing, repeated, or reordered frames are rejected, as is a stream that starts in the middle of a longer one without renumbered frames. `flacontainer.Stream` does not make this check.

## Encoding

What `ziggyflac.Flac(T).write` writes:

- **Stream**: the `fLaC` marker, a STREAMINFO block, the blocks of `metadata` in their order, and the audio frames.
- **Sample values**: a sample `s` is written as `s` times the largest positive integer of `bits` bits, rounded to the nearest integer with ties away from zero, and clamped to the signed range of `bits` bits. So the lowest integer (-32768 at 16 bits) is written for the value that `read` returns for it, and values beyond the range are clamped. NaN and infinity are rejected with `error.NonFiniteSample`.
- **Metadata**: every block is written as it is, PADDING included, except SEEKTABLE. Each seek point is moved to the written frame that holds its sample, because the frames differ from the ones it was made for. A point that would repeat the frame of the one before it, or whose sample is past the end, becomes a placeholder. The table keeps its size. Sample offsets in a CUESHEET are not touched.
- **Subframes**: only VERBATIM and FIXED of order 0, chosen for the whole stream with `WriteOptions.subframe_mode`. FIXED order 0 stores the samples themselves, Rice coded with a per-subframe parameter and a single partition. A block containing the sample -2^31 (at 32 bits per sample) falls back to VERBATIM, as RFC 9639 Section 9.2.7.3 requires.
- **Channels**: independent only, 1 to 8 channels. There is no stereo decorrelation.
- **Blocks**: a fixed block size, `WriteOptions.block_size` (16 to 65535, 4096 by default), with only the last frame shorter. There is no variable block size.
- **Bit depth**: 4 to 32 bits per sample.
- **STREAMINFO**: `WriteOptions.stream_info_mode` chooses between `.complete` (minimum and maximum frame size, total sample count, and MD5 signature filled in) and `.unknown` (the values RFC 9639 defines as "not known": 0, and an all-zero MD5 signature). The block sizes are always set, to `WriteOptions.block_size`.
- **No samples**: the stream has no audio frames. Its total sample count of 0 also means "unknown" in RFC 9639.
- **Memory**: the samples are converted and each frame is written one block at a time. The exception is `.fixed0` together with `.complete` or with a SEEKTABLE that has a point to place: what comes before the frames then depends on their sizes, so the whole stream is encoded in memory before anything is written. The output `*std.Io.Writer` only receives sequential writes.
- **Compression**: not a goal. There are no predictors beyond FIXED order 0.

The output is not guaranteed to be in the FLAC streamable subset (RFC 9639 Section 7). It is only when all of these hold:

- the sample rate is at most 65535 Hz, or a multiple of 10 Hz no greater than 655350 Hz,
- the bit depth is one of 8, 12, 16, 20, 24, or 32,
- the block size is at most 16384, and at most 4608 if the sample rate is 48 kHz or lower.

Any other sample rate or bit depth is written as a reference to STREAMINFO in the frame header, and any larger block size exceeds the limits above.

## Known limitations

- There is no seeking. SEEKTABLE blocks are parsed and written, but not used for reading.
- `Flac(T).read` and `write` hold the whole stream in memory. A leading ID3v2 tag is skipped by `read` and is not written back.
- `Flac(T).read` cannot decode variable block size streams written before July 2007, such as those of Flake 0.11. They do not set the blocking strategy bit (RFC 9639 Appendix B.1), so they look like fixed block size streams whose STREAMINFO minimum and maximum block sizes differ, and it returns `error.BlockingStrategyMismatch`. File 27 in the `subset` folder of the [IETF FLAC test files](https://github.com/ietf-wg-cellar/flac-test-files) is one: the reference `flac` 1.5.0 decodes it, and `flacontainer.Stream` reads its frames.
- Every metadata block except PADDING, PICTURE included, is held in memory until `deinit`.
- Ogg FLAC is not supported: only native FLAC streams are read.
- Metadata blocks of a reserved type (RFC 9639 Section 8.1) are not skipped; they make `Stream.read` fail with `error.InvalidBlockType`.
- `Flac(T).write` only writes VERBATIM and FIXED order 0 subframes, with independent channels and a fixed block size, so its output is larger than that of a real FLAC encoder.
- The output of `write` is not guaranteed to be in the streamable subset (see [Encoding](#encoding)).

## Development

Zig 0.17.1 is required. A [Nix](https://nixos.org/) development shell with the formatters is defined in `flake.nix`.

```sh
zig build        # builds the ziggyflac and flacontainer static libraries
zig build test   # runs the tests of both modules
treefmt          # formats Zig, Nix, Markdown, GitHub Actions, and shell files
```

### Interoperability tests

`tests/interop/` holds tests that write PCM with `ziggyflac.Flac(T).write`, decode the stream with the reference `flac` decoder, and compare its output with the original samples. They also read files written by `flac`, with a seek table and tags, and write them again. They run as part of `zig build test`, over a layered parameter matrix (every bit depth, channel count, block size, and sample rate code, several contents and lengths, and a fixed-seed pseudo-random sample of further combinations).

`flac` is a test-time tool only; the library has no C dependency. The build option `-Dflac-interop` chooses what happens when `flac` is not on `PATH`:

- `auto` (the default): the interoperability tests are skipped.
- `required`: the interoperability tests fail. The Nix development shell provides `flac`, and `nix flake check` runs the tests in this mode.

```sh
zig build test -Dflac-interop=required
```

## License

Licensed under either of

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE))
- MIT license ([LICENSE-MIT](LICENSE-MIT))

at your option.
