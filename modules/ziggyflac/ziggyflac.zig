//! `ziggyflac` is the high-level layer of ziggyflac: `Flac(T)` reads a whole
//! FLAC stream into floating point samples and writes them back. It builds on
//! `flacontainer`, which parses and writes the raw container without
//! interpreting the audio.
const std = @import("std");
const stream = @import("./ziggyflac/stream.zig");
const encoder = @import("./ziggyflac/encoder.zig");

/// Reconstructs the samples of one subframe: predictors and wasted bits
/// (RFC 9639 Section 9.2).
pub const subframe = @import("./ziggyflac/subframe.zig");
/// Undoes interchannel decorrelation: left/side, right/side, and mid/side
/// (RFC 9639 Section 4.2).
pub const channel = @import("./ziggyflac/channel.zig");
/// A whole FLAC stream in memory, with `read` and `write`.
pub const Flac = @import("./ziggyflac/flac.zig").Flac;
/// How `Flac(T).write` codes each subframe.
pub const SubframeMode = encoder.SubframeMode;
/// Which STREAMINFO values `Flac(T).write` fills in.
pub const StreamInfoMode = encoder.StreamInfoMode;

test {
    std.testing.refAllDecls(subframe);
    std.testing.refAllDecls(channel);
    std.testing.refAllDecls(stream);
    std.testing.refAllDecls(encoder);
    std.testing.refAllDecls(Flac(f32));
    std.testing.refAllDecls(Flac(f64));
    _ = @import("./ziggyflac/flac_test.zig");
}
