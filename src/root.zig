//! zound: sound for Aura3D apps, and any other. Decodes clips, streams music, mixes voices, places them in 3D. The
//! mixer has no device: `Null` plays nowhere, and the optional module `zound_sdl3` plays through SDL3.
//!
//! No dependency on zvkpu, zender or zui: positions are plain `[3]f32`.

/// Of this package, as its `build.zig.zon` says.
pub const version = @import("build_options").zound_version;

pub const Mixer = @import("Mixer.zig");
pub const Clip = @import("Clip.zig");
pub const Stream = @import("Stream.zig");
pub const Null = @import("Null.zig");
pub const Mailbox = @import("mailbox.zig").Mailbox;

test {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    _ = @import("mailbox.zig");
}
