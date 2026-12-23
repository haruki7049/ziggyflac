//! Reading of the length-prefixed fields of a metadata block, whose lengths
//! must not be trusted with memory (RFC 9639 Section 11).
const std = @import("std");

/// Returns how many bytes `reader` can still give, up to `max`.
///
/// Only a `std.Io.Reader.Limited`, such as the one `Stream.read` reads a block
/// body through, is known to hold less than `max`.
pub fn bytesLeft(reader: *std.Io.Reader, max: u32) u32 {
    var empty: std.Io.Reader = .fixed("");
    if (reader.vtable != empty.limited(.nothing, &.{}).interface.vtable) return max;
    const limited: *std.Io.Reader.Limited = @alignCast(@fieldParentPtr("interface", reader));
    return @intCast(@min(max, @backingInt(limited.remaining) +| reader.bufferedLen()));
}

/// Reads `length` bytes into a new slice, which the caller owns.
///
/// Unlike `std.Io.Reader.readAlloc`, the slice grows as the bytes arrive, so a
/// `length` that the input does not back up allocates little.
pub fn readAlloc(
    reader: *std.Io.Reader,
    allocator: std.mem.Allocator,
    length: usize,
) std.Io.Reader.ReadAllocError![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    while (bytes.items.len < length) {
        const step = @min(length - bytes.items.len, 4096);
        try reader.readSliceAll(try bytes.addManyAsSlice(allocator, step));
    }
    return bytes.toOwnedSlice(allocator);
}
