//! The message of STREAMINFO's MD5 signature, shared by the encoder and the
//! decoder. Nothing here is part of the public API.
const std = @import("std");

/// Feeds `channels`, planar samples of equal length, to `hasher` as RFC 9639
/// Section 8.2 defines the message of the MD5 signature: every sample of every
/// channel, interleaved sample by sample, each as a signed little-endian
/// integer sign-extended to a whole number of bytes. Calls with consecutive
/// parts of a stream hash the same message as one call with the whole stream.
pub fn update(hasher: *std.crypto.hash.Md5, channels: []const []const i64, bits_per_sample: u6) void {
    const bytes_per_sample: usize = (@as(usize, bits_per_sample) + 7) / 8;

    var buffer: [4096]u8 = undefined;
    var used: usize = 0;
    for (0..channels[0].len) |index| {
        for (channels) |channel| {
            if (used + bytes_per_sample > buffer.len) {
                hasher.update(buffer[0..used]);
                used = 0;
            }
            // `i64` is sign-extended, so its low bytes are the sample's
            // two's complement at any width.
            const bits: u64 = @bitCast(channel[index]);
            for (0..bytes_per_sample) |byte| {
                buffer[used] = @truncate(bits >> @intCast(8 * byte));
                used += 1;
            }
        }
    }
    hasher.update(buffer[0..used]);
}
