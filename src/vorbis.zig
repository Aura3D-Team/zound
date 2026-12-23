//! The stb_vorbis functions `Clip` and `Stream` call, compiled from `c/vorbis.c`. Declared by hand: translating the source
//! would need the target's libc headers, which Zig cannot reach for Android.

/// Decodes a whole file into interleaved 16-bit samples, allocated with malloc. Returns the frames per channel, or a
/// negative number on failure.
pub extern fn stb_vorbis_decode_memory(
    data: [*]const u8,
    len: c_int,
    channels: *c_int,
    sample_rate: *c_int,
    output: *?[*]i16,
) c_int;

pub extern fn free(pointer: ?*anyopaque) void;

/// One file being decoded, a little at a time.
pub const Decoder = opaque {};

/// `stb_vorbis_info`: sizes are in bytes, and only the first two matter here.
pub const Info = extern struct {
    sample_rate: c_uint,
    channels: c_int,
    setup_memory_required: c_uint,
    setup_temp_memory_required: c_uint,
    temp_memory_required: c_uint,
    max_frame_size: c_int,
};

/// Opens a whole file in memory, which must outlive the decoder. Null on failure, with the reason in `failure`.
pub extern fn stb_vorbis_open_memory(data: [*]const u8, len: c_int, failure: *c_int, alloc: ?*const anyopaque) ?*Decoder;
pub extern fn stb_vorbis_get_info(decoder: *Decoder) Info;
pub extern fn stb_vorbis_close(decoder: *Decoder) void;
/// Nonzero on success.
pub extern fn stb_vorbis_seek_start(decoder: *Decoder) c_int;
/// Fills up to `count` floats, interleaved for `channels`. Returns the frames per channel; 0 at the end.
pub extern fn stb_vorbis_get_samples_float_interleaved(decoder: *Decoder, channels: c_int, buffer: [*]f32, count: c_int) c_int;
