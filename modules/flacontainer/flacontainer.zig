//! `flacontainer` is the low-level layer of ziggyflac: it parses and writes
//! the raw structure of a FLAC stream (RFC 9639) - the `fLaC` marker, the
//! metadata blocks, and the audio frames with their subframes - without
//! interpreting the audio. Turning subframes into PCM samples, and PCM
//! samples into subframes, is the job of the `ziggyflac` module.
//!
//! Reading starts with `Stream.read`, which parses the metadata, and goes on
//! with `Stream.nextFrame`, which parses one audio frame at a time. Writing is
//! done piece by piece: `writeMarker`, `metadata.Header.write`,
//! `metadata.StreamInfo.write`, `metadata.Block.write`, and `audio.Frame.write`.
const std = @import("std");
const reader_buffer = @import("./flacontainer/reader_buffer.zig");

/// Constants of the FLAC format.
pub const constants = struct {
    /// The 4-byte marker that starts every FLAC stream: the ASCII text
    /// `fLaC` (RFC 9639 Section 6).
    pub const marker: []const u8 = "fLaC";
};

/// Metadata blocks (RFC 9639 Section 8): STREAMINFO, PADDING, APPLICATION,
/// SEEKTABLE, VORBIS_COMMENT, CUESHEET, and PICTURE.
pub const metadata = @import("./flacontainer/metadata.zig");
/// Audio frames (RFC 9639 Section 9): frame headers, subframes, residuals,
/// and the CRCs, plus the `BitReader` and `BitWriter` they are built on.
pub const audio = @import("./flacontainer/audio.zig");

/// Errors returned by `readMarker`.
pub const ReadMarkerError = std.Io.Reader.Error || error{
    /// The stream did not start with the `fLaC` marker (RFC 9639 Section 6).
    InvalidMarker,
    /// The buffer of the reader is too small (see `readMarker`).
    ReaderBufferTooSmall,
};

/// Reads and validates the leading `fLaC` marker (RFC 9639 Section 6) from
/// `reader`, first skipping a leading ID3v2 tag if present. RFC 9639
/// requires the marker to be the very first bytes of the stream, but some
/// real-world files are prefixed with an ID3v2 tag (not spec-compliant, but
/// written by taggers unaware of FLAC's container rules); this tolerates
/// exactly that one case rather than requiring the marker to be literally
/// the first 4 bytes.
///
/// The buffer of `reader` must hold at least 4 bytes, or 10 if the stream
/// starts with an ID3v2 tag, or `error.ReaderBufferTooSmall` is returned with
/// nothing consumed. A `std.Io.Reader.fixed` reader of any length is accepted.
pub fn readMarker(reader: *std.Io.Reader) ReadMarkerError!void {
    try reader_buffer.check(reader, constants.marker.len);
    try skipLeadingId3v2Tag(reader);
    const bytes = try reader.take(constants.marker.len);
    if (!std.mem.eql(u8, bytes, constants.marker)) return error.InvalidMarker;
}

/// Writes the `fLaC` marker (RFC 9639 Section 6) that starts every FLAC
/// stream to `writer`, the inverse of `readMarker`.
pub fn writeMarker(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(constants.marker);
}

/// Size of an ID3v2 header: "ID3" (3 bytes), major and minor version (1
/// byte each), flags (1 byte), and a 4-byte synchsafe size.
const id3v2_header_len = 10;
/// Size of an ID3v2 footer (ID3v2.4 only, present when the header's
/// footer-present flag is set): a fixed-size mirror of the header.
const id3v2_footer_len = 10;
/// The header flags byte's footer-present bit (ID3v2.4 only).
const id3v2_footer_flag: u8 = 0x10;

/// If `reader` starts with an ID3v2 tag ("ID3" followed by version, flags,
/// and a synchsafe size), discards it entirely - header, body, and footer if
/// present - so a `fLaC` marker following it can still be found. Does
/// nothing if the next bytes are not "ID3".
fn skipLeadingId3v2Tag(reader: *std.Io.Reader) (std.Io.Reader.Error || error{ReaderBufferTooSmall})!void {
    const prefix = reader.peek(3) catch |err| switch (err) {
        error.EndOfStream => return,
        else => |e| return e,
    };
    if (!std.mem.eql(u8, prefix, "ID3")) return;

    try reader_buffer.check(reader, id3v2_header_len);
    const header = try reader.take(id3v2_header_len);
    const flags = header[5];
    const size_bytes = header[6..10];

    // The size is "synchsafe": 4 bytes, each contributing its low 7 bits,
    // most significant byte first (each byte's own top bit is always 0 in a
    // compliant tag, so masking it off is defensive, not load-bearing).
    var body_len: u32 = 0;
    for (size_bytes) |byte| body_len = (body_len << 7) | (byte & 0x7f);

    const footer_len: u32 = if (flags & id3v2_footer_flag != 0) id3v2_footer_len else 0;
    try reader.discardAll(body_len + footer_len);
}

/// The smallest buffer, in bytes, of a reader passed to `Stream.read`: the
/// 16-byte MD5 signature of STREAMINFO is the largest field that is read from
/// that buffer in one piece.
const min_reader_buffer_len = 16;

/// Everything a FLAC stream holds before its audio frames: the mandatory
/// STREAMINFO metadata block, and every APPLICATION, SEEKTABLE,
/// VORBIS_COMMENT, CUESHEET, and PICTURE block (RFC 9639 Sections 8.4-8.8).
/// PADDING blocks (Section 8.3) are checked to hold only zero bytes and are not
/// kept. The audio frames are not kept either: `nextFrame` reads them one at a
/// time.
pub const Stream = struct {
    /// The STREAMINFO block (RFC 9639 Section 8.2), of which a stream has
    /// exactly one.
    stream_info: metadata.StreamInfo,
    /// Every APPLICATION block, in stream order (RFC 9639 permits zero or
    /// more). Owned by this `Stream` and freed by `deinit`. Defaults to
    /// empty, for callers building a `Stream` value directly instead of
    /// through `read` (e.g. in tests).
    applications: []metadata.Application = &.{},
    /// The SEEKTABLE block, if present (RFC 9639 permits at most one).
    /// Owned by this `Stream` and freed by `deinit`.
    seek_table: ?metadata.SeekTable = null,
    /// The VORBIS_COMMENT block, if present (RFC 9639 permits at most one).
    /// Owned by this `Stream` and freed by `deinit`.
    vorbis_comment: ?metadata.VorbisComment = null,
    /// Every CUESHEET block, in stream order (RFC 9639 does not limit their
    /// number). Owned by this `Stream` and freed by `deinit`. Defaults to
    /// empty, for callers building a `Stream` value directly instead of
    /// through `read` (e.g. in tests).
    cue_sheets: []metadata.CueSheet = &.{},
    /// Every PICTURE block, in stream order (RFC 9639 permits zero or
    /// more). Owned by this `Stream` and freed by `deinit`. Defaults to
    /// empty, for callers building a `Stream` value directly instead of
    /// through `read` (e.g. in tests).
    pictures: []metadata.Picture = &.{},

    /// Errors returned by `read`.
    pub const ReadError = ReadMarkerError ||
        metadata.Header.ReadError ||
        metadata.StreamInfo.ReadError ||
        metadata.Padding.ReadError ||
        metadata.Application.ReadError ||
        metadata.SeekTable.ReadError ||
        metadata.VorbisComment.ReadError ||
        metadata.CueSheet.ReadError ||
        metadata.Picture.ReadError ||
        error{
            /// The first metadata block is not a STREAMINFO block, which
            /// every stream must start with (RFC 9639 Sections 8 and 8.2).
            /// Returned as soon as the header of that block has been read,
            /// even if a STREAMINFO block follows later.
            MissingStreamInfo,
            /// A second STREAMINFO block appeared (RFC 9639 Section 8.2
            /// permits only one).
            DuplicateStreamInfo,
            /// The length in a metadata block header does not match the body
            /// of the block (RFC 9639 Section 8.1).
            InvalidBlockLength,
            /// A second SEEKTABLE block appeared (RFC 9639 permits at most one).
            DuplicateSeekTable,
            /// A second VORBIS_COMMENT block appeared (RFC 9639 permits at most one).
            DuplicateVorbisComment,
            /// The buffer of the reader holds fewer than 16 bytes, and the
            /// reader is not a `std.Io.Reader.fixed` one. Nothing has been
            /// read from it.
            ReaderBufferTooSmall,
        };

    /// Reads the marker (see `readMarker`) and every metadata block from
    /// `reader`, and stops before the first audio frame. Call `nextFrame` with
    /// the same `reader` to read the frames. The STREAMINFO MD5 signature is
    /// stored but not checked against the audio.
    ///
    /// The buffer of `reader` must hold at least 16 bytes, or
    /// `error.ReaderBufferTooSmall` is returned. A `std.Io.Reader.fixed` reader
    /// of any length is accepted, because its buffer holds its whole input.
    ///
    /// `allocator` backs every returned value, all owned by the returned
    /// `Stream` and freed together by `deinit`.
    pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator) ReadError!Stream {
        const meta = try readMetadata(reader, allocator);
        errdefer meta.deinit(allocator);

        var counts: struct { applications: usize = 0, cue_sheets: usize = 0, pictures: usize = 0 } = .{};
        for (meta.blocks) |block| switch (block) {
            .application => counts.applications += 1,
            .cue_sheet => counts.cue_sheets += 1,
            .picture => counts.pictures += 1,
            .padding, .seek_table, .vorbis_comment => {},
        };

        // Everything is allocated before any block changes its owner.
        const applications = try allocator.alloc(metadata.Application, counts.applications);
        errdefer allocator.free(applications);
        const cue_sheets = try allocator.alloc(metadata.CueSheet, counts.cue_sheets);
        errdefer allocator.free(cue_sheets);
        const pictures = try allocator.alloc(metadata.Picture, counts.pictures);

        var result: Stream = .{
            .stream_info = meta.stream_info,
            .applications = applications,
            .cue_sheets = cue_sheets,
            .pictures = pictures,
        };
        counts = .{};
        for (meta.blocks) |block| switch (block) {
            // Checked to hold only zeros, and not kept.
            .padding => {},
            .application => |value| {
                applications[counts.applications] = value;
                counts.applications += 1;
            },
            .seek_table => |value| result.seek_table = value,
            .vorbis_comment => |value| result.vorbis_comment = value,
            .cue_sheet => |value| {
                cue_sheets[counts.cue_sheets] = value;
                counts.cue_sheets += 1;
            },
            .picture => |value| {
                pictures[counts.pictures] = value;
                counts.pictures += 1;
            },
        };
        // The blocks now belong to `result`; only the list itself is freed.
        allocator.free(meta.blocks);
        return result;
    }

    /// Errors returned by `nextFrame`.
    pub const NextFrameError = audio.Frame.ReadError;

    /// Reads the next audio frame from `reader`, or returns `null` if `reader`
    /// ends exactly at a frame boundary, which is the end of the stream.
    /// `reader` must be the one passed to `read`, not read by anything else in
    /// between.
    ///
    /// A stream that ends inside a frame is an error. Both the CRC-8 of the
    /// frame header and the CRC-16 of the frame are verified. After an error,
    /// `reader` is left at an unspecified position, so no further frame can be
    /// read from it.
    ///
    /// The buffer of `reader` must hold at least 2 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted. A `reader` that
    /// `read` accepted is large enough.
    ///
    /// The caller owns the returned frame and must call `audio.Frame.deinit` on
    /// it with the same `allocator`. It does not have to be the one passed to
    /// `read`.
    pub fn nextFrame(self: Stream, reader: *std.Io.Reader, allocator: std.mem.Allocator) NextFrameError!?audio.Frame {
        // `Frame.read` needs 2 bytes, and would only say so after the peek.
        try reader_buffer.check(reader, 2);
        // A clean end of stream is only valid right at a frame boundary; any
        // error.EndOfStream from within Frame.read itself (a truncated frame)
        // still propagates as a real error.
        _ = reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
        return try audio.Frame.read(reader, allocator, self.stream_info.bits_per_sample);
    }

    /// Frees everything this `Stream` owns. `allocator` must be the one
    /// passed to `read`.
    pub fn deinit(self: Stream, allocator: std.mem.Allocator) void {
        for (self.applications) |application| application.deinit(allocator);
        allocator.free(self.applications);
        if (self.seek_table) |value| value.deinit(allocator);
        if (self.vorbis_comment) |value| value.deinit(allocator);
        for (self.cue_sheets) |cue_sheet| cue_sheet.deinit(allocator);
        allocator.free(self.cue_sheets);
        for (self.pictures) |picture| picture.deinit(allocator);
        allocator.free(self.pictures);
    }
};

/// The STREAMINFO block and every other metadata block of a stream, in stream
/// order.
pub const Metadata = struct {
    /// The STREAMINFO block (RFC 9639 Section 8.2), which is always the first.
    stream_info: metadata.StreamInfo,
    /// Every block after STREAMINFO, PADDING included, in stream order. Owned by
    /// this `Metadata` and freed by `deinit`.
    blocks: []metadata.Block,

    /// Frees `blocks` and what each of them owns. `allocator` must be the one
    /// passed to `readMetadata`.
    pub fn deinit(self: Metadata, allocator: std.mem.Allocator) void {
        for (self.blocks) |block| block.deinit(allocator);
        allocator.free(self.blocks);
    }
};

/// Like `Stream.read`, but keeps the metadata blocks as one list in stream
/// order, PADDING included, so that they can be written back. Call
/// `audio.Frame.read`, or use `Stream.read` instead, to go on to the frames.
///
/// The requirements on the buffer of `reader` and the errors are those of
/// `Stream.read`.
pub fn readMetadata(reader: *std.Io.Reader, allocator: std.mem.Allocator) Stream.ReadError!Metadata {
    try reader_buffer.check(reader, min_reader_buffer_len);
    try readMarker(reader);

    var stream_info: ?metadata.StreamInfo = null;
    var has_seek_table = false;
    var has_vorbis_comment = false;

    var blocks: std.ArrayList(metadata.Block) = .empty;
    errdefer {
        for (blocks.items) |block| block.deinit(allocator);
        blocks.deinit(allocator);
    }

    var is_last = false;
    while (!is_last) {
        const header = try metadata.Header.read(reader);
        is_last = header.is_last;
        // STREAMINFO has to be the first metadata block.
        if (stream_info == null and header.block_type != .stream_info) return error.MissingStreamInfo;

        const block: metadata.Block = switch (header.block_type) {
            .stream_info => {
                if (stream_info != null) return error.DuplicateStreamInfo;
                if (header.length != metadata.StreamInfo.body_length) return error.InvalidBlockLength;
                stream_info = try metadata.StreamInfo.read(reader);
                continue;
            },
            .padding => block: {
                try metadata.Padding.skip(reader, header.length);
                break :block .{ .padding = header.length };
            },
            .application => .{ .application = try metadata.Application.read(reader, allocator, header.length) },
            .seek_table => block: {
                if (has_seek_table) return error.DuplicateSeekTable;
                has_seek_table = true;
                break :block .{ .seek_table = try metadata.SeekTable.read(reader, allocator, header.length) };
            },
            .vorbis_comment => block: {
                if (has_vorbis_comment) return error.DuplicateVorbisComment;
                has_vorbis_comment = true;
                break :block .{ .vorbis_comment = try readSizedBlock(metadata.VorbisComment, reader, allocator, header.length) };
            },
            .cue_sheet => .{ .cue_sheet = try readSizedBlock(metadata.CueSheet, reader, allocator, header.length) },
            .picture => .{ .picture = try readSizedBlock(metadata.Picture, reader, allocator, header.length) },
        };
        errdefer block.deinit(allocator);
        try blocks.append(allocator, block);
    }

    return .{
        // Set by the first iteration, which only accepts STREAMINFO.
        .stream_info = stream_info.?,
        .blocks = try blocks.toOwnedSlice(allocator),
    };
}

/// Reads a metadata block body of `length` bytes from `reader` with
/// `Block.read`, for the block types whose `read` does not take the length.
/// Returns `error.InvalidBlockLength` if the body does not take up exactly
/// `length` bytes (RFC 9639 Section 8.1), and `error.EndOfStream` if `reader`
/// ends inside the block.
fn readSizedBlock(
    comptime Block: type,
    reader: *std.Io.Reader,
    allocator: std.mem.Allocator,
    length: u24,
) (Block.ReadError || error{InvalidBlockLength})!Block {
    // The buffer has to hold the largest field a block reads in one piece:
    // the 128-byte media catalog number of CUESHEET.
    var buffer: [128]u8 = undefined;
    var limited = reader.limited(.limited(length), &buffer);
    const block = Block.read(&limited.interface, allocator) catch |err| switch (err) {
        // Either the body asks for more than `length`, or `reader` ended.
        error.EndOfStream => return if (limited.remaining == .nothing) error.InvalidBlockLength else error.EndOfStream,
        else => |e| return e,
    };
    errdefer block.deinit(allocator);
    if (limited.remaining != .nothing or limited.interface.bufferedLen() != 0) return error.InvalidBlockLength;
    return block;
}

/// The frames `readTestFrames` read, for tests only.
const TestFrames = struct {
    frames: []audio.Frame,

    fn deinit(self: TestFrames) void {
        for (self.frames) |frame| frame.deinit(std.testing.allocator);
        std.testing.allocator.free(self.frames);
    }
};

/// Reads every remaining frame of `stream` from `reader`, for tests only.
fn readTestFrames(stream: Stream, reader: *std.Io.Reader) !TestFrames {
    var frames: std.ArrayList(audio.Frame) = .empty;
    errdefer {
        for (frames.items) |frame| frame.deinit(std.testing.allocator);
        frames.deinit(std.testing.allocator);
    }
    while (try stream.nextFrame(reader, std.testing.allocator)) |frame| {
        errdefer frame.deinit(std.testing.allocator);
        try frames.append(std.testing.allocator, frame);
    }
    return .{ .frames = try frames.toOwnedSlice(std.testing.allocator) };
}

test {
    std.testing.refAllDecls(metadata);
    std.testing.refAllDecls(audio);
}

test "The marker is just fLaC" {
    try std.testing.expectEqualStrings(constants.marker, "fLaC");
}

test "readMarker accepts a valid fLaC marker" {
    var reader: std.Io.Reader = .fixed("fLaC");
    try readMarker(&reader);
}

test "readMarker rejects an invalid marker" {
    var reader: std.Io.Reader = .fixed("RIFF");
    try std.testing.expectError(error.InvalidMarker, readMarker(&reader));
}

test "readMarker rejects a truncated stream" {
    var reader: std.Io.Reader = .fixed("fLa");
    try std.testing.expectError(error.EndOfStream, readMarker(&reader));
}

test "readMarker rejects Ogg FLAC (an Ogg-encapsulated stream)" {
    // Ogg FLAC wraps FLAC packets in an Ogg container instead of using the
    // native marker/metadata/frame structure this reader implements; there
    // is no Ogg-page support anywhere in this repo. An Ogg page starts with
    // the "OggS" capture pattern, which readMarker rejects the same way as
    // any other non-"fLaC" prefix.
    var reader: std.Io.Reader = .fixed("OggS");
    try std.testing.expectError(error.InvalidMarker, readMarker(&reader));
}

test "readMarker skips a leading ID3v2 tag with no body" {
    // Some real-world files prepend an ID3v2 tag before the "fLaC" marker
    // (not RFC 9639-compliant, but written by taggers unaware of FLAC's
    // container rules); readMarker tolerates exactly this case. Header:
    // "ID3", version 4.0, flags 0x00 (no footer), synchsafe size 0.
    const id3_header = "ID3" ++ [_]u8{ 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 };
    var reader: std.Io.Reader = .fixed(id3_header ++ "fLaC");
    try readMarker(&reader);
}

test "readMarker skips a leading ID3v2 tag with a body and footer" {
    // Same as above, but with a 5-byte body (synchsafe size 5, encoded as
    // 0x00,0x00,0x00,0x05) and the footer-present flag set (ID3v2.4 only,
    // flags 0x10), so the reader must also skip the 10-byte footer after the
    // body before finding the marker.
    const id3_header = "ID3" ++ [_]u8{ 0x04, 0x00, 0x10, 0x00, 0x00, 0x00, 0x05 };
    const body = [_]u8{ 'T', 'I', 'T', '2', 0xff };
    const footer = "3DI" ++ [_]u8{ 0x04, 0x00, 0x10, 0x00, 0x00, 0x00, 0x05 };
    var reader: std.Io.Reader = .fixed(id3_header ++ body ++ footer ++ "fLaC");
    try readMarker(&reader);
}

test "readMarker rejects a stream that only looks like it might have an ID3v2 tag" {
    // A 4-byte prefix that happens to start with "ID3" but isn't "fLaC"
    // either, and isn't long enough to even hold a full ID3v2 header.
    var reader: std.Io.Reader = .fixed("ID3!");
    try std.testing.expectError(error.EndOfStream, readMarker(&reader));
}

/// A metadata block whose header declares `length` bytes, which does not have
/// to be the length of `body`, for tests only.
fn testBlock(
    comptime is_last: bool,
    comptime block_type: metadata.BlockHeader,
    comptime length: u8,
    comptime body: []const u8,
) []const u8 {
    const flag: u8 = if (is_last) 0x80 else 0;
    return &([_]u8{ flag | @backingInt(block_type), 0, 0, length } ++ body[0..body.len].*);
}

/// A STREAMINFO body: 44100 Hz, 2 channels, 16 bits per sample, for tests only.
const test_stream_info_body = [_]u8{ 0x10, 0x00, 0x10, 0x00 } ++ @as([6]u8, @splat(0)) ++
    [_]u8{ 0x0a, 0xc4, 0x42, 0xf0 } ++ @as([20]u8, @splat(0));

/// The marker and a STREAMINFO block that other blocks follow, for tests only.
const test_stream_start = "fLaC" ++ [_]u8{ 0x00, 0x00, 0x00, 0x22 } ++ test_stream_info_body;

/// Expects `Stream.read` to fail with `expected` on `bytes`, for tests only.
fn expectReadError(expected: Stream.ReadError, bytes: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    try std.testing.expectError(expected, Stream.read(&reader, std.testing.allocator));
}

test "Stream.read rejects a STREAMINFO block whose length is not 34" {
    const short = comptime "fLaC" ++ testBlock(true, .stream_info, 0, &test_stream_info_body);
    try expectReadError(error.InvalidBlockLength, short);
    const long = comptime "fLaC" ++ testBlock(true, .stream_info, 35, &(test_stream_info_body ++ [_]u8{0}));
    try expectReadError(error.InvalidBlockLength, long);
}

test "Stream.read rejects a second STREAMINFO block" {
    const bytes = comptime test_stream_start ++ testBlock(true, .stream_info, 34, &test_stream_info_body);
    try expectReadError(error.DuplicateStreamInfo, bytes);
}

test "Stream.read rejects a SEEKTABLE block that is not a whole number of seek points" {
    const bytes = comptime test_stream_start ++ testBlock(true, .seek_table, 19, &@as([19]u8, @splat(0)));
    try expectReadError(error.InvalidBlockLength, bytes);
}

test "Stream.read rejects a block whose length does not match its body" {
    // Vendor string "test" and no comments.
    const vorbis_comment = [_]u8{ 4, 0, 0, 0, 't', 'e', 's', 't', 0, 0, 0, 0 };
    // A blank media catalog number, lead-in and flags, and no tracks.
    const cue_sheet: [396]u8 = @splat(0);
    // Picture type, two empty strings, four zero fields, and no data.
    const picture: [32]u8 = @splat(0);

    // A length of 0, although the body follows.
    const empty = comptime test_stream_start ++ testBlock(true, .vorbis_comment, 0, &vorbis_comment);
    try expectReadError(error.InvalidBlockLength, empty);

    // One byte less than the body takes.
    const short_vorbis = comptime test_stream_start ++ testBlock(true, .vorbis_comment, 11, &vorbis_comment);
    try expectReadError(error.InvalidBlockLength, short_vorbis);
    const short_picture = comptime test_stream_start ++ testBlock(true, .picture, 31, &picture);
    try expectReadError(error.InvalidBlockLength, short_picture);

    // One byte more than the body takes.
    const long_vorbis = comptime test_stream_start ++ testBlock(true, .vorbis_comment, 13, &(vorbis_comment ++ [_]u8{0}));
    try expectReadError(error.InvalidBlockLength, long_vorbis);
    const long_picture = comptime test_stream_start ++ testBlock(true, .picture, 33, &(picture ++ [_]u8{0}));
    try expectReadError(error.InvalidBlockLength, long_picture);

    // A CUESHEET without tracks takes 396 bytes, more than `testBlock` can
    // declare, so this one declares less.
    const short_cue_sheet = comptime test_stream_start ++ testBlock(true, .cue_sheet, 255, &cue_sheet);
    try expectReadError(error.InvalidBlockLength, short_cue_sheet);
}

test "Stream.read rejects a PADDING block with a byte that is not zero" {
    const bytes = comptime test_stream_start ++ testBlock(true, .padding, 2, &[_]u8{ 0x01, 0x02 });
    try expectReadError(error.InvalidPadding, bytes);
}

test "Stream.read rejects a PICTURE media type that is not printable ASCII" {
    // Picture type, the media type "a\n", an empty description, four zero
    // fields, and no data.
    const picture = "\x00\x00\x00\x03" ++ "\x00\x00\x00\x02a\n" ++ @as([24]u8, @splat(0));
    const bytes = comptime test_stream_start ++ testBlock(true, .picture, picture.len, picture);
    try expectReadError(error.InvalidMimeType, bytes);
}

test "Stream.read reports a stream that ends inside a block as EndOfStream" {
    const bytes = comptime test_stream_start ++ testBlock(true, .vorbis_comment, 12, &[_]u8{ 4, 0, 0, 0, 't', 'e' });
    try expectReadError(error.EndOfStream, bytes);
}

/// Bodies whose named length field is 0x00ffff00, far more than the block
/// holds, with the number of allocations made before that field, for tests only.
const oversized_fields = struct {
    const Case = struct { block_type: metadata.BlockHeader, body: []const u8, allocations: usize };

    const cases = [_]Case{
        // Vendor string length.
        .{ .block_type = .vorbis_comment, .body = "\x00\xff\xff\x00" ++ @as([4]u8, @splat(0)), .allocations = 0 },
        // Length of the only comment, after the vendor string "x".
        .{ .block_type = .vorbis_comment, .body = "\x01\x00\x00\x00x" ++ "\x01\x00\x00\x00" ++ "\x00\xff\xff\x00", .allocations = 1 },
        // Media type length.
        .{ .block_type = .picture, .body = "\x00\x00\x00\x03" ++ "\x00\xff\xff\x00" ++ @as([24]u8, @splat(0)), .allocations = 0 },
        // Description length, after the media type "a".
        .{ .block_type = .picture, .body = "\x00\x00\x00\x03" ++ "\x00\x00\x00\x01a" ++ "\x00\xff\xff\x00" ++ @as([20]u8, @splat(0)), .allocations = 1 },
        // Picture data length, after two empty strings and four zero fields.
        .{ .block_type = .picture, .body = "\x00\x00\x00\x03" ++ @as([24]u8, @splat(0)) ++ "\x00\xff\xff\x00", .allocations = 0 },
    };
};

test "Stream.read rejects a field longer than its block before allocating for it" {
    inline for (oversized_fields.cases) |case| {
        const bytes = comptime test_stream_start ++ testBlock(true, case.block_type, case.body.len, case.body);
        var reader: std.Io.Reader = .fixed(bytes);
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = case.allocations });
        try std.testing.expectError(error.InvalidBlockLength, Stream.read(&reader, failing.allocator()));
    }
}

test "Stream.read allocates little for a long block that the input does not back up" {
    inline for (oversized_fields.cases) |case| {
        // The block header declares the largest length, so the field fits in the
        // block, but the input ends right after the field.
        const bytes = test_stream_start ++ [_]u8{ 0x80 | @as(u8, @backingInt(case.block_type)), 0xff, 0xff, 0xff } ++ case.body;
        var reader: std.Io.Reader = .fixed(bytes);
        var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
        try std.testing.expectError(error.EndOfStream, Stream.read(&reader, counting.allocator()));
        try std.testing.expect(counting.allocated_bytes < 64 * 1024);
    }
}

test "Stream.read allocates little for a long APPLICATION or SEEKTABLE block that the input does not back up" {
    // These blocks have no length field of their own: the length in the block
    // header alone tells how much they hold. Both headers declare close to the
    // largest one, and the input ends early in the body.
    const application = test_stream_start ++ [_]u8{ 0x82, 0xff, 0xff, 0xff } ++ "test";
    // 0xfffff6 is the largest whole number of seek points, followed by one of them.
    const seek_table = test_stream_start ++ [_]u8{ 0x83, 0xff, 0xff, 0xf6 } ++ @as([18]u8, @splat(0));
    inline for (.{ application, seek_table }) |bytes| {
        var reader: std.Io.Reader = .fixed(bytes);
        var counting: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
        try std.testing.expectError(error.EndOfStream, Stream.read(&reader, counting.allocator()));
        try std.testing.expect(counting.allocated_bytes < 64 * 1024);
    }
}

test "Stream.read parses a small sample FLAC stream end-to-end" {
    // STREAMINFO body: 44100 Hz, 2 channels, 16 bits per sample.
    const stream_info_body = [_]u8{
        0x10, 0x00, 0x10, 0x00,
        0x00, 0x03, 0xe8, 0x00,
        0x07, 0xd0, 0x0a, 0xc4,
        0x42, 0xf0, 0x00, 0x0f,
        0x42, 0x40, 0x00, 0x01,
        0x02, 0x03, 0x04, 0x05,
        0x06, 0x07, 0x08, 0x09,
        0x0a, 0x0b, 0x0c, 0x0d,
        0x0e, 0x0f,
    };
    // Metadata block header: not last, STREAMINFO, length 34.
    const stream_info_header = [_]u8{ 0x00, 0x00, 0x00, 0x22 };

    const padding_body = [_]u8{ 0x00, 0x00, 0x00, 0x00 };
    // Metadata block header: last, PADDING, length 4.
    const padding_header = [_]u8{ 0x81, 0x00, 0x00, 0x04 };

    // Frame header: fixed blocksize, 2304 samples, 44100 Hz, 2 independent
    // channels, 16 bits per sample, frame number 0.
    const frame_header_body = [_]u8{ 0xff, 0xf8, 0x49, 0x18, 0x00 };
    const frame_header_crc = audio.HeaderCrc.hash(&frame_header_body);
    // Two CONSTANT subframes (one per channel), value 0: header byte (pad=0,
    // type=constant, no wasted bits) + a 16-bit zero sample, each.
    const subframe_bytes = [_]u8{ 0x00, 0x00, 0x00 } ++ [_]u8{ 0x00, 0x00, 0x00 };
    const frame_body = frame_header_body ++ [_]u8{frame_header_crc} ++ subframe_bytes;
    const frame_footer_crc = audio.FooterCrc.hash(&frame_body);

    const marker_bytes = [_]u8{ 'f', 'L', 'a', 'C' };
    var reader: std.Io.Reader = .fixed(&(marker_bytes ++
        stream_info_header ++ stream_info_body ++
        padding_header ++ padding_body ++
        frame_body ++ [_]u8{
        @intCast(frame_footer_crc >> 8),
        @intCast(frame_footer_crc & 0xff),
    }));

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 44_100), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(u4, 2), stream.stream_info.channels);
    try std.testing.expectEqual(@as(u6, 16), stream.stream_info.bits_per_sample);
    try std.testing.expectEqual(@as(usize, 1), read.frames.len);
    try std.testing.expectEqual(@as(u16, 2304), read.frames[0].header.block_size);
    try std.testing.expectEqual(@as(?u32, 44_100), read.frames[0].header.sample_rate);
    try std.testing.expectEqual(@as(usize, 2), read.frames[0].subframes.len);
    try std.testing.expectEqual(@as(i64, 0), read.frames[0].subframes[0].body.constant);
}

test "Stream.read parses a variable-blocksize stream, including a multi-byte coded sample number" {
    // STREAMINFO body: 8000 Hz, 1 channel, 16 bits per sample, 384 total
    // samples (two 192-sample frames), block size fixed at 192 for both.
    const stream_info_body = [_]u8{
        0x00, 0xc0, 0x00, 0xc0,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x01, 0xf4,
        0x00, 0xf0, 0x00, 0x00,
        0x01, 0x80, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00,
    };
    // Metadata block header: last, STREAMINFO, length 34.
    const stream_info_header = [_]u8{ 0x80, 0x00, 0x00, 0x22 };

    // Frame 0 header: variable blocksize, 192 samples (code 1), sample rate
    // from STREAMINFO, 1 independent channel, 16 bits per sample, coded
    // sample number 0 (single byte).
    const frame0_header_body = [_]u8{ 0xff, 0xf9, 0x10, 0x08, 0x00 };
    const frame0_header_crc = audio.HeaderCrc.hash(&frame0_header_body);
    // One CONSTANT subframe, value 100.
    const frame0_subframe_bytes = [_]u8{ 0x00, 0x00, 0x64 };
    const frame0_body = frame0_header_body ++ [_]u8{frame0_header_crc} ++ frame0_subframe_bytes;
    const frame0_footer_crc = audio.FooterCrc.hash(&frame0_body);

    // Frame 1 header: same as frame 0, but its coded sample number is 192
    // (the correct starting sample after frame 0's 192 samples, not a
    // sequential frame index) - encoded as a 2-byte coded number (RFC 9639
    // Section 9.1.5: 5 bits in the first byte, 6 in the continuation byte;
    // 192 = 0b000_11000000 -> first byte top 5 bits 0b00011, continuation
    // low 6 bits 0b000000).
    const frame1_header_body = [_]u8{ 0xff, 0xf9, 0x10, 0x08, 0xc3, 0x80 };
    const frame1_header_crc = audio.HeaderCrc.hash(&frame1_header_body);
    // One CONSTANT subframe, value -50.
    const frame1_subframe_bytes = [_]u8{ 0x00, 0xff, 0xce };
    const frame1_body = frame1_header_body ++ [_]u8{frame1_header_crc} ++ frame1_subframe_bytes;
    const frame1_footer_crc = audio.FooterCrc.hash(&frame1_body);

    const marker_bytes = [_]u8{ 'f', 'L', 'a', 'C' };
    var reader: std.Io.Reader = .fixed(&(marker_bytes ++
        stream_info_header ++ stream_info_body ++
        frame0_body ++ [_]u8{
        @intCast(frame0_footer_crc >> 8),
        @intCast(frame0_footer_crc & 0xff),
    } ++ frame1_body ++ [_]u8{
        @intCast(frame1_footer_crc >> 8),
        @intCast(frame1_footer_crc & 0xff),
    }));

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(usize, 2), read.frames.len);

    try std.testing.expectEqual(audio.BlockingStrategy.variable, read.frames[0].header.blocking_strategy);
    try std.testing.expectEqual(@as(u36, 0), read.frames[0].header.coded_number);
    try std.testing.expectEqual(@as(i64, 100), read.frames[0].subframes[0].body.constant);

    try std.testing.expectEqual(audio.BlockingStrategy.variable, read.frames[1].header.blocking_strategy);
    try std.testing.expectEqual(@as(u36, 192), read.frames[1].header.coded_number);
    try std.testing.expectEqual(@as(i64, -50), read.frames[1].subframes[0].body.constant);
}

test "Stream.read parses a real encoder-generated FLAC file" {
    // A 100-sample, 8 kHz, mono, 16-bit sine wave encoded by `flac` 1.5.0
    // (reference libFLAC), with the seek table and padding stripped to keep
    // the fixture minimal. Exercises real STREAMINFO, VORBIS_COMMENT, a
    // FIXED or LPC subframe, and both CRCs, none of which are hand-crafted.
    const bytes = @embedFile("testdata/tiny.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 8_000), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(u4, 1), stream.stream_info.channels);
    try std.testing.expectEqual(@as(u6, 16), stream.stream_info.bits_per_sample);
    try std.testing.expectEqual(@as(u36, 100), stream.stream_info.total_samples);
    try std.testing.expectEqual(@as(usize, 1), read.frames.len);
    try std.testing.expectEqual(@as(u16, 100), read.frames[0].header.block_size);
    try std.testing.expectEqual(@as(usize, 1), read.frames[0].subframes.len);

    try std.testing.expectEqualStrings("reference libFLAC 1.5.0 20250211", stream.vorbis_comment.?.vendor);
    try std.testing.expectEqual(@as(usize, 0), stream.vorbis_comment.?.comments.len);
}

test "Stream.read parses a real stereo FLAC file with channel decorrelation" {
    // 100 samples, 8 kHz, 2 channels, 16-bit, two different sine tones so the
    // encoder is free to pick any stereo decorrelation mode per frame.
    const bytes = @embedFile("testdata/stereo.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u4, 2), stream.stream_info.channels);
    try std.testing.expectEqual(@as(usize, 1), read.frames.len);
    try std.testing.expectEqual(@as(u4, 2), read.frames[0].header.channel_assignment.channelCount());
    try std.testing.expectEqual(@as(usize, 2), read.frames[0].subframes.len);
}

test "Stream.read walks multiple frames" {
    // The same 100-sample sine wave as the mono fixture, but encoded with a
    // blocksize of 32 samples so it spans several frames instead of one.
    const bytes = @embedFile("testdata/multiframe.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expect(read.frames.len > 1);

    var total_samples: usize = 0;
    for (read.frames) |frame| total_samples += frame.header.block_size;
    try std.testing.expectEqual(@as(usize, @intCast(stream.stream_info.total_samples)), total_samples);
}

test "Stream.read parses real CONSTANT subframes from silence" {
    // 50 samples of digital silence: the encoder should use a CONSTANT
    // subframe, previously only exercised with hand-crafted bytes.
    const bytes = @embedFile("testdata/silence.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(usize, 1), read.frames.len);
    try std.testing.expectEqual(audio.SubframeType.constant, read.frames[0].subframes[0].header.subframe_type);
    try std.testing.expectEqual(@as(i64, 0), read.frames[0].subframes[0].body.constant);
}

test "Stream.read parses a real SEEKTABLE metadata block" {
    // Same as the mono fixture, but encoded with the default seek table
    // (one seek point) instead of stripping it.
    const bytes = @embedFile("testdata/seektable.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 8_000), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(usize, 1), read.frames.len);

    try std.testing.expectEqual(@as(usize, 1), stream.seek_table.?.points.len);
    try std.testing.expectEqual(@as(u64, 0), stream.seek_table.?.points[0].sample_number);
}

test "Stream.read parses a real PICTURE metadata block" {
    // Same as the mono fixture, plus a PICTURE block (a 1x1 PNG) added via
    // the reference flac 1.5.0 encoder's `--picture=` (run ad hoc via
    // `nix run nixpkgs#flac --`, not added as a project dependency).
    // `metadata.Picture.read` itself is already unit-tested with
    // hand-crafted bytes; this confirms `Stream.read` walks past a real
    // PICTURE block (previously only SEEKTABLE and VORBIS_COMMENT had a
    // real-encoder fixture exercising them end-to-end), and that its data is
    // actually retrievable via `Stream.pictures`.
    const bytes = @embedFile("testdata/picture.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 8_000), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(usize, 1), read.frames.len);

    try std.testing.expectEqual(@as(usize, 1), stream.pictures.len);
    try std.testing.expectEqual(metadata.PictureType.front_cover, stream.pictures[0].picture_type);
    try std.testing.expectEqualStrings("image/png", stream.pictures[0].mime_type);
    try std.testing.expectEqualStrings("Test cover", stream.pictures[0].description);
    try std.testing.expectEqual(@as(u32, 1), stream.pictures[0].width);
    try std.testing.expectEqual(@as(u32, 1), stream.pictures[0].height);
    try std.testing.expectEqual(@as(u32, 24), stream.pictures[0].depth);
}

test "Stream.read parses a real CUESHEET metadata block" {
    // 588 samples (1 CD-DA sector, the minimum flac's cuesheet import
    // accepts), 44100 Hz, 2 channels, 16-bit, plus a CUESHEET block (one
    // track, one index point) added via the reference flac 1.5.0 encoder's
    // `--cuesheet=`. `metadata.CueSheet.read` itself is already unit-tested
    // with hand-crafted bytes; this confirms `Stream.read` walks past a real
    // CUESHEET block, and that its data is actually retrievable via
    // `Stream.cue_sheets`.
    const bytes = @embedFile("testdata/cuesheet.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 44_100), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(usize, 1), read.frames.len);

    // flac's cuesheet import adds the lead-out track (170, CD-DA convention)
    // after the one track imported from the .cue file.
    try std.testing.expectEqual(@as(usize, 1), stream.cue_sheets.len);
    const tracks = stream.cue_sheets[0].tracks;
    try std.testing.expectEqual(@as(usize, 2), tracks.len);
    try std.testing.expectEqual(@as(u8, 1), tracks[0].number);
    try std.testing.expectEqual(@as(usize, 1), tracks[0].indices.len);
    try std.testing.expectEqual(@as(u8, 170), tracks[1].number);
}

/// A whole CUESHEET block, header included, of a cuesheet that is not CD-DA
/// and has only its lead-out track, for tests only. It is 432 bytes long, too
/// long for `testBlock`.
fn testLeadOutCueSheetBlock(comptime is_last: bool, comptime lead_out_offset: u8) []const u8 {
    const header = [_]u8{ if (is_last) 0x85 else 0x05, 0x00, 0x01, 0xb0 };
    // Media catalog number, lead-in, flags, and reserved bytes, then the
    // number of tracks, and the offset, number, and remaining fields of one.
    return &(header ++ @as([395]u8, @splat(0)) ++ [_]u8{1} ++ @as([7]u8, @splat(0)) ++
        [_]u8{ lead_out_offset, 255 } ++ @as([27]u8, @splat(0)));
}

test "Stream.read keeps every CUESHEET block in stream order" {
    const bytes = comptime test_stream_start ++
        testLeadOutCueSheetBlock(false, 1) ++
        testLeadOutCueSheetBlock(true, 2);
    var reader: std.Io.Reader = .fixed(bytes);
    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), stream.cue_sheets.len);
    try std.testing.expectEqual(@as(u64, 1), stream.cue_sheets[0].tracks[0].offset);
    try std.testing.expectEqual(@as(u64, 2), stream.cue_sheets[1].tracks[0].offset);
}

test "Stream.read parses a frame-header sample rate requiring the 8-bit kHz escape" {
    // 20 samples, 37000 Hz (a multiple of 1000 not in the direct sample-rate
    // table), mono, 16-bit, encoded by the reference flac 1.5.0 encoder (run
    // ad hoc via `nix run nixpkgs#flac --`, not added as a project
    // dependency). RFC 9639 Section 9.1.2's sample-rate code has 11 direct
    // entries; 37000 matches none, so the encoder must use the 8-bit-kHz
    // escape (code 12) to represent it in the frame header at all.
    const bytes = @embedFile("testdata/rate37000.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 37_000), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(?u32, 37_000), read.frames[0].header.sample_rate);
}

test "Stream.read parses a frame-header sample rate requiring the direct 16-bit Hz escape" {
    // 20 samples, 11025 Hz (not a multiple of 1000 or 10, so neither the
    // 8-bit-kHz nor tenths-of-Hz escape can represent it exactly), mono,
    // 16-bit, encoded by the reference flac 1.5.0 encoder. The encoder must
    // use the direct 16-bit Hz escape (code 13).
    const bytes = @embedFile("testdata/rate11025.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 11_025), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(?u32, 11_025), read.frames[0].header.sample_rate);
}

test "Stream.read parses a frame-header sample rate requiring the tenths-of-Hz escape" {
    // 20 samples, 12340 Hz (a multiple of 10 but not of 1000, and not a
    // direct-Hz-representable... it is, but the encoder prefers the more
    // compact tenths-of-Hz form when a rate is a multiple of 10), mono,
    // 16-bit, encoded by the reference flac 1.5.0 encoder. The encoder must
    // use the tenths-of-Hz escape (code 14) to represent it most compactly.
    const bytes = @embedFile("testdata/rate12340.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 12_340), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(?u32, 12_340), read.frames[0].header.sample_rate);
}

test "FrameHeader.write reproduces flac's frame headers for uncommon sample rates" {
    for ([_][]const u8{
        @embedFile("testdata/rate37000.flac"),
        @embedFile("testdata/rate11025.flac"),
        @embedFile("testdata/rate12340.flac"),
    }) |bytes| {
        var reader: std.Io.Reader = .fixed(bytes);
        const stream = try Stream.read(&reader, std.testing.allocator);
        defer stream.deinit(std.testing.allocator);

        // `reader` now stands at the first frame.
        const frame = bytes[reader.seek..];
        var frame_reader: std.Io.Reader = .fixed(frame);
        const header = try audio.FrameHeader.read(&frame_reader, std.testing.allocator);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try header.write(std.testing.allocator, &out);
        try std.testing.expectEqualSlices(u8, frame[0..frame_reader.seek], out.items);
    }
}

test "Stream.read parses a frame whose bits-per-sample is inherited from STREAMINFO" {
    // Every fixture elsewhere in this test suite (and every real-encoder
    // fixture inspected while working through #73/#85) codes bits-per-sample
    // explicitly in the frame header; no available encoder (SoX, reference
    // flac) was found to ever emit sample-size code 0 (RFC 9639 Section
    // 9.1.4's "get bits-per-sample from STREAMINFO" case), so this is a
    // hand-crafted stream instead of a real-encoder fixture.
    //
    // STREAMINFO body: 8000 Hz, 1 channel, 16 bits per sample, 192 total
    // samples.
    const stream_info_body = [_]u8{
        0x00, 0xc0, 0x00, 0xc0,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x01, 0xf4,
        0x00, 0xf0, 0x00, 0x00,
        0x00, 0xc0, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00,
    };
    // Metadata block header: last, STREAMINFO, length 34.
    const stream_info_header = [_]u8{ 0x80, 0x00, 0x00, 0x22 };

    // Frame header: fixed blocksize, 192 samples (code 1), sample rate from
    // STREAMINFO, 1 independent channel, sample size code 0 (from
    // STREAMINFO), frame number 0.
    const frame_header_body = [_]u8{ 0xff, 0xf8, 0x10, 0x00, 0x00 };
    const frame_header_crc = audio.HeaderCrc.hash(&frame_header_body);
    // One CONSTANT subframe, value 42, at the inherited 16-bit width.
    const subframe_bytes = [_]u8{ 0x00, 0x00, 0x2a };
    const frame_body = frame_header_body ++ [_]u8{frame_header_crc} ++ subframe_bytes;
    const frame_footer_crc = audio.FooterCrc.hash(&frame_body);

    const marker_bytes = [_]u8{ 'f', 'L', 'a', 'C' };
    var reader: std.Io.Reader = .fixed(&(marker_bytes ++
        stream_info_header ++ stream_info_body ++
        frame_body ++ [_]u8{
        @intCast(frame_footer_crc >> 8),
        @intCast(frame_footer_crc & 0xff),
    }));

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(?u6, null), read.frames[0].header.bits_per_sample);
    try std.testing.expectEqual(@as(i64, 42), read.frames[0].subframes[0].body.constant);
}

test "Stream.read parses a stream with an APPLICATION metadata block" {
    // No mainstream encoder was found to write an APPLICATION block (SoX and
    // the reference flac encoder have no option for it), so this is a
    // hand-crafted stream instead of a real-encoder fixture.
    // `metadata.Application.read` itself is already unit-tested with
    // hand-crafted bytes; this confirms `Stream.read` walks past a full
    // APPLICATION block end-to-end.
    //
    // Same STREAMINFO/frame bytes as "Stream.read parses a small sample FLAC
    // stream end-to-end", but with the PADDING block replaced by an
    // APPLICATION block (id "test", 3 bytes of data).
    const stream_info_body = [_]u8{
        0x10, 0x00, 0x10, 0x00,
        0x00, 0x03, 0xe8, 0x00,
        0x07, 0xd0, 0x0a, 0xc4,
        0x42, 0xf0, 0x00, 0x0f,
        0x42, 0x40, 0x00, 0x01,
        0x02, 0x03, 0x04, 0x05,
        0x06, 0x07, 0x08, 0x09,
        0x0a, 0x0b, 0x0c, 0x0d,
        0x0e, 0x0f,
    };
    // Metadata block header: not last, STREAMINFO, length 34.
    const stream_info_header = [_]u8{ 0x00, 0x00, 0x00, 0x22 };

    // Metadata block header: last, APPLICATION, length 7 (4-byte id + 3
    // bytes of data).
    const application_header = [_]u8{ 0x82, 0x00, 0x00, 0x07 };
    const application_body = [_]u8{ 't', 'e', 's', 't', 0x01, 0x02, 0x03 };

    // Frame header: fixed blocksize, 2304 samples, 44100 Hz, 2 independent
    // channels, 16 bits per sample, frame number 0.
    const frame_header_body = [_]u8{ 0xff, 0xf8, 0x49, 0x18, 0x00 };
    const frame_header_crc = audio.HeaderCrc.hash(&frame_header_body);
    // Two CONSTANT subframes (one per channel), value 0.
    const subframe_bytes = [_]u8{ 0x00, 0x00, 0x00 } ++ [_]u8{ 0x00, 0x00, 0x00 };
    const frame_body = frame_header_body ++ [_]u8{frame_header_crc} ++ subframe_bytes;
    const frame_footer_crc = audio.FooterCrc.hash(&frame_body);

    const marker_bytes = [_]u8{ 'f', 'L', 'a', 'C' };
    var reader: std.Io.Reader = .fixed(&(marker_bytes ++
        stream_info_header ++ stream_info_body ++
        application_header ++ application_body ++
        frame_body ++ [_]u8{
        @intCast(frame_footer_crc >> 8),
        @intCast(frame_footer_crc & 0xff),
    }));

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(@as(u32, 44_100), stream.stream_info.sample_rate);
    try std.testing.expectEqual(@as(usize, 1), read.frames.len);
    try std.testing.expectEqual(@as(i64, 0), read.frames[0].subframes[0].body.constant);

    try std.testing.expectEqual(@as(usize, 1), stream.applications.len);
    try std.testing.expectEqualStrings("test", &stream.applications[0].id);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x02, 0x03 }, stream.applications[0].data);
}

test "Stream.read rejects a stream whose first block is not STREAMINFO" {
    // Metadata block header: last, PADDING, length 0.
    const padding_header = [_]u8{ 0x81, 0x00, 0x00, 0x00 };
    const marker_bytes = [_]u8{ 'f', 'L', 'a', 'C' };
    var reader: std.Io.Reader = .fixed(&(marker_bytes ++ padding_header));
    try std.testing.expectError(error.MissingStreamInfo, Stream.read(&reader, std.testing.allocator));
}

test "Stream.read rejects a STREAMINFO block that does not come first" {
    const bytes = comptime "fLaC" ++ testBlock(false, .padding, 0, "") ++
        testBlock(true, .stream_info, 34, &test_stream_info_body);
    try expectReadError(error.MissingStreamInfo, bytes);
}

test "Stream.read rejects a stream with a second VORBIS_COMMENT block" {
    // RFC 9639 permits at most one VORBIS_COMMENT block; Stream.read can
    // only expose a single `vorbis_comment` field, so a second one must be
    // rejected rather than silently overwriting the first.
    const stream_info_body = [_]u8{
        0x10, 0x00, 0x10, 0x00,
        0x00, 0x03, 0xe8, 0x00,
        0x07, 0xd0, 0x0a, 0xc4,
        0x42, 0xf0, 0x00, 0x0f,
        0x42, 0x40, 0x00, 0x01,
        0x02, 0x03, 0x04, 0x05,
        0x06, 0x07, 0x08, 0x09,
        0x0a, 0x0b, 0x0c, 0x0d,
        0x0e, 0x0f,
    };
    // Metadata block header: not last, STREAMINFO, length 34.
    const stream_info_header = [_]u8{ 0x00, 0x00, 0x00, 0x22 };

    // A minimal VORBIS_COMMENT body: an empty vendor string and zero
    // comments (4-byte vendor length + 4-byte comment count, both 0).
    const vorbis_comment_body = @as([8]u8, @splat(0));
    // Metadata block headers: not last, then last, both VORBIS_COMMENT,
    // length 8.
    const vorbis_comment_header = [_]u8{ 0x04, 0x00, 0x00, 0x08 };
    const vorbis_comment_header_last = [_]u8{ 0x84, 0x00, 0x00, 0x08 };

    const marker_bytes = [_]u8{ 'f', 'L', 'a', 'C' };
    var reader: std.Io.Reader = .fixed(&(marker_bytes ++
        stream_info_header ++ stream_info_body ++
        vorbis_comment_header ++ vorbis_comment_body ++
        vorbis_comment_header_last ++ vorbis_comment_body));

    try std.testing.expectError(error.DuplicateVorbisComment, Stream.read(&reader, std.testing.allocator));
}

/// Reads `bytes` as a stream and frees it, for the allocation failure test.
fn readAndFree(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    const stream = try Stream.read(&reader, allocator);
    stream.deinit(allocator);
}

test "Stream.read frees everything when an allocation fails" {
    // Two APPLICATION, CUESHEET, and PICTURE blocks, and one of each other
    // block that allocates.
    const application = "test" ++ [_]u8{0x01};
    // One seek point: sample 0, offset 0, 1 sample.
    const seek_point = @as([17]u8, @splat(0)) ++ [_]u8{0x01};
    // Vendor "v" and the single comment "A=b", lengths in little-endian.
    const vorbis_comment = [_]u8{ 1, 0, 0, 0, 'v', 1, 0, 0, 0, 3, 0, 0, 0, 'A', '=', 'b' };
    // A front cover with a 1-byte MIME type, description, and data.
    const picture = [_]u8{ 0, 0, 0, 3, 0, 0, 0, 1, 'm', 0, 0, 0, 1, 'd' } ++
        @as([16]u8, @splat(0)) ++ [_]u8{ 0, 0, 0, 1, 0xff };
    const bytes = comptime test_stream_start ++
        testBlock(false, .application, application.len, application) ++
        testBlock(false, .application, application.len, application) ++
        testBlock(false, .seek_table, seek_point.len, &seek_point) ++
        testBlock(false, .vorbis_comment, vorbis_comment.len, &vorbis_comment) ++
        testLeadOutCueSheetBlock(false, 0) ++
        testLeadOutCueSheetBlock(false, 0) ++
        testBlock(false, .picture, picture.len, &picture) ++
        testBlock(true, .picture, picture.len, &picture);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, readAndFree, .{@as([]const u8, bytes)});
}

test "writeMarker emits a marker that readMarker accepts" {
    var buffer: [4]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeMarker(&writer);
    try std.testing.expectEqualSlices(u8, "fLaC", &buffer);

    var reader: std.Io.Reader = .fixed(&buffer);
    try readMarker(&reader);
}

test "Stream.read stops before the first frame" {
    const bytes = @embedFile("testdata/multiframe.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);

    // The frame sync code (RFC 9639 Section 9.1) comes next.
    try std.testing.expectEqual(@as(u8, 0xff), try reader.peekByte());
}

test "Stream.read rejects a reader whose buffer is under 16 bytes" {
    const bytes = @embedFile("testdata/tiny.flac");
    var buffer: [min_reader_buffer_len - 1]u8 = undefined;
    for (0..min_reader_buffer_len) |len| {
        var source: std.Io.Reader = .fixed(bytes);
        var limited = source.limited(.unlimited, buffer[0..len]);
        try std.testing.expectError(error.ReaderBufferTooSmall, Stream.read(&limited.interface, std.testing.allocator));
        try std.testing.expectEqual(@as(usize, 0), source.seek);
    }
}

test "Stream.read and Stream.nextFrame work with a 16-byte reader buffer" {
    const bytes = @embedFile("testdata/multiframe.flac");
    var source: std.Io.Reader = .fixed(bytes);
    var buffer: [min_reader_buffer_len]u8 = undefined;
    var limited = source.limited(.unlimited, &buffer);

    const stream = try Stream.read(&limited.interface, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &limited.interface);
    defer read.deinit();

    try std.testing.expect(read.frames.len > 0);
}

test "Stream.read does not require a minimum length of a fixed reader" {
    try expectReadError(error.EndOfStream, "");
    try expectReadError(error.EndOfStream, "fLaC");
    try expectReadError(error.InvalidMarker, "RIFF");
}

test "Stream.nextFrame keeps returning null at the end of the stream" {
    const bytes = @embedFile("testdata/tiny.flac");
    var reader: std.Io.Reader = .fixed(bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);
    const read = try readTestFrames(stream, &reader);
    defer read.deinit();

    try std.testing.expectEqual(null, try stream.nextFrame(&reader, std.testing.allocator));
    try std.testing.expectEqual(null, try stream.nextFrame(&reader, std.testing.allocator));
}

test "Stream.nextFrame rejects a truncated frame" {
    const bytes = @embedFile("testdata/tiny.flac");
    var reader: std.Io.Reader = .fixed(bytes[0 .. bytes.len - 1]);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);

    try std.testing.expectError(error.EndOfStream, stream.nextFrame(&reader, std.testing.allocator));
}

test "Stream.nextFrame rejects a frame whose CRC-16 does not match" {
    var bytes = @embedFile("testdata/tiny.flac").*;
    bytes[bytes.len - 1] ^= 1;
    var reader: std.Io.Reader = .fixed(&bytes);

    const stream = try Stream.read(&reader, std.testing.allocator);
    defer stream.deinit(std.testing.allocator);

    try std.testing.expectError(error.CrcMismatch, stream.nextFrame(&reader, std.testing.allocator));
}

/// Expects `read` to reject a reader whose buffer is empty or one byte under
/// `len` without reading from it, and to succeed on `input` with a buffer of
/// `len` bytes, for tests only.
fn expectMinBufferLen(
    comptime len: usize,
    input: []const u8,
    comptime read: fn (*std.Io.Reader) anyerror!void,
) !void {
    var buffer: [len]u8 = undefined;
    for ([_]usize{ 0, len - 1 }) |short| {
        var source: std.Io.Reader = .fixed(input);
        var limited = source.limited(.unlimited, buffer[0..short]);
        try std.testing.expectError(error.ReaderBufferTooSmall, read(&limited.interface));
        try std.testing.expectEqual(@as(usize, 0), source.seek);
    }
    var source: std.Io.Reader = .fixed(input);
    var limited = source.limited(.unlimited, &buffer);
    try read(&limited.interface);
}

/// Each public `read` function, with its result freed, for tests only.
const TestReads = struct {
    const allocator = std.testing.allocator;

    fn marker(reader: *std.Io.Reader) anyerror!void {
        try readMarker(reader);
    }
    fn header(reader: *std.Io.Reader) anyerror!void {
        _ = try metadata.Header.read(reader);
    }
    fn streamInfo(reader: *std.Io.Reader) anyerror!void {
        _ = try metadata.StreamInfo.read(reader);
    }
    fn application(reader: *std.Io.Reader) anyerror!void {
        const value = try metadata.Application.read(reader, allocator, 5);
        value.deinit(allocator);
    }
    fn seekPoint(reader: *std.Io.Reader) anyerror!void {
        _ = try metadata.SeekPoint.read(reader);
    }
    fn seekTable(reader: *std.Io.Reader) anyerror!void {
        const value = try metadata.SeekTable.read(reader, allocator, metadata.SeekTable.point_size);
        value.deinit(allocator);
    }
    fn vorbisComment(reader: *std.Io.Reader) anyerror!void {
        const value = try metadata.VorbisComment.read(reader, allocator);
        value.deinit(allocator);
    }
    fn cueSheetIndex(reader: *std.Io.Reader) anyerror!void {
        _ = try metadata.CueSheetIndex.read(reader);
    }
    fn cueSheetTrack(reader: *std.Io.Reader) anyerror!void {
        const value = try metadata.CueSheetTrack.read(reader, allocator);
        value.deinit(allocator);
    }
    fn cueSheet(reader: *std.Io.Reader) anyerror!void {
        const value = try metadata.CueSheet.read(reader, allocator);
        value.deinit(allocator);
    }
    fn picture(reader: *std.Io.Reader) anyerror!void {
        const value = try metadata.Picture.read(reader, allocator);
        value.deinit(allocator);
    }
    fn frameHeader(reader: *std.Io.Reader) anyerror!void {
        _ = try audio.FrameHeader.read(reader, allocator);
    }
    fn frame(reader: *std.Io.Reader) anyerror!void {
        const value = try audio.Frame.read(reader, allocator, 16);
        value.deinit(allocator);
    }
    fn nextFrame(reader: *std.Io.Reader) anyerror!void {
        var info: std.Io.Reader = .fixed(&test_stream_info_body);
        const stream: Stream = .{ .stream_info = try metadata.StreamInfo.read(&info) };
        const value = (try stream.nextFrame(reader, allocator)).?;
        value.deinit(allocator);
    }
};

test "readMarker and the metadata read functions reject a reader whose buffer is too small" {
    try expectMinBufferLen(4, "fLaC", TestReads.marker);
    try expectMinBufferLen(3, &[_]u8{ 0x00, 0x00, 0x00, 0x22 }, TestReads.header);
    try expectMinBufferLen(16, &test_stream_info_body, TestReads.streamInfo);
    try expectMinBufferLen(4, "abcd\x01", TestReads.application);
    const seek_point: [18]u8 = @splat(0);
    try expectMinBufferLen(8, &seek_point, TestReads.seekPoint);
    try expectMinBufferLen(8, &seek_point, TestReads.seekTable);
    try expectMinBufferLen(4, "\x04\x00\x00\x00test\x00\x00\x00\x00", TestReads.vorbisComment);

    const index = @as([8]u8, @splat(0)) ++ [_]u8{ 1, 0, 0, 0 };
    try expectMinBufferLen(8, &index, TestReads.cueSheetIndex);
    // Offset, number, ISRC, flags, reserved bytes, and one index point.
    const track = @as([8]u8, @splat(0)) ++ [_]u8{1} ++ @as([26]u8, @splat(0)) ++ [_]u8{1} ++ index;
    try expectMinBufferLen(12, &track, TestReads.cueSheetTrack);
    // A cuesheet that is not CD-DA, with its lead-out track (number 255) only.
    const cue_sheet = @as([395]u8, @splat(0)) ++ [_]u8{1} ++ @as([8]u8, @splat(0)) ++
        [_]u8{255} ++ @as([27]u8, @splat(0));
    try expectMinBufferLen(128, &cue_sheet, TestReads.cueSheet);
    // Picture type, two empty strings, four zero fields, and no data.
    const picture: [32]u8 = @splat(0);
    try expectMinBufferLen(4, &picture, TestReads.picture);
}

test "the frame read functions reject a reader whose buffer is too small" {
    // 2304 samples, 44100 Hz, 2 channels, 16 bits per sample, frame number 0.
    const header_bytes = [_]u8{ 0xff, 0xf8, 0x49, 0x18, 0x00 };
    const header = header_bytes ++ [_]u8{audio.HeaderCrc.hash(&header_bytes)};
    // Two CONSTANT subframes of value 0.
    const body = header ++ @as([6]u8, @splat(0));
    const crc = audio.FooterCrc.hash(&body);
    const frame = body ++ [_]u8{ @intCast(crc >> 8), @intCast(crc & 0xff) };

    try expectMinBufferLen(1, &header, TestReads.frameHeader);
    try expectMinBufferLen(2, &frame, TestReads.frame);
    try expectMinBufferLen(2, &frame, TestReads.nextFrame);
}

/// Turns `read` into a function of a `std.Io.Reader`, for `expectMinBufferLen`,
/// for tests only.
fn bitRead(comptime read: fn (*audio.BitReader) anyerror!void) fn (*std.Io.Reader) anyerror!void {
    return struct {
        fn call(reader: *std.Io.Reader) anyerror!void {
            var source: audio.RecordingByteSource = .{ .reader = reader, .allocator = std.testing.allocator };
            defer source.deinit();
            var bits: audio.BitReader = .{ .source = &source };
            try read(&bits);
        }
    }.call;
}

/// Each public `read` function that takes an `audio.BitReader`, with its result
/// freed, for tests only.
const TestBitReads = struct {
    const allocator = std.testing.allocator;

    fn readBit(bits: *audio.BitReader) anyerror!void {
        _ = try bits.readBit();
    }
    fn readBits(bits: *audio.BitReader) anyerror!void {
        _ = try bits.readBits(16);
    }
    fn readSignedBits(bits: *audio.BitReader) anyerror!void {
        _ = try bits.readSignedBits(8);
    }
    fn readUnary(bits: *audio.BitReader) anyerror!void {
        _ = try bits.readUnary();
    }
    fn subframeHeader(bits: *audio.BitReader) anyerror!void {
        _ = try audio.SubframeHeader.read(bits);
    }
    fn residual(bits: *audio.BitReader) anyerror!void {
        const value = try audio.Residual.read(bits, allocator, 16, 0, 16);
        value.deinit(allocator);
    }
    fn constantBody(bits: *audio.BitReader) anyerror!void {
        const value = try audio.SubframeBody.read(bits, allocator, .constant, 16, 16);
        value.deinit(allocator);
    }
    fn verbatimBody(bits: *audio.BitReader) anyerror!void {
        const value = try audio.SubframeBody.read(bits, allocator, .verbatim, 8, 16);
        value.deinit(allocator);
    }
    fn subframe(bits: *audio.BitReader) anyerror!void {
        const value = try audio.Subframe.read(bits, allocator, 16, 16);
        value.deinit(allocator);
    }
};

test "the bit-level read functions reject a reader that has no buffer" {
    try expectMinBufferLen(1, "\x80", bitRead(TestBitReads.readBit));
    try expectMinBufferLen(1, "\xab\xcd", bitRead(TestBitReads.readBits));
    try expectMinBufferLen(1, "\xff", bitRead(TestBitReads.readSignedBits));
    try expectMinBufferLen(1, "\x00\x01", bitRead(TestBitReads.readUnary));
    try expectMinBufferLen(1, "\x00", bitRead(TestBitReads.subframeHeader));
    // Coding method 0, partition order 0, parameter 0, and 16 values of 0.
    try expectMinBufferLen(1, "\x00\x3f\xff\xc0", bitRead(TestBitReads.residual));
    try expectMinBufferLen(1, "\x00\x00", bitRead(TestBitReads.constantBody));
    const samples: [16]u8 = @splat(0);
    try expectMinBufferLen(1, &samples, bitRead(TestBitReads.verbatimBody));
    // A CONSTANT subframe of value 0.
    try expectMinBufferLen(1, "\x00\x00\x00", bitRead(TestBitReads.subframe));
}

test "RecordingByteSource reading rejects a reader that has no buffer" {
    const Reads = struct {
        fn takeByte(reader: *std.Io.Reader) anyerror!void {
            var source: audio.RecordingByteSource = .{ .reader = reader, .allocator = std.testing.allocator };
            defer source.deinit();
            _ = try source.takeByte();
        }
        fn readRecorded(reader: *std.Io.Reader) anyerror!void {
            var source: audio.RecordingByteSource = .{ .reader = reader, .allocator = std.testing.allocator };
            defer source.deinit();
            _ = try audio.FrameHeader.readRecorded(&source);
        }
    };
    const header_bytes = [_]u8{ 0xff, 0xf8, 0x49, 0x18, 0x00 };
    const header = header_bytes ++ [_]u8{audio.HeaderCrc.hash(&header_bytes)};

    try expectMinBufferLen(1, "x", Reads.takeByte);
    try expectMinBufferLen(1, &header, Reads.readRecorded);
}

test "readMarker needs a 10-byte reader buffer to skip an ID3v2 tag" {
    const bytes = "ID3" ++ [_]u8{ 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 } ++ "fLaC";
    var buffer: [id3v2_header_len]u8 = undefined;
    for (constants.marker.len..id3v2_header_len) |len| {
        var source: std.Io.Reader = .fixed(bytes);
        var limited = source.limited(.unlimited, buffer[0..len]);
        try std.testing.expectError(error.ReaderBufferTooSmall, readMarker(&limited.interface));
        // The tag is still there.
        try std.testing.expectEqualStrings("ID3", try limited.interface.peek(3));
    }
    var source: std.Io.Reader = .fixed(bytes);
    var limited = source.limited(.unlimited, &buffer);
    try readMarker(&limited.interface);
}

test "Padding.skip works with a reader that has no buffer" {
    const bytes: [600]u8 = @splat(0);
    var source: std.Io.Reader = .fixed(&bytes);
    var limited = source.limited(.unlimited, &.{});
    try metadata.Padding.skip(&limited.interface, bytes.len);
    try std.testing.expectEqual(bytes.len, source.seek);
}
