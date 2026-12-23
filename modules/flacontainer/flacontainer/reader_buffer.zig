//! The buffer check shared by the `read` functions of `flacontainer`.
const std = @import("std");

/// Returns `error.ReaderBufferTooSmall` if the buffer of `reader` holds fewer
/// than `len` bytes. A `std.Io.Reader` asserts that its buffer can hold what is
/// asked for, so a `read` function calls this before it asks.
///
/// A `std.Io.Reader.fixed` reader is always accepted: its buffer holds its whole
/// input, and it returns `error.EndOfStream` instead of asserting, which is kept
/// for short input.
pub fn check(reader: *const std.Io.Reader, len: usize) error{ReaderBufferTooSmall}!void {
    if (reader.buffer.len < len and reader.vtable != std.Io.Reader.fixed("").vtable) {
        return error.ReaderBufferTooSmall;
    }
}
