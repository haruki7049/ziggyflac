const std = @import("std");
const reader_buffer = @import("./reader_buffer.zig");
const block_field = @import("./block_field.zig");

/// The metadata block type, stored in the low 7 bits of a metadata block
/// header's first byte (RFC 9639 Section 8.1).
pub const BlockHeader = enum(u7) {
    /// STREAMINFO (type 0): properties of the whole stream (Section 8.2).
    stream_info,
    /// PADDING (type 1): unused space (Section 8.3).
    padding,
    /// APPLICATION (type 2): data for third-party applications (Section 8.4).
    application,
    /// SEEKTABLE (type 3): seek points (Section 8.5).
    seek_table,
    /// VORBIS_COMMENT (type 4): UTF-8 tags (Section 8.6).
    vorbis_comment,
    /// CUESHEET (type 5): track and index points (Section 8.7).
    cue_sheet,
    /// PICTURE (type 6): an image (Section 8.8). Types 7-126 are reserved and
    /// type 127 is forbidden (Table 2), so neither has a value here.
    picture,
};

/// A metadata block header (RFC 9639 Section 8.1): a 1-byte last-block flag
/// and block type, followed by a 24-bit big-endian block length in bytes
/// (not including the header itself).
pub const Header = struct {
    /// Whether this is the last metadata block before the first audio frame.
    is_last: bool,
    /// The type of the block this header describes.
    block_type: BlockHeader,
    /// Length in bytes of the block body that follows, not including this header.
    length: u24,

    /// Errors returned by `read`.
    pub const ReadError = std.Io.Reader.Error || error{
        /// The block type in the header is not one of the values defined by
        /// `BlockHeader`: a reserved type (7-126) or the forbidden type 127
        /// (RFC 9639 Section 8.1, Table 2).
        InvalidBlockType,
        /// The buffer of the reader is too small (see `read`).
        ReaderBufferTooSmall,
    };

    /// Reads a metadata block header from `reader`.
    ///
    /// The buffer of `reader` must hold at least 3 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader) ReadError!Header {
        try reader_buffer.check(reader, 3);
        const first_byte = try reader.takeByte();
        const is_last = (first_byte & 0x80) != 0;
        const type_bits: u7 = @intCast(first_byte & 0x7f);
        const block_type = std.enums.fromInt(BlockHeader, type_bits) orelse return error.InvalidBlockType;
        const length = try reader.takeVarInt(u24, .big, 3);

        return .{
            .is_last = is_last,
            .block_type = block_type,
            .length = length,
        };
    }

    /// Writes this metadata block header (RFC 9639 Section 8.1) to `writer`:
    /// the last-block flag and block type in one byte, then the 24-bit
    /// big-endian body length.
    pub fn write(self: Header, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const flag: u8 = if (self.is_last) 0x80 else 0;
        try writer.writeByte(flag | @backingInt(self.block_type));
        try writer.writeInt(u24, self.length, .big);
    }
};

/// The STREAMINFO metadata block (RFC 9639 Section 8.2): fixed-size stream
/// properties that must be present as the first metadata block in a FLAC
/// stream.
pub const StreamInfo = struct {
    /// Minimum block size (in samples) used in the stream.
    min_block_size: u16,
    /// Maximum block size (in samples) used in the stream.
    max_block_size: u16,
    /// Minimum frame size (in bytes) used in the stream, or 0 if unknown.
    min_frame_size: u24,
    /// Maximum frame size (in bytes) used in the stream, or 0 if unknown.
    max_frame_size: u24,
    /// Sample rate in Hz.
    sample_rate: u20,
    /// Number of audio channels (decoded from the spec's zero-based field).
    channels: u4,
    /// Bits per sample (decoded from the spec's zero-based field).
    bits_per_sample: u6,
    /// Total number of interchannel samples in the stream, or 0 if unknown.
    total_samples: u36,
    /// MD5 signature of the unencoded audio data.
    md5_signature: [16]u8,

    /// Errors returned by `read`.
    pub const ReadError = std.Io.Reader.Error || error{
        /// The minimum or maximum block size is below 16, or the minimum is
        /// greater than the maximum (RFC 9639 Section 8.2).
        InvalidBlockSize,
        /// The bits per sample are below 4 (RFC 9639 Section 8.2).
        InvalidBitsPerSample,
        /// The buffer of the reader is too small (see `read`).
        ReaderBufferTooSmall,
    };

    /// Reads a STREAMINFO block body from `reader`. The 34-byte body is
    /// assumed to immediately follow a `Header` with `block_type == .stream_info`.
    ///
    /// A block size or bit depth that RFC 9639 Section 8.2 does not allow is an
    /// error. A sample rate of 0 is accepted, because the same section permits
    /// it for data that is not audio.
    ///
    /// The buffer of `reader` must hold at least 16 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader) ReadError!StreamInfo {
        try reader_buffer.check(reader, 16);
        const min_block_size = try reader.takeInt(u16, .big);
        const max_block_size = try reader.takeInt(u16, .big);
        const min_frame_size = try reader.takeInt(u24, .big);
        const max_frame_size = try reader.takeInt(u24, .big);

        // Sample rate (20 bits), channels - 1 (3 bits), bits per sample - 1
        // (5 bits), and total samples (36 bits) are packed into 64 bits with
        // no byte alignment between fields.
        const packed_bits = try reader.takeInt(u64, .big);
        const sample_rate: u20 = @truncate(packed_bits >> 44);
        const channels_minus_one: u3 = @truncate(packed_bits >> 41);
        const bits_per_sample_minus_one: u5 = @truncate(packed_bits >> 36);
        const total_samples: u36 = @truncate(packed_bits);

        const md5_signature = (try reader.takeArray(16)).*;

        // Both block sizes are at most 65535 by their width, so these two
        // checks keep both in the 16-65535 range.
        if (min_block_size < 16 or min_block_size > max_block_size) return error.InvalidBlockSize;
        if (bits_per_sample_minus_one < 3) return error.InvalidBitsPerSample;

        return .{
            .min_block_size = min_block_size,
            .max_block_size = max_block_size,
            .min_frame_size = min_frame_size,
            .max_frame_size = max_frame_size,
            .sample_rate = sample_rate,
            .channels = @as(u4, channels_minus_one) + 1,
            .bits_per_sample = @as(u6, bits_per_sample_minus_one) + 1,
            .total_samples = total_samples,
            .md5_signature = md5_signature,
        };
    }

    /// The size in bytes of a STREAMINFO block body (RFC 9639 Section 8.2).
    pub const body_length: u24 = 34;

    /// Errors returned by `write`.
    pub const WriteError = std.Io.Writer.Error || error{
        /// `channels` is not in the 1-8 range FLAC supports (RFC 9639 Section 8.2).
        InvalidChannelCount,
        /// `bits_per_sample` is not in the 4-32 range FLAC supports (RFC 9639 Section 8.2).
        InvalidBitsPerSample,
    };

    /// Writes the 34-byte STREAMINFO block body (RFC 9639 Section 8.2) to
    /// `writer`, the inverse of `read`. The caller writes the preceding
    /// `Header` itself. Unknown values (0 for the frame sizes and total
    /// samples, all zeros for the MD5 signature) are written as given.
    pub fn write(self: StreamInfo, writer: *std.Io.Writer) WriteError!void {
        if (self.channels < 1 or self.channels > 8) return error.InvalidChannelCount;
        if (self.bits_per_sample < 4 or self.bits_per_sample > 32) return error.InvalidBitsPerSample;

        try writer.writeInt(u16, self.min_block_size, .big);
        try writer.writeInt(u16, self.max_block_size, .big);
        try writer.writeInt(u24, self.min_frame_size, .big);
        try writer.writeInt(u24, self.max_frame_size, .big);

        // Sample rate (20 bits), channels - 1 (3 bits), bits per sample - 1
        // (5 bits), and total samples (36 bits) share 64 bits with no byte
        // alignment between fields.
        const packed_bits: u64 = (@as(u64, self.sample_rate) << 44) |
            (@as(u64, self.channels - 1) << 41) |
            (@as(u64, self.bits_per_sample - 1) << 36) |
            @as(u64, self.total_samples);
        try writer.writeInt(u64, packed_bits, .big);

        try writer.writeAll(&self.md5_signature);
    }
};

/// The PADDING metadata block (RFC 9639 Section 8.3): `length` bytes of
/// unused space, every bit of which is zero.
pub const Padding = struct {
    /// Errors returned by `skip`.
    pub const ReadError = std.Io.Reader.Error || error{
        /// A byte of the block body is not zero.
        InvalidPadding,
    };

    /// Reads a PADDING block body of `length` bytes from `reader`, checks that
    /// every byte is zero, and drops it. The buffer of `reader` may be of any
    /// size.
    pub fn skip(reader: *std.Io.Reader, length: u24) ReadError!void {
        var buffer: [512]u8 = undefined;
        var remaining: usize = length;
        while (remaining > 0) {
            const chunk = buffer[0..@min(remaining, buffer.len)];
            try reader.readSliceAll(chunk);
            if (!std.mem.allEqual(u8, chunk, 0)) return error.InvalidPadding;
            remaining -= chunk.len;
        }
    }
};

/// The APPLICATION metadata block (RFC 9639 Section 8.4): a 4-byte
/// registered application ID followed by application-defined data.
pub const Application = struct {
    /// The registered application ID (RFC 9639 Section 8.4).
    id: [4]u8,
    /// Application-defined data, owned by this `Application` and freed by `deinit`.
    data: []u8,

    /// Errors returned by `read`.
    pub const ReadError = std.Io.Reader.ReadAllocError || error{
        /// The block is too short to hold the 4-byte application ID.
        InvalidBlockLength,
        /// The buffer of the reader is too small (see `read`).
        ReaderBufferTooSmall,
    };

    /// Reads an APPLICATION block body of `length` bytes from `reader`.
    /// The returned value owns `data` and must be freed with `deinit`.
    ///
    /// `data` grows as its bytes arrive, so a `length` that the input does not
    /// back up allocates little (RFC 9639 Section 11).
    ///
    /// The buffer of `reader` must hold at least 4 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator, length: u24) ReadError!Application {
        if (length < 4) return error.InvalidBlockLength;
        try reader_buffer.check(reader, 4);
        const id = (try reader.takeArray(4)).*;
        const data = try block_field.readAlloc(reader, allocator, length - 4);
        return .{ .id = id, .data = data };
    }

    /// Frees `data`. `allocator` must be the one passed to `read`.
    pub fn deinit(self: Application, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

/// A single entry of a SEEKTABLE metadata block (RFC 9639 Section 8.5).
pub const SeekPoint = struct {
    /// Sample number of the first sample in the target frame, or all-ones
    /// (`std.math.maxInt(u64)`) for a placeholder point.
    sample_number: u64,
    /// Offset in bytes from the first byte of the first frame to the target frame.
    stream_offset: u64,
    /// Number of samples in the target frame.
    frame_samples: u16,

    /// Errors returned by `read`.
    pub const ReadError = std.Io.Reader.Error || error{
        /// The buffer of the reader is too small (see `read`).
        ReaderBufferTooSmall,
    };

    /// Reads one 18-byte seek point (RFC 9639 Section 8.5.1) from `reader`.
    ///
    /// The buffer of `reader` must hold at least 8 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader) ReadError!SeekPoint {
        try reader_buffer.check(reader, 8);
        return .{
            .sample_number = try reader.takeInt(u64, .big),
            .stream_offset = try reader.takeInt(u64, .big),
            .frame_samples = try reader.takeInt(u16, .big),
        };
    }
};

/// The SEEKTABLE metadata block (RFC 9639 Section 8.5): a table of seek points.
///
/// `read` checks the order of the sample numbers only. The offsets and frame
/// sample counts are not checked against the audio frames.
pub const SeekTable = struct {
    /// Seek points, owned by this `SeekTable` and freed by `deinit`.
    points: []SeekPoint,

    /// Size in bytes of a single seek point.
    pub const point_size: u24 = 18;

    /// Errors returned by `read`.
    pub const ReadError = SeekPoint.ReadError || std.mem.Allocator.Error || error{
        /// `length` is not a whole number of seek points.
        InvalidBlockLength,
        /// The sample numbers are not in ascending order, one of them is
        /// repeated, or a placeholder point is followed by another kind of
        /// point (RFC 9639 Section 8.5.1).
        InvalidSeekPointOrder,
    };

    /// Reads a SEEKTABLE block body of `length` bytes from `reader`.
    /// The returned value owns `points` and must be freed with `deinit`.
    ///
    /// `points` grows as the points are read, so a `length` that the input does
    /// not back up allocates little (RFC 9639 Section 11).
    ///
    /// The buffer of `reader` must be large enough for `SeekPoint.read`, unless
    /// `length` is 0.
    pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator, length: u24) ReadError!SeekTable {
        if (length % point_size != 0) return error.InvalidBlockLength;
        const count = length / point_size;
        var points: std.ArrayList(SeekPoint) = .empty;
        errdefer points.deinit(allocator);
        // Placeholder points have the largest sample number, so requiring every
        // other point to be above the one before it also keeps all of the
        // placeholders at the end of the table.
        const placeholder = std.math.maxInt(u64);
        var previous: ?u64 = null;
        for (0..count) |_| {
            const point = try SeekPoint.read(reader);
            if (previous) |sample_number| {
                if (point.sample_number != placeholder and point.sample_number <= sample_number)
                    return error.InvalidSeekPointOrder;
            }
            previous = point.sample_number;
            try points.append(allocator, point);
        }
        return .{ .points = try points.toOwnedSlice(allocator) };
    }

    /// Frees `points`. `allocator` must be the one passed to `read`.
    pub fn deinit(self: SeekTable, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
    }
};

/// The VORBIS_COMMENT metadata block (RFC 9639 Section 8.6): a vendor string
/// and a list of `NAME=VALUE` comment fields, all UTF-8. `read` checks the field
/// names only, not that the strings are valid UTF-8.
pub const VorbisComment = struct {
    /// Vendor string, owned by this `VorbisComment` and freed by `deinit`.
    vendor: []u8,
    /// `NAME=VALUE` comment strings, owned by this `VorbisComment` and freed by `deinit`.
    comments: [][]u8,

    /// Errors returned by `read`.
    pub const ReadError = std.Io.Reader.ReadAllocError || error{
        /// The lengths and the field count in the block add up to more than
        /// the block can hold (RFC 9639 Section 8.6).
        InvalidBlockLength,
        /// A field name has a byte outside 0x20-0x7E (RFC 9639 Section 8.6).
        InvalidCommentFieldName,
        /// The buffer of the reader is too small (see `read`).
        ReaderBufferTooSmall,
    };

    /// Reads a VORBIS_COMMENT block body from `reader` (RFC 9639 Section 8.6).
    /// Unlike every other part of the FLAC container, all integers in this
    /// block are little-endian. The returned value owns `vendor` and
    /// `comments` and must be freed with `deinit`.
    ///
    /// The lengths and the field count are checked against the size of the
    /// block before any memory is allocated for them (RFC 9639 Section 11).
    /// That size is what is left of the limit if `reader` is a
    /// `std.Io.Reader.Limited`, as the one `Stream.read` passes is, and the
    /// largest length a block header can declare otherwise. Each string grows
    /// as its bytes arrive, so a length that the input does not back up
    /// allocates little.
    ///
    /// The name of a field is everything before its first `=`, or the whole
    /// field if it has none.
    ///
    /// The buffer of `reader` must hold at least 4 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator) ReadError!VorbisComment {
        try reader_buffer.check(reader, 4);
        // Bytes of the block body that are not accounted for yet.
        var remaining: u32 = block_field.bytesLeft(reader, std.math.maxInt(u24));

        const vendor = try readString(reader, allocator, &remaining);
        errdefer allocator.free(vendor);

        const comment_count = try reader.takeInt(u32, .little);
        remaining = std.math.sub(u32, remaining, 4) catch return error.InvalidBlockLength;
        // Every field takes at least the 4 bytes of its length.
        if (comment_count > remaining / 4) return error.InvalidBlockLength;

        // The list grows with the fields actually read, so a count that the
        // data does not back up allocates nothing for the missing fields.
        var comments: std.ArrayList([]u8) = .empty;
        errdefer {
            for (comments.items) |comment| allocator.free(comment);
            comments.deinit(allocator);
        }
        for (0..comment_count) |_| {
            const comment = try readString(reader, allocator, &remaining);
            errdefer allocator.free(comment);
            try checkFieldName(comment);
            try comments.append(allocator, comment);
        }

        return .{ .vendor = vendor, .comments = try comments.toOwnedSlice(allocator) };
    }

    /// Checks that the name of `field` only has the characters U+0020 through
    /// U+007E (RFC 9639 Section 8.6). The name ends before the first `=`, so it
    /// cannot contain one.
    fn checkFieldName(field: []const u8) error{InvalidCommentFieldName}!void {
        for (field) |byte| {
            if (byte == '=') return;
            if (byte < 0x20 or byte > 0x7e) return error.InvalidCommentFieldName;
        }
    }

    /// Reads a 32-bit little-endian length and the string that follows it, and
    /// takes both off `remaining`. The caller owns the returned string.
    fn readString(reader: *std.Io.Reader, allocator: std.mem.Allocator, remaining: *u32) ReadError![]u8 {
        const length = try reader.takeInt(u32, .little);
        const left = std.math.sub(u32, remaining.*, 4) catch return error.InvalidBlockLength;
        if (length > left) return error.InvalidBlockLength;
        remaining.* = left - length;
        return block_field.readAlloc(reader, allocator, length);
    }

    /// Frees `vendor` and `comments`. `allocator` must be the one passed to `read`.
    pub fn deinit(self: VorbisComment, allocator: std.mem.Allocator) void {
        allocator.free(self.vendor);
        for (self.comments) |comment| allocator.free(comment);
        allocator.free(self.comments);
    }
};

/// Reads `count` reserved bytes of a CUESHEET, which must all be zero (RFC 9639
/// Section 8.7).
fn readReservedBytes(reader: *std.Io.Reader, count: usize) (std.Io.Reader.Error || error{InvalidCueSheet})!void {
    for (0..count) |_| {
        if (try reader.takeByte() != 0) return error.InvalidCueSheet;
    }
}

/// A single index point of a CUESHEET track (RFC 9639 Section 8.7).
pub const CueSheetIndex = struct {
    /// Offset in samples, relative to the track offset, of the index point.
    offset: u64,
    /// The track index point number.
    number: u8,

    /// Errors returned by `read`.
    pub const ReadError = std.Io.Reader.Error || error{
        /// A reserved bit is not zero (RFC 9639 Section 8.7.1.1).
        InvalidCueSheet,
        /// The buffer of the reader is too small (see `read`).
        ReaderBufferTooSmall,
    };

    /// Reads one index point (RFC 9639 Section 8.7.1.1) from `reader`.
    ///
    /// The buffer of `reader` must hold at least 8 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader) ReadError!CueSheetIndex {
        try reader_buffer.check(reader, 8);
        const offset = try reader.takeInt(u64, .big);
        const number = try reader.takeByte();
        try readReservedBytes(reader, 3);
        return .{ .offset = offset, .number = number };
    }
};

/// A single track of a CUESHEET metadata block (RFC 9639 Section 8.7).
pub const CueSheetTrack = struct {
    /// Track offset of the first index point in samples, relative to the
    /// beginning of the FLAC audio stream.
    offset: u64,
    /// Track number (RFC 9639 Section 8.7.1).
    number: u8,
    /// Track ISRC (International Standard Recording Code), 12 ASCII characters,
    /// or 12 zero bytes if the track has none.
    isrc: [12]u8,
    /// Whether this is an audio track (track type bit 0) rather than a
    /// non-audio one (track type bit 1).
    is_audio: bool,
    /// Whether the pre-emphasis flag is set.
    pre_emphasis: bool,
    /// Index points, owned by this `CueSheetTrack` and freed by `deinit`.
    indices: []CueSheetIndex,

    /// Errors returned by `read`.
    pub const ReadError = CueSheetIndex.ReadError || std.mem.Allocator.Error;

    /// Reads one track (RFC 9639 Section 8.7.1), with its index points, from
    /// `reader`. The returned value owns `indices` and must be freed with `deinit`.
    ///
    /// A reserved bit that is not zero is an error. The other rules for a track
    /// depend on its place in the CUESHEET, so `CueSheet.read` checks them.
    ///
    /// The buffer of `reader` must hold at least 12 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator) ReadError!CueSheetTrack {
        try reader_buffer.check(reader, 12);
        const offset = try reader.takeInt(u64, .big);
        const number = try reader.takeByte();
        const isrc = (try reader.takeArray(12)).*;
        const flags = try reader.takeByte();
        if (flags & 0x3f != 0) return error.InvalidCueSheet; // reserved
        try readReservedBytes(reader, 13);
        const index_count = try reader.takeByte();

        const indices = try allocator.alloc(CueSheetIndex, index_count);
        errdefer allocator.free(indices);
        for (indices) |*index| index.* = try CueSheetIndex.read(reader);

        return .{
            .offset = offset,
            .number = number,
            .isrc = isrc,
            .is_audio = (flags & 0x80) == 0,
            .pre_emphasis = (flags & 0x40) != 0,
            .indices = indices,
        };
    }

    /// Frees `indices`. `allocator` must be the one passed to `read`.
    pub fn deinit(self: CueSheetTrack, allocator: std.mem.Allocator) void {
        allocator.free(self.indices);
    }
};

/// The CUESHEET metadata block (RFC 9639 Section 8.7): cue sheet data akin to
/// a CD-DA table of contents.
pub const CueSheet = struct {
    /// Media catalog number in ASCII, right-padded with zero bytes.
    media_catalog_number: [128]u8,
    /// Number of lead-in samples. Meaningful only for CD-DA cuesheets.
    lead_in_samples: u64,
    /// Whether the cuesheet corresponds to a CD-DA.
    is_cd: bool,
    /// Tracks, owned by this `CueSheet` and freed by `deinit`.
    tracks: []CueSheetTrack,

    /// Errors returned by `read`.
    pub const ReadError = CueSheetTrack.ReadError || error{
        /// The CUESHEET breaks a rule of RFC 9639 Section 8.7.
        InvalidCueSheet,
    };

    /// Reads a CUESHEET block body from `reader`.
    /// The returned value owns `tracks` (and each track's index points) and
    /// must be freed with `deinit`.
    ///
    /// The requirements of RFC 9639 Section 8.7 on the tracks, the index
    /// points, and the reserved bits are checked, those for CD-DA only if the
    /// CD-DA flag is set. The media catalog number, the ISRCs, and the number of
    /// lead-in samples are not checked.
    ///
    /// The buffer of `reader` must hold at least 128 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator) ReadError!CueSheet {
        try reader_buffer.check(reader, 128);
        const media_catalog_number = (try reader.takeArray(128)).*;
        const lead_in_samples = try reader.takeInt(u64, .big);
        const flags = try reader.takeByte();
        if (flags & 0x7f != 0) return error.InvalidCueSheet; // reserved
        try readReservedBytes(reader, 258);
        const track_count = try reader.takeByte();

        const tracks = try allocator.alloc(CueSheetTrack, track_count);
        var filled: usize = 0;
        errdefer {
            for (tracks[0..filled]) |track| track.deinit(allocator);
            allocator.free(tracks);
        }
        while (filled < track_count) : (filled += 1) {
            tracks[filled] = try CueSheetTrack.read(reader, allocator);
        }
        try checkTracks(tracks, (flags & 0x80) != 0);

        return .{
            .media_catalog_number = media_catalog_number,
            .lead_in_samples = lead_in_samples,
            .is_cd = (flags & 0x80) != 0,
            .tracks = tracks,
        };
    }

    /// Checks the rules for the tracks of a CUESHEET (RFC 9639 Sections 8.7,
    /// 8.7.1, and 8.7.1.1). The limit of 100 tracks for CD-DA needs no check of
    /// its own, since only 100 track numbers are valid and they must be unique.
    fn checkTracks(tracks: []const CueSheetTrack, is_cd: bool) error{InvalidCueSheet}!void {
        // The lead-out track is mandatory and always the last one.
        if (tracks.len == 0) return error.InvalidCueSheet;
        const lead_out_number: u8 = if (is_cd) 170 else 255;

        var seen: std.StaticBitSet(256) = .empty;
        for (tracks, 0..) |track, i| {
            const is_lead_out = i == tracks.len - 1;
            if (is_lead_out) {
                if (track.number != lead_out_number) return error.InvalidCueSheet;
                if (track.indices.len != 0) return error.InvalidCueSheet;
            } else {
                // Number 0 is reserved for the lead-in.
                if (track.number == 0) return error.InvalidCueSheet;
                if (is_cd and track.number > 99) return error.InvalidCueSheet;
                if (track.indices.len == 0) return error.InvalidCueSheet;
            }
            if (seen.isSet(track.number)) return error.InvalidCueSheet;
            seen.set(track.number);

            // A CD-DA sector holds 588 samples.
            if (is_cd and track.offset % 588 != 0) return error.InvalidCueSheet;
            if (is_cd and track.indices.len > 100) return error.InvalidCueSheet;
            for (track.indices, 0..) |index, j| {
                if (is_cd and index.offset % 588 != 0) return error.InvalidCueSheet;
                if (j == 0) {
                    if (index.number > 1) return error.InvalidCueSheet;
                } else if (index.number != @as(u16, track.indices[j - 1].number) + 1) {
                    return error.InvalidCueSheet;
                }
            }
        }
    }

    /// Frees `tracks` and every track's index points. `allocator` must be the
    /// one passed to `read`.
    pub fn deinit(self: CueSheet, allocator: std.mem.Allocator) void {
        for (self.tracks) |track| track.deinit(allocator);
        allocator.free(self.tracks);
    }
};

/// The picture type of a PICTURE metadata block (RFC 9639 Section 8.8,
/// Table 13). The enum is non-exhaustive: values the RFC reserves are kept
/// as read.
pub const PictureType = enum(u32) {
    other,
    file_icon,
    other_file_icon,
    front_cover,
    back_cover,
    leaflet_page,
    media,
    lead_artist,
    artist,
    conductor,
    band,
    composer,
    lyricist,
    recording_location,
    during_recording,
    during_performance,
    video_screen_capture,
    fish,
    illustration,
    band_logotype,
    publisher_logotype,
    _,
};

/// The PICTURE metadata block (RFC 9639 Section 8.8): an image associated
/// with the stream.
pub const Picture = struct {
    /// The picture type (Table 13).
    picture_type: PictureType,
    /// MIME type string in printable ASCII, or `-->` when `data` is a URI
    /// of the picture, owned by this `Picture` and freed by `deinit`.
    mime_type: []u8,
    /// UTF-8 description, owned by this `Picture` and freed by `deinit`.
    description: []u8,
    /// Width of the picture in pixels, or 0 if unknown or not applicable.
    width: u32,
    /// Height of the picture in pixels, or 0 if unknown or not applicable.
    height: u32,
    /// Color depth of the picture in bits per pixel, or 0 if unknown.
    depth: u32,
    /// For indexed-color pictures, the number of colors used; 0 otherwise.
    colors: u32,
    /// Picture file data, owned by this `Picture` and freed by `deinit`.
    data: []u8,

    /// Errors returned by `read`.
    pub const ReadError = std.Io.Reader.ReadAllocError || error{
        /// The block is too small for its eight 4-byte fields, or the media
        /// type, description and data lengths call for more bytes than it can
        /// hold (RFC 9639 Section 8.8).
        InvalidBlockLength,
        /// The media type holds a byte outside the printable ASCII characters
        /// 0x20-0x7E (RFC 9639 Section 8.8).
        InvalidMimeType,
        /// The buffer of the reader is too small (see `read`).
        ReaderBufferTooSmall,
    };

    /// Reads a PICTURE block body from `reader`.
    /// The returned value owns `mime_type`, `description`, and `data`, and
    /// must be freed with `deinit`.
    ///
    /// The lengths are checked against the size of the block before any memory
    /// is allocated for them (RFC 9639 Section 11). That size is what is left
    /// of the limit if `reader` is a `std.Io.Reader.Limited`, as the one
    /// `Stream.read` passes is, and the largest length a block header can
    /// declare otherwise. Each field grows as its bytes arrive, so a length
    /// that the input does not back up allocates little.
    ///
    /// The buffer of `reader` must hold at least 4 bytes, or
    /// `error.ReaderBufferTooSmall` is returned with nothing consumed. A
    /// `std.Io.Reader.fixed` reader of any length is accepted.
    pub fn read(reader: *std.Io.Reader, allocator: std.mem.Allocator) ReadError!Picture {
        try reader_buffer.check(reader, 4);
        // Bytes of the block body left for the three variable-length fields:
        // the block, less its eight 4-byte fields.
        const body = block_field.bytesLeft(reader, std.math.maxInt(u24));
        var remaining = std.math.sub(u32, body, 8 * 4) catch return error.InvalidBlockLength;

        const picture_type: PictureType = @fromBackingInt(@intCast(try reader.takeInt(u32, .big)));

        const mime_type = try readField(reader, allocator, &remaining);
        errdefer allocator.free(mime_type);
        for (mime_type) |byte| {
            if (byte < 0x20 or byte > 0x7e) return error.InvalidMimeType;
        }

        const description = try readField(reader, allocator, &remaining);
        errdefer allocator.free(description);

        const width = try reader.takeInt(u32, .big);
        const height = try reader.takeInt(u32, .big);
        const depth = try reader.takeInt(u32, .big);
        const colors = try reader.takeInt(u32, .big);

        const data = try readField(reader, allocator, &remaining);

        return .{
            .picture_type = picture_type,
            .mime_type = mime_type,
            .description = description,
            .width = width,
            .height = height,
            .depth = depth,
            .colors = colors,
            .data = data,
        };
    }

    /// Reads a 32-bit big-endian length and the bytes that follow it, and takes
    /// the length off `remaining`. The caller owns the returned bytes.
    fn readField(reader: *std.Io.Reader, allocator: std.mem.Allocator, remaining: *u32) ReadError![]u8 {
        const length = try reader.takeInt(u32, .big);
        if (length > remaining.*) return error.InvalidBlockLength;
        remaining.* -= length;
        return block_field.readAlloc(reader, allocator, length);
    }

    /// Frees `mime_type`, `description`, and `data`. `allocator` must be the one
    /// passed to `read`.
    pub fn deinit(self: Picture, allocator: std.mem.Allocator) void {
        allocator.free(self.mime_type);
        allocator.free(self.description);
        allocator.free(self.data);
    }
};

/// One metadata block after STREAMINFO, as `flacontainer.readMetadata` returns
/// it: the block types of RFC 9639 Sections 8.3-8.8.
pub const Block = union(enum) {
    /// A PADDING block (Section 8.3): the length of its body, which is all
    /// zeros.
    padding: u24,
    /// An APPLICATION block (Section 8.4).
    application: Application,
    /// A SEEKTABLE block (Section 8.5).
    seek_table: SeekTable,
    /// A VORBIS_COMMENT block (Section 8.6).
    vorbis_comment: VorbisComment,
    /// A CUESHEET block (Section 8.7).
    cue_sheet: CueSheet,
    /// A PICTURE block (Section 8.8).
    picture: Picture,

    /// Frees what the block owns. `allocator` must be the one that the block
    /// was allocated with.
    pub fn deinit(self: Block, allocator: std.mem.Allocator) void {
        switch (self) {
            .padding => {},
            inline else => |block| block.deinit(allocator),
        }
    }

    /// Errors returned by `length`: the block breaks a rule that reading it
    /// back would reject.
    pub const LengthError = error{
        /// The body is longer than the 24-bit length of a block header can
        /// state (RFC 9639 Section 8.1).
        InvalidBlockLength,
        /// The sample numbers of a SEEKTABLE are not in ascending order, one of
        /// them is repeated, or a placeholder point is followed by another kind
        /// of point (Section 8.5.1).
        InvalidSeekPointOrder,
        /// A VORBIS_COMMENT field name has a byte outside 0x20-0x7E (Section 8.6).
        InvalidCommentFieldName,
        /// The CUESHEET breaks a rule of Section 8.7.
        InvalidCueSheet,
        /// The media type of a PICTURE has a byte outside 0x20-0x7E (Section 8.8).
        InvalidMimeType,
    };

    /// The length in bytes of the body that `write` writes, after checking the
    /// block against the rules that reading it checks.
    pub fn length(self: Block) LengthError!u24 {
        const bytes: usize = switch (self) {
            .padding => |len| len,
            .application => |block| 4 + block.data.len,
            .seek_table => |block| bytes: {
                const placeholder = std.math.maxInt(u64);
                for (block.points, 0..) |point, i| {
                    if (i == 0) continue;
                    if (point.sample_number != placeholder and point.sample_number <= block.points[i - 1].sample_number)
                        return error.InvalidSeekPointOrder;
                }
                break :bytes block.points.len * SeekTable.point_size;
            },
            .vorbis_comment => |block| bytes: {
                var total: usize = 4 + block.vendor.len + 4;
                for (block.comments) |comment| {
                    try VorbisComment.checkFieldName(comment);
                    total += 4 + comment.len;
                }
                break :bytes total;
            },
            .cue_sheet => |block| bytes: {
                try CueSheet.checkTracks(block.tracks, block.is_cd);
                // The track and index point counts are one byte each.
                if (block.tracks.len > std.math.maxInt(u8)) return error.InvalidCueSheet;
                var total: usize = 396;
                for (block.tracks) |track| {
                    if (track.indices.len > std.math.maxInt(u8)) return error.InvalidCueSheet;
                    total += 36 + 12 * track.indices.len;
                }
                break :bytes total;
            },
            .picture => |block| bytes: {
                for (block.mime_type) |byte| {
                    if (byte < 0x20 or byte > 0x7e) return error.InvalidMimeType;
                }
                break :bytes 8 * 4 + block.mime_type.len + block.description.len + block.data.len;
            },
        };
        return std.math.cast(u24, bytes) orelse error.InvalidBlockLength;
    }

    /// Errors returned by `write`.
    pub const WriteError = std.Io.Writer.Error || LengthError;

    /// Writes the block header and the body to `writer`. `is_last` marks the
    /// last metadata block before the first frame. Nothing is written if
    /// `length` fails.
    pub fn write(self: Block, writer: *std.Io.Writer, is_last: bool) WriteError!void {
        const body_len = try self.length();
        try (Header{
            .is_last = is_last,
            .block_type = switch (self) {
                .padding => .padding,
                .application => .application,
                .seek_table => .seek_table,
                .vorbis_comment => .vorbis_comment,
                .cue_sheet => .cue_sheet,
                .picture => .picture,
            },
            .length = body_len,
        }).write(writer);

        switch (self) {
            .padding => |len| try writer.splatByteAll(0, len),
            .application => |block| {
                try writer.writeAll(&block.id);
                try writer.writeAll(block.data);
            },
            .seek_table => |block| for (block.points) |point| {
                try writer.writeInt(u64, point.sample_number, .big);
                try writer.writeInt(u64, point.stream_offset, .big);
                try writer.writeInt(u16, point.frame_samples, .big);
            },
            .vorbis_comment => |block| {
                // The only little-endian integers of the format.
                try writer.writeInt(u32, @intCast(block.vendor.len), .little);
                try writer.writeAll(block.vendor);
                try writer.writeInt(u32, @intCast(block.comments.len), .little);
                for (block.comments) |comment| {
                    try writer.writeInt(u32, @intCast(comment.len), .little);
                    try writer.writeAll(comment);
                }
            },
            .cue_sheet => |block| {
                try writer.writeAll(&block.media_catalog_number);
                try writer.writeInt(u64, block.lead_in_samples, .big);
                try writer.writeByte(if (block.is_cd) 0x80 else 0);
                try writer.splatByteAll(0, 258);
                try writer.writeByte(@intCast(block.tracks.len));
                for (block.tracks) |track| {
                    try writer.writeInt(u64, track.offset, .big);
                    try writer.writeByte(track.number);
                    try writer.writeAll(&track.isrc);
                    const non_audio: u8 = if (track.is_audio) 0 else 0x80;
                    const pre_emphasis: u8 = if (track.pre_emphasis) 0x40 else 0;
                    try writer.writeByte(non_audio | pre_emphasis);
                    try writer.splatByteAll(0, 13);
                    try writer.writeByte(@intCast(track.indices.len));
                    for (track.indices) |index| {
                        try writer.writeInt(u64, index.offset, .big);
                        try writer.writeByte(index.number);
                        try writer.splatByteAll(0, 3);
                    }
                }
            },
            .picture => |block| {
                try writer.writeInt(u32, @backingInt(block.picture_type), .big);
                try writer.writeInt(u32, @intCast(block.mime_type.len), .big);
                try writer.writeAll(block.mime_type);
                try writer.writeInt(u32, @intCast(block.description.len), .big);
                try writer.writeAll(block.description);
                try writer.writeInt(u32, block.width, .big);
                try writer.writeInt(u32, block.height, .big);
                try writer.writeInt(u32, block.depth, .big);
                try writer.writeInt(u32, block.colors, .big);
                try writer.writeInt(u32, @intCast(block.data.len), .big);
                try writer.writeAll(block.data);
            },
        }
    }
};

test "each BlockHeader has u7 value" {
    try std.testing.expectEqual(@backingInt(BlockHeader.stream_info), 0);
    try std.testing.expectEqual(@backingInt(BlockHeader.padding), 1);
    try std.testing.expectEqual(@backingInt(BlockHeader.application), 2);
    try std.testing.expectEqual(@backingInt(BlockHeader.seek_table), 3);
    try std.testing.expectEqual(@backingInt(BlockHeader.vorbis_comment), 4);
    try std.testing.expectEqual(@backingInt(BlockHeader.cue_sheet), 5);
    try std.testing.expectEqual(@backingInt(BlockHeader.picture), 6);
}

test "Header.read parses a non-last STREAMINFO header" {
    var reader: std.Io.Reader = .fixed(&.{ 0x00, 0x00, 0x00, 0x22 });
    const header = try Header.read(&reader);
    try std.testing.expectEqual(false, header.is_last);
    try std.testing.expectEqual(BlockHeader.stream_info, header.block_type);
    try std.testing.expectEqual(@as(u24, 0x22), header.length);
}

test "Header.read parses the last-block flag" {
    var reader: std.Io.Reader = .fixed(&.{ 0x84, 0x00, 0x00, 0x10 });
    const header = try Header.read(&reader);
    try std.testing.expectEqual(true, header.is_last);
    try std.testing.expectEqual(BlockHeader.vorbis_comment, header.block_type);
    try std.testing.expectEqual(@as(u24, 0x10), header.length);
}

test "Header.read rejects an unknown block type" {
    var reader: std.Io.Reader = .fixed(&.{ 0x7f, 0x00, 0x00, 0x00 });
    try std.testing.expectError(error.InvalidBlockType, Header.read(&reader));
}

test "Header.read rejects a truncated stream" {
    var reader: std.Io.Reader = .fixed(&.{0x00});
    try std.testing.expectError(error.EndOfStream, Header.read(&reader));
}

test "StreamInfo.read parses a valid STREAMINFO body" {
    var reader: std.Io.Reader = .fixed(&.{
        0x10, 0x00, 0x10, 0x00,
        0x00, 0x03, 0xe8, 0x00,
        0x07, 0xd0, 0x0a, 0xc4,
        0x42, 0xf0, 0x00, 0x0f,
        0x42, 0x40, 0x00, 0x01,
        0x02, 0x03, 0x04, 0x05,
        0x06, 0x07, 0x08, 0x09,
        0x0a, 0x0b, 0x0c, 0x0d,
        0x0e, 0x0f,
    });
    const stream_info = try StreamInfo.read(&reader);

    try std.testing.expectEqual(@as(u16, 4096), stream_info.min_block_size);
    try std.testing.expectEqual(@as(u16, 4096), stream_info.max_block_size);
    try std.testing.expectEqual(@as(u24, 1000), stream_info.min_frame_size);
    try std.testing.expectEqual(@as(u24, 2000), stream_info.max_frame_size);
    try std.testing.expectEqual(@as(u20, 44100), stream_info.sample_rate);
    try std.testing.expectEqual(@as(u4, 2), stream_info.channels);
    try std.testing.expectEqual(@as(u6, 16), stream_info.bits_per_sample);
    try std.testing.expectEqual(@as(u36, 1_000_000), stream_info.total_samples);
    try std.testing.expectEqualSlices(u8, &.{
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07,
        0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f,
    }, &stream_info.md5_signature);
}

/// A STREAMINFO body with the given values, 1 channel and every other field 0,
/// for tests only. The values are not checked, unlike with `StreamInfo.write`.
fn testStreamInfoBody(
    min_block_size: u16,
    max_block_size: u16,
    sample_rate: u20,
    bits_per_sample: u6,
) [StreamInfo.body_length]u8 {
    var body: [StreamInfo.body_length]u8 = @splat(0);
    std.mem.writeInt(u16, body[0..2], min_block_size, .big);
    std.mem.writeInt(u16, body[2..4], max_block_size, .big);
    const packed_bits: u64 = (@as(u64, sample_rate) << 44) | (@as(u64, bits_per_sample - 1) << 36);
    std.mem.writeInt(u64, body[10..18], packed_bits, .big);
    return body;
}

/// Expects `StreamInfo.read` to fail with `expected` on `body`, for tests only.
fn expectStreamInfoError(expected: StreamInfo.ReadError, body: [StreamInfo.body_length]u8) !void {
    var reader: std.Io.Reader = .fixed(&body);
    try std.testing.expectError(expected, StreamInfo.read(&reader));
}

test "StreamInfo.read rejects a block size below 16" {
    try expectStreamInfoError(error.InvalidBlockSize, testStreamInfoBody(0, 4096, 8000, 16));
    try expectStreamInfoError(error.InvalidBlockSize, testStreamInfoBody(15, 4096, 8000, 16));
    try expectStreamInfoError(error.InvalidBlockSize, testStreamInfoBody(15, 15, 8000, 16));
}

test "StreamInfo.read rejects a minimum block size above the maximum" {
    try expectStreamInfoError(error.InvalidBlockSize, testStreamInfoBody(4096, 4095, 8000, 16));
    try expectStreamInfoError(error.InvalidBlockSize, testStreamInfoBody(16, 0, 8000, 16));
}

test "StreamInfo.read rejects a bit depth below 4" {
    for (1..4) |bits_per_sample| {
        const body = testStreamInfoBody(4096, 4096, 8000, @intCast(bits_per_sample));
        try expectStreamInfoError(error.InvalidBitsPerSample, body);
    }
}

test "StreamInfo.read accepts the limits of the block sizes and bit depths" {
    for ([_][StreamInfo.body_length]u8{
        testStreamInfoBody(16, 16, 8000, 4),
        testStreamInfoBody(16, 65535, 8000, 32),
        testStreamInfoBody(65535, 65535, 8000, 16),
        // A sample rate of 0 stands for data that is not audio.
        testStreamInfoBody(4096, 4096, 0, 16),
    }) |body| {
        var reader: std.Io.Reader = .fixed(&body);
        _ = try StreamInfo.read(&reader);
    }
}

test "StreamInfo.read rejects a truncated stream" {
    var reader: std.Io.Reader = .fixed(&(@as([10]u8, @splat(0x00))));
    try std.testing.expectError(error.EndOfStream, StreamInfo.read(&reader));
}

test "Padding.skip discards the block body" {
    var reader: std.Io.Reader = .fixed(&(@as([600]u8, @splat(0)) ++ [_]u8{'X'}));
    try Padding.skip(&reader, 600);
    try std.testing.expectEqual(@as(u8, 'X'), try reader.takeByte());
}

test "Padding.skip rejects a byte that is not zero" {
    // The non-zero byte is the last one, past the first chunk that `skip` reads.
    var reader: std.Io.Reader = .fixed(&(@as([599]u8, @splat(0)) ++ [_]u8{0x01}));
    try std.testing.expectError(error.InvalidPadding, Padding.skip(&reader, 600));
}

test "Application.read parses the id and owns the data" {
    var reader: std.Io.Reader = .fixed(&.{ 'a', 'b', 'c', 'd', 0x01, 0x02, 0x03 });
    const app = try Application.read(&reader, std.testing.allocator, 7);
    defer app.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("abcd", &app.id);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x02, 0x03 }, app.data);
}

test "Application.read rejects a block shorter than the application ID" {
    var reader: std.Io.Reader = .fixed(&.{ 'a', 'b', 'c', 'd' });
    try std.testing.expectError(error.InvalidBlockLength, Application.read(&reader, std.testing.allocator, 3));
}

test "SeekTable.read parses seek points" {
    var reader: std.Io.Reader = .fixed(&(@as([7]u8, @splat(0x00)) ++ [_]u8{0x01} ++ // sample_number = 1
        @as([7]u8, @splat(0x00)) ++ [_]u8{0x02} ++ // stream_offset = 2
        [_]u8{ 0x10, 0x00 } // frame_samples = 4096
    ));
    const table = try SeekTable.read(&reader, std.testing.allocator, SeekTable.point_size);
    defer table.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), table.points.len);
    try std.testing.expectEqual(@as(u64, 1), table.points[0].sample_number);
    try std.testing.expectEqual(@as(u64, 2), table.points[0].stream_offset);
    try std.testing.expectEqual(@as(u16, 4096), table.points[0].frame_samples);
}

/// Builds a SEEKTABLE block body with the given sample numbers. The other fields
/// of every point are zero.
fn testSeekTableBody(comptime sample_numbers: []const u64) [sample_numbers.len * SeekTable.point_size]u8 {
    var body: [sample_numbers.len * SeekTable.point_size]u8 = @splat(0);
    for (sample_numbers, 0..) |sample_number, i| {
        std.mem.writeInt(u64, body[i * SeekTable.point_size ..][0..8], sample_number, .big);
    }
    return body;
}

test "SeekTable.read accepts ascending points followed by placeholders" {
    const placeholder = std.math.maxInt(u64);
    const body = comptime testSeekTableBody(&.{ 0, 4096, 8192, placeholder, placeholder });
    var reader: std.Io.Reader = .fixed(&body);
    const table = try SeekTable.read(&reader, std.testing.allocator, body.len);
    defer table.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 5), table.points.len);
    try std.testing.expectEqual(@as(u64, 8192), table.points[2].sample_number);
    try std.testing.expectEqual(@as(u64, placeholder), table.points[4].sample_number);
}

test "SeekTable.read rejects points in descending order" {
    const body = comptime testSeekTableBody(&.{ 4096, 0 });
    var reader: std.Io.Reader = .fixed(&body);
    try std.testing.expectError(error.InvalidSeekPointOrder, SeekTable.read(&reader, std.testing.allocator, body.len));
}

test "SeekTable.read rejects a repeated sample number" {
    const body = comptime testSeekTableBody(&.{ 0, 4096, 4096 });
    var reader: std.Io.Reader = .fixed(&body);
    try std.testing.expectError(error.InvalidSeekPointOrder, SeekTable.read(&reader, std.testing.allocator, body.len));
}

test "SeekTable.read rejects a point after a placeholder" {
    const body = comptime testSeekTableBody(&.{ 0, std.math.maxInt(u64), 4096 });
    var reader: std.Io.Reader = .fixed(&body);
    try std.testing.expectError(error.InvalidSeekPointOrder, SeekTable.read(&reader, std.testing.allocator, body.len));
}

test "VorbisComment.read parses the vendor string and comments" {
    var reader: std.Io.Reader = .fixed(&[_]u8{
        4, 0, 0, 0, 't', 'e', 's', 't', // vendor
        1,   0,   0,   0, // comment count
        7,   0,   0,   0,
        'T', 'I', 'T', 'L',
        'E', '=', 'x', // comment
    });
    const comment = try VorbisComment.read(&reader, std.testing.allocator);
    defer comment.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("test", comment.vendor);
    try std.testing.expectEqual(@as(usize, 1), comment.comments.len);
    try std.testing.expectEqualStrings("TITLE=x", comment.comments[0]);
}

test "VorbisComment.read rejects a field name outside 0x20-0x7E" {
    const names = [_][]const u8{ "\xff\xfe\xfd", "TI\x1fTLE=x", "TITLE\x7f=x", "T\xc3\x8fTLE=x", "\x00=x" };
    for (names) |field| {
        var buffer: [32]u8 = undefined;
        var reader: std.Io.Reader = .fixed(testCommentBody(&buffer, field));
        try std.testing.expectError(error.InvalidCommentFieldName, VorbisComment.read(&reader, std.testing.allocator));
    }
}

test "VorbisComment.read accepts any field contents and the bounds of the name range" {
    const fields = [_][]const u8{ " ~=x", "TITLE=a=b", "TITLE=\xc3\xa9\n\x00", "=x", "TITLE", "" };
    for (fields) |field| {
        var buffer: [32]u8 = undefined;
        var reader: std.Io.Reader = .fixed(testCommentBody(&buffer, field));
        const comment = try VorbisComment.read(&reader, std.testing.allocator);
        defer comment.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(field, comment.comments[0]);
    }
}

/// Writes a VORBIS_COMMENT body with an empty vendor string and the single
/// comment `field` into `buffer`, and returns it.
fn testCommentBody(buffer: []u8, field: []const u8) []const u8 {
    @memset(buffer[0..4], 0);
    std.mem.writeInt(u32, buffer[4..8], 1, .little);
    std.mem.writeInt(u32, buffer[8..12], @intCast(field.len), .little);
    @memcpy(buffer[12..][0..field.len], field);
    return buffer[0 .. 12 + field.len];
}

test "VorbisComment.read rejects a comment count that no block can hold" {
    // An empty vendor string and a count of 2^32-1.
    var reader: std.Io.Reader = .fixed("\x00\x00\x00\x00" ++ "\xff\xff\xff\xff");
    try std.testing.expectError(error.InvalidBlockLength, VorbisComment.read(&reader, std.testing.allocator));
}

test "VorbisComment.read rejects a vendor length that no block can hold" {
    var reader: std.Io.Reader = .fixed("\xff\xff\xff\xff");
    try std.testing.expectError(error.InvalidBlockLength, VorbisComment.read(&reader, std.testing.allocator));
}

test "VorbisComment.read rejects a comment length that no block can hold" {
    // The vendor string "test", two comments, the comment "a", a length of 2^32-1.
    var reader: std.Io.Reader = .fixed("\x04\x00\x00\x00test" ++ "\x02\x00\x00\x00" ++ "\x01\x00\x00\x00a" ++ "\xff\xff\xff\xff");
    try std.testing.expectError(error.InvalidBlockLength, VorbisComment.read(&reader, std.testing.allocator));
}

test "VorbisComment.read does not allocate for comments that are not there" {
    // The vendor string "x" and a count of 4_000_000 with no comments after it.
    var reader: std.Io.Reader = .fixed("\x01\x00\x00\x00x" ++ "\x00\x09\x3d\x00");
    // Only the vendor string may be allocated.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.EndOfStream, VorbisComment.read(&reader, failing.allocator()));
}

test "CueSheet.read parses a track with one index point" {
    var reader: std.Io.Reader = .fixed(&(@as([128]u8, @splat(0)) ++ // media catalog number
        @as([7]u8, @splat(0)) ++ [_]u8{0} ++ // lead-in samples
        [_]u8{0x80} ++ // flags: is_cd
        @as([258]u8, @splat(0)) ++ // reserved
        [_]u8{2} ++ // track count
        // track
        @as([7]u8, @splat(0)) ++ [_]u8{0} ++ // track offset
        [_]u8{1} ++ // track number
        @as([12]u8, @splat(0)) ++ // ISRC
        [_]u8{0x00} ++ // flags: audio, no pre-emphasis
        @as([13]u8, @splat(0)) ++ // reserved
        [_]u8{1} ++ // index point count
        @as([7]u8, @splat(0)) ++ [_]u8{0} ++ // index offset
        [_]u8{1} ++ // index number
        @as([3]u8, @splat(0)) ++ // reserved
        // lead-out track
        @as([8]u8, @splat(0)) ++ // track offset
        [_]u8{170} ++ // track number
        @as([27]u8, @splat(0)) // ISRC, flags, reserved, and index point count
    ));
    const cue_sheet = try CueSheet.read(&reader, std.testing.allocator);
    defer cue_sheet.deinit(std.testing.allocator);

    try std.testing.expectEqual(true, cue_sheet.is_cd);
    try std.testing.expectEqual(@as(usize, 2), cue_sheet.tracks.len);
    try std.testing.expectEqual(@as(u8, 1), cue_sheet.tracks[0].number);
    try std.testing.expectEqual(true, cue_sheet.tracks[0].is_audio);
    try std.testing.expectEqual(false, cue_sheet.tracks[0].pre_emphasis);
    try std.testing.expectEqual(@as(usize, 1), cue_sheet.tracks[0].indices.len);
    try std.testing.expectEqual(@as(u8, 1), cue_sheet.tracks[0].indices[0].number);
}

/// A track of a CUESHEET body built by `testCueSheet`, for tests only.
const TestTrack = struct {
    offset: u64 = 0,
    number: u8,
    indices: []const CueSheetIndex = &.{},
};

/// Writes a CUESHEET block body into `buffer`, for tests only.
fn testCueSheet(buffer: []u8, is_cd: bool, tracks: []const TestTrack) ![]u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try writer.splatByteAll(0, 128 + 8); // media catalog number, lead-in
    try writer.writeByte(if (is_cd) 0x80 else 0);
    try writer.splatByteAll(0, 258); // reserved
    try writer.writeByte(@intCast(tracks.len));
    for (tracks) |track| {
        try writer.writeInt(u64, track.offset, .big);
        try writer.writeByte(track.number);
        try writer.splatByteAll(0, 12 + 1 + 13); // ISRC, flags, reserved
        try writer.writeByte(@intCast(track.indices.len));
        for (track.indices) |index| {
            try writer.writeInt(u64, index.offset, .big);
            try writer.writeByte(index.number);
            try writer.splatByteAll(0, 3); // reserved
        }
    }
    return writer.buffered();
}

/// Expects `CueSheet.read` to reject `tracks`, for tests only.
fn expectCueSheetRejected(is_cd: bool, tracks: []const TestTrack) !void {
    var buffer: [8192]u8 = undefined;
    var reader: std.Io.Reader = .fixed(try testCueSheet(&buffer, is_cd, tracks));
    try std.testing.expectError(error.InvalidCueSheet, CueSheet.read(&reader, std.testing.allocator));
}

/// Expects `CueSheet.read` to accept `tracks`, for tests only.
fn expectCueSheetAccepted(is_cd: bool, tracks: []const TestTrack) !void {
    var buffer: [8192]u8 = undefined;
    var reader: std.Io.Reader = .fixed(try testCueSheet(&buffer, is_cd, tracks));
    const cue_sheet = try CueSheet.read(&reader, std.testing.allocator);
    defer cue_sheet.deinit(std.testing.allocator);
    try std.testing.expectEqual(tracks.len, cue_sheet.tracks.len);
}

/// One index point with number 1, for tests only.
const test_indices = [_]CueSheetIndex{.{ .offset = 0, .number = 1 }};

/// `count` tracks numbered from 1, followed by the CD-DA lead-out track, for
/// tests only.
fn testCdTracks(comptime count: u8) [count + 1]TestTrack {
    var tracks: [count + 1]TestTrack = undefined;
    for (tracks[0..count], 1..) |*track, number| track.* = .{ .number = @intCast(number), .indices = &test_indices };
    tracks[count] = .{ .number = 170 };
    return tracks;
}

/// `count` index points numbered from 0, for tests only.
fn testIndexPoints(comptime count: u8) [count]CueSheetIndex {
    var indices: [count]CueSheetIndex = undefined;
    for (&indices, 0..) |*index, number| index.* = .{ .offset = number * 588, .number = @intCast(number) };
    return indices;
}

test "CueSheet.read rejects a CUESHEET without tracks" {
    try expectCueSheetRejected(false, &.{});
    try expectCueSheetRejected(true, &.{});
}

test "CueSheet.read requires the lead-out track to be last" {
    try expectCueSheetAccepted(true, &.{.{ .number = 170 }});
    try expectCueSheetAccepted(false, &.{.{ .number = 255 }});
    // The lead-out number of the other kind of cuesheet.
    try expectCueSheetRejected(true, &.{.{ .number = 255 }});
    try expectCueSheetRejected(false, &.{.{ .number = 170 }});
    // No lead-out track.
    try expectCueSheetRejected(false, &.{.{ .number = 1, .indices = &test_indices }});
}

test "CueSheet.read rejects forbidden and repeated track numbers" {
    const lead_out: TestTrack = .{ .number = 255 };
    try expectCueSheetRejected(false, &.{ .{ .number = 0, .indices = &test_indices }, lead_out });
    try expectCueSheetRejected(false, &.{
        .{ .number = 1, .indices = &test_indices },
        .{ .number = 1, .indices = &test_indices },
        lead_out,
    });
    try expectCueSheetRejected(false, &.{ .{ .number = 255, .indices = &test_indices }, lead_out });
    // Numbers above 99 are only forbidden for CD-DA.
    try expectCueSheetAccepted(false, &.{ .{ .number = 100, .indices = &test_indices }, lead_out });
    try expectCueSheetRejected(true, &.{ .{ .number = 100, .indices = &test_indices }, .{ .number = 170 } });
}

test "CueSheet.read requires index points on every track but the lead-out" {
    try expectCueSheetRejected(false, &.{ .{ .number = 1 }, .{ .number = 255 } });
    try expectCueSheetRejected(false, &.{.{ .number = 255, .indices = &test_indices }});
}

test "CueSheet.read rejects index point numbers out of sequence" {
    const lead_out: TestTrack = .{ .number = 255 };
    try expectCueSheetAccepted(false, &.{ .{ .number = 1, .indices = &.{
        .{ .offset = 0, .number = 0 },
        .{ .offset = 1, .number = 1 },
        .{ .offset = 2, .number = 2 },
    } }, lead_out });
    // The first number is neither 0 nor 1.
    try expectCueSheetRejected(false, &.{ .{ .number = 1, .indices = &.{.{ .offset = 0, .number = 2 }} }, lead_out });
    // A skipped and a repeated number.
    try expectCueSheetRejected(false, &.{ .{ .number = 1, .indices = &.{
        .{ .offset = 0, .number = 1 },
        .{ .offset = 1, .number = 3 },
    } }, lead_out });
    try expectCueSheetRejected(false, &.{ .{ .number = 1, .indices = &.{
        .{ .offset = 0, .number = 1 },
        .{ .offset = 1, .number = 1 },
    } }, lead_out });
}

test "CueSheet.read limits the number of tracks and index points of CD-DA" {
    try expectCueSheetAccepted(true, &testCdTracks(99));
    // 101 tracks, one of which cannot have a number in the 1-99 range.
    try expectCueSheetRejected(true, &testCdTracks(100));

    const lead_out: TestTrack = .{ .number = 170 };
    try expectCueSheetAccepted(true, &.{ .{ .number = 1, .indices = &testIndexPoints(100) }, lead_out });
    try expectCueSheetRejected(true, &.{ .{ .number = 1, .indices = &testIndexPoints(101) }, lead_out });
    try expectCueSheetAccepted(false, &.{ .{ .number = 1, .indices = &testIndexPoints(101) }, .{ .number = 255 } });
}

test "CueSheet.read requires CD-DA offsets on a sector boundary" {
    const off_boundary = [_]CueSheetIndex{.{ .offset = 587, .number = 1 }};
    try expectCueSheetRejected(true, &.{ .{ .offset = 587, .number = 1, .indices = &test_indices }, .{ .number = 170 } });
    try expectCueSheetRejected(true, &.{.{ .offset = 589, .number = 170 }});
    try expectCueSheetRejected(true, &.{ .{ .number = 1, .indices = &off_boundary }, .{ .number = 170 } });
    try expectCueSheetAccepted(false, &.{ .{ .offset = 587, .number = 1, .indices = &off_boundary }, .{ .number = 255 } });
}

test "CueSheet.read rejects non-zero reserved bits" {
    var buffer: [8192]u8 = undefined;
    const body = try testCueSheet(&buffer, false, &.{ .{ .number = 1, .indices = &test_indices }, .{ .number = 255 } });
    // The first and last reserved bit or byte of the CUESHEET, of the first
    // track, and of its index point.
    for ([_]struct { usize, u8 }{
        .{ 136, 0x40 }, .{ 136, 0x01 }, .{ 137, 0x80 }, .{ 394, 0x01 },
        .{ 417, 0x20 }, .{ 417, 0x01 }, .{ 418, 0x80 }, .{ 430, 0x01 },
        .{ 441, 0x80 }, .{ 443, 0x01 },
    }) |case| {
        const offset, const bit = case;
        body[offset] ^= bit;
        defer body[offset] ^= bit;
        var reader: std.Io.Reader = .fixed(body);
        try std.testing.expectError(error.InvalidCueSheet, CueSheet.read(&reader, std.testing.allocator));
    }
}

test "Picture.read parses metadata and owns its buffers" {
    var reader: std.Io.Reader = .fixed(&[_]u8{
        0, 0, 0, 3, // picture_type = front_cover
        0, 0, 0, 4, 'p', 'n', 'g', '/', // mime type
        0, 0, 0, 0, // description (empty)
        0, 0, 0, 1, // width
        0, 0, 0, 1, // height
        0, 0, 0, 8, // depth
        0, 0, 0, 0, // colors
        0, 0, 0, 2, 0xaa, 0xbb, // data
    });
    const picture = try Picture.read(&reader, std.testing.allocator);
    defer picture.deinit(std.testing.allocator);

    try std.testing.expectEqual(PictureType.front_cover, picture.picture_type);
    try std.testing.expectEqualStrings("png/", picture.mime_type);
    try std.testing.expectEqualStrings("", picture.description);
    try std.testing.expectEqual(@as(u32, 1), picture.width);
    try std.testing.expectEqual(@as(u32, 8), picture.depth);
    try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xbb }, picture.data);
}

/// A PICTURE body with the media type `mime_type` and every other field empty
/// or 0, for tests only.
fn testPictureBody(comptime mime_type: []const u8) *const [32 + mime_type.len]u8 {
    return "\x00\x00\x00\x03" ++ "\x00\x00\x00" ++ [_]u8{mime_type.len} ++ mime_type ++ @as([24]u8, @splat(0));
}

test "Picture.read accepts a media type of printable ASCII characters" {
    // Both ends of the range, and the text that marks the data as a URI.
    inline for (.{ " ~", "-->" }) |mime_type| {
        var reader: std.Io.Reader = .fixed(testPictureBody(mime_type));
        const picture = try Picture.read(&reader, std.testing.allocator);
        defer picture.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(mime_type, picture.mime_type);
    }
}

test "Picture.read rejects a media type that is not printable ASCII" {
    inline for (.{ "\x00", "image/png\x00", "image/\x1fpng", "\npng", "png\x7f", "png\x80", "\xffpng" }) |mime_type| {
        var reader: std.Io.Reader = .fixed(testPictureBody(mime_type));
        try std.testing.expectError(error.InvalidMimeType, Picture.read(&reader, std.testing.allocator));
    }
}

test "Picture.read reads a field that takes more than one step" {
    // The picture type, two empty strings, four zero fields, and 10000 bytes.
    const fields = [_]u8{ 0, 0, 0, 3 } ++ @as([24]u8, @splat(0)) ++ [_]u8{ 0, 0, 0x27, 0x10 };
    var bytes: [fields.len + 10_000]u8 = undefined;
    bytes[0..fields.len].* = fields;
    for (bytes[fields.len..], 0..) |*byte, i| byte.* = @truncate(i);
    var reader: std.Io.Reader = .fixed(&bytes);

    const picture = try Picture.read(&reader, std.testing.allocator);
    defer picture.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, bytes[fields.len..], picture.data);
}

/// Expects `Picture.read` to reject `bytes` without allocating anything, for
/// tests only.
fn expectPictureRejected(bytes: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.InvalidBlockLength, Picture.read(&reader, failing.allocator()));
}

test "Picture.read rejects a media type length that no block can hold" {
    // The picture type and a media type length of 0xfffffff0.
    try expectPictureRejected("\x00\x00\x00\x03" ++ "\xff\xff\xff\xf0");
}

test "Picture.read rejects a description length that no block can hold" {
    // The picture type, an empty media type and a description length of 0xfffffff0.
    try expectPictureRejected("\x00\x00\x00\x03" ++ "\x00\x00\x00\x00" ++ "\xff\xff\xff\xf0");
}

test "Picture.read rejects a data length that no block can hold" {
    // Two empty strings, four zero fields and a data length of 0xfffffff0.
    try expectPictureRejected("\x00\x00\x00\x03" ++ @as([24]u8, @splat(0)) ++ "\xff\xff\xff\xf0");
}

test "Picture.read counts every field towards the largest block" {
    // The media type "a", an empty description, four zero fields, and a data
    // length of 2^24-33, which fills the largest block only without the "a".
    var reader: std.Io.Reader = .fixed("\x00\x00\x00\x03" ++ "\x00\x00\x00\x01a" ++ @as([20]u8, @splat(0)) ++ "\x00\xff\xff\xdf");
    // Only the media type may be allocated.
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = 1 });
    try std.testing.expectError(error.InvalidBlockLength, Picture.read(&reader, failing.allocator()));
}

test "Header.write emits the last-block flag, type, and length" {
    var buffer: [4]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try (Header{ .is_last = false, .block_type = .stream_info, .length = 34 }).write(&writer);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x22 }, &buffer);

    writer = .fixed(&buffer);
    try (Header{ .is_last = true, .block_type = .picture, .length = 0x010203 }).write(&writer);
    try std.testing.expectEqualSlices(u8, &.{ 0x86, 0x01, 0x02, 0x03 }, &buffer);
}

test "StreamInfo.write emits the RFC 9639 Section 8.2 layout" {
    const info = StreamInfo{
        .min_block_size = 4096,
        .max_block_size = 4096,
        .min_frame_size = 0x000102,
        .max_frame_size = 0x000304,
        .sample_rate = 44100,
        .channels = 2,
        .bits_per_sample = 16,
        .total_samples = 0x1_2345_6789,
        .md5_signature = @splat(0xaa),
    };
    var buffer: [StreamInfo.body_length]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try info.write(&writer);

    // The 64 packed bits are: sample rate 44100 = 0x0ac44 (20 bits),
    // channels - 1 = 0b001 (3 bits), bits per sample - 1 = 0b01111 (5 bits),
    // total samples 0x123456789 (36 bits).
    const expected = [_]u8{
        0x10, 0x00, 0x10, 0x00, // min and max block size
        0x00, 0x01, 0x02, 0x00, 0x03, 0x04, // min and max frame size
        0x0a, 0xc4, 0x42, 0xf1, 0x23, 0x45, 0x67, 0x89, // packed fields
    } ++ @as([16]u8, @splat(0xaa));
    try std.testing.expectEqualSlices(u8, &expected, &buffer);

    var reader: std.Io.Reader = .fixed(&buffer);
    try std.testing.expectEqual(info, try StreamInfo.read(&reader));
}

test "StreamInfo.write rejects unsupported channel counts and bit depths" {
    var buffer: [StreamInfo.body_length]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const base = StreamInfo{
        .min_block_size = 16,
        .max_block_size = 16,
        .min_frame_size = 0,
        .max_frame_size = 0,
        .sample_rate = 8000,
        .channels = 1,
        .bits_per_sample = 8,
        .total_samples = 0,
        .md5_signature = @splat(0),
    };

    var info = base;
    info.channels = 0;
    try std.testing.expectError(error.InvalidChannelCount, info.write(&writer));
    info.channels = 9;
    try std.testing.expectError(error.InvalidChannelCount, info.write(&writer));
    info = base;
    info.bits_per_sample = 3;
    try std.testing.expectError(error.InvalidBitsPerSample, info.write(&writer));
    info.bits_per_sample = 33;
    try std.testing.expectError(error.InvalidBitsPerSample, info.write(&writer));
}
