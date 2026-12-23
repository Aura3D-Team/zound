//! Sound as float samples in memory, interleaved (L, R, L, R...), nominally in [-1, 1]: decoded from WAV or Ogg
//! Vorbis bytes, or made up.
//!
//! The library reads no files: the app does, or embeds them, so Android's packaged assets work the same.

const Clip = @This();

const std = @import("std");
const vorbis = @import("vorbis.zig");

const log = std.log.scoped(.zound_clip);

samples: []f32,
sample_rate: u32,
channels: u16,

pub const Error = error{
    /// Not WAV or Ogg Vorbis, or a kind of either that is not supported. The reason is in the log.
    InvalidAudio,
} || std.mem.Allocator.Error;

/// WAV (PCM 8, 16, 24 or 32 bits, or float 32 or 64) or Ogg Vorbis, told apart by their first bytes.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Clip {
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE"))
        return decodeWav(allocator, bytes);
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "OggS")) return decodeVorbis(allocator, bytes);
    log.warn("neither WAV nor Ogg Vorbis", .{});
    return error.InvalidAudio;
}

pub fn deinit(self: *Clip, allocator: std.mem.Allocator) void {
    allocator.free(self.samples);
    self.* = undefined;
}

/// Samples per channel.
pub fn frames(self: Clip) usize {
    return if (self.channels == 0) 0 else self.samples.len / self.channels;
}

/// How long it plays.
pub fn seconds(self: Clip) f32 {
    return if (self.sample_rate == 0) 0 else @as(f32, @floatFromInt(self.frames())) / @as(f32, @floatFromInt(self.sample_rate));
}

/// A pure tone, for tests and placeholders.
pub fn sine(allocator: std.mem.Allocator, options: struct {
    frequency: f32 = 440,
    seconds: f32 = 1,
    amplitude: f32 = 0.25,
    sample_rate: u32 = 48000,
    channels: u16 = 1,
}) std.mem.Allocator.Error!Clip {
    const frame_count = framesIn(options.seconds, options.sample_rate);
    const samples = try allocFrames(allocator, frame_count, options.channels);
    for (0..frame_count) |frame| {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(options.sample_rate));
        const value = options.amplitude * @sin(2 * std.math.pi * options.frequency * t);
        @memset(samples[frame * options.channels ..][0..options.channels], value);
    }
    return .{ .samples = samples, .sample_rate = options.sample_rate, .channels = options.channels };
}

/// Silence: what a missing sound can play instead, so it costs quiet rather than a crash.
pub fn silence(allocator: std.mem.Allocator, duration: f32, sample_rate: u32, channels: u16) std.mem.Allocator.Error!Clip {
    const samples = try allocFrames(allocator, framesIn(duration, sample_rate), channels);
    @memset(samples, 0);
    return .{ .samples = samples, .sample_rate = sample_rate, .channels = channels };
}

/// The same sound at another rate, linearly interpolated: done once at load, so playback never resamples.
pub fn resample(self: Clip, allocator: std.mem.Allocator, rate: u32) std.mem.Allocator.Error!Clip {
    const source_frames = self.frames();
    if (rate == self.sample_rate or source_frames == 0) return .{
        .samples = try allocator.dupe(f32, self.samples),
        .sample_rate = self.sample_rate,
        .channels = self.channels,
    };
    const ratio = @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(self.sample_rate));
    const out_frames = framesIn(@as(f64, @floatFromInt(source_frames)) / @as(f64, @floatFromInt(self.sample_rate)), rate);
    const out = try allocFrames(allocator, out_frames, self.channels);
    for (0..out_frames) |frame| {
        const position = @as(f64, @floatFromInt(frame)) / ratio;
        // Inside the source, but for rounding at its end.
        const base = @min(std.math.lossyCast(usize, position), source_frames - 1);
        const next = @min(base + 1, source_frames - 1);
        const t: f32 = @floatCast(position - @as(f64, @floatFromInt(base)));
        for (0..self.channels) |c| {
            const a = self.samples[base * self.channels + c];
            const b = self.samples[next * self.channels + c];
            out[frame * self.channels + c] = a + (b - a) * t;
        }
    }
    return .{ .samples = out, .sample_rate = rate, .channels = self.channels };
}

/// At least one, also for a length that makes no sense.
fn framesIn(duration: f64, sample_rate: u32) usize {
    return @max(1, std.math.lossyCast(usize, duration * @as(f64, @floatFromInt(sample_rate))));
}

fn allocFrames(allocator: std.mem.Allocator, frame_count: usize, channels: u16) std.mem.Allocator.Error![]f32 {
    return allocator.alloc(f32, std.math.mul(usize, frame_count, channels) catch return error.OutOfMemory);
}

/// Whether sound is made at this rate, in Hz. A file that claims 1 Hz would grow by 48000 when it is resampled.
fn isRate(rate: i64) bool {
    return rate >= 1000 and rate <= 768_000;
}

fn decodeWav(allocator: std.mem.Allocator, bytes: []const u8) Error!Clip {
    const pcm = 1;
    const float = 3;
    const extensible = 0xFFFE;
    var format: u16 = 0;
    var channels: u16 = 0;
    var rate: u32 = 0;
    var bits: u16 = 0;
    var data: ?[]const u8 = null;
    var cursor: usize = 12;
    while (cursor + 8 <= bytes.len) {
        const size = std.mem.readInt(u32, bytes[cursor + 4 ..][0..4], .little);
        const body = cursor + 8;
        if (body + size > bytes.len) break;
        const tag = bytes[cursor..][0..4];
        if (std.mem.eql(u8, tag, "fmt ") and size >= 16) {
            format = std.mem.readInt(u16, bytes[body..][0..2], .little);
            channels = std.mem.readInt(u16, bytes[body + 2 ..][0..2], .little);
            rate = std.mem.readInt(u32, bytes[body + 4 ..][0..4], .little);
            bits = std.mem.readInt(u16, bytes[body + 14 ..][0..2], .little);
            // The real format is in the subformat GUID's first two bytes.
            if (format == extensible and size >= 26) format = std.mem.readInt(u16, bytes[body + 24 ..][0..2], .little);
        } else if (std.mem.eql(u8, tag, "data")) {
            data = bytes[body..][0..size];
        }
        cursor = body + size + (size & 1); // chunks are padded to even sizes
    }
    const samples_bytes = data orelse return invalid("a WAV without a data chunk", .{});
    const supported = if (format == float) bits == 32 or bits == 64 else format == pcm and (bits == 8 or bits == 16 or bits == 24 or bits == 32);
    if (!supported or channels == 0 or !isRate(rate)) return invalid("an unsupported WAV: format {d}, {d} bits, {d} channels, {d} Hz", .{ format, bits, channels, rate });
    const sample_size = bits / 8;
    const count = samples_bytes.len / sample_size / channels * channels;
    if (count == 0) return invalid("a WAV with no whole frame", .{});
    const samples = try allocator.alloc(f32, count);
    for (samples, 0..) |*sample, i| {
        const at = samples_bytes[i * sample_size ..];
        sample.* = if (format == float) switch (bits) {
            32 => @bitCast(std.mem.readInt(u32, at[0..4], .little)),
            else => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, at[0..8], .little)))),
        } else switch (bits) {
            8 => (@as(f32, @floatFromInt(at[0])) - 128) / 128,
            16 => @as(f32, @floatFromInt(std.mem.readInt(i16, at[0..2], .little))) / 32768,
            24 => @as(f32, @floatFromInt(std.mem.readInt(i24, at[0..3], .little))) / 8388608,
            else => @as(f32, @floatFromInt(std.mem.readInt(i32, at[0..4], .little))) / 2147483648,
        };
    }
    return .{ .samples = samples, .sample_rate = rate, .channels = channels };
}

fn decodeVorbis(allocator: std.mem.Allocator, bytes: []const u8) Error!Clip {
    var channels: c_int = 0;
    var rate: c_int = 0;
    var decoded: ?[*]i16 = null;
    const len = std.math.cast(c_int, bytes.len) orelse return invalid("an Ogg file over 2 GiB", .{});
    const frame_count = vorbis.stb_vorbis_decode_memory(bytes.ptr, len, &channels, &rate, &decoded);
    defer vorbis.free(decoded);
    if (frame_count <= 0 or channels <= 0 or !isRate(rate) or decoded == null) return invalid("an Ogg Vorbis file that does not decode", .{});
    // Above 0, and stb_vorbis has as many samples in memory already.
    const count: usize = @as(usize, @intCast(frame_count)) * @as(usize, @intCast(channels));
    const samples = try allocator.alloc(f32, count);
    for (samples, decoded.?[0..count]) |*sample, value| sample.* = @as(f32, @floatFromInt(value)) / 32768;
    // Vorbis has at most 255 channels.
    return .{ .samples = samples, .sample_rate = @intCast(rate), .channels = @intCast(channels) };
}

fn invalid(comptime fmt: []const u8, args: anytype) error{InvalidAudio} {
    log.warn(fmt, args);
    return error.InvalidAudio;
}

test "a length that makes no sense gives the shortest clip" {
    for ([_]f32{ -1, 0, std.math.nan(f32) }) |duration| {
        var clip = try silence(std.testing.allocator, duration, 48000, 2);
        defer clip.deinit(std.testing.allocator);
        try std.testing.expectEqual(1, clip.frames());
    }
    try std.testing.expectError(error.OutOfMemory, silence(std.testing.allocator, std.math.inf(f32), 48000, 2));
}

test "a WAV that claims 1 Hz is refused" {
    const wav = "RIFF" ++ "\x28\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++ "\x01\x00\x01\x00" ++
        "\x01\x00\x00\x00" ++ "\x02\x00\x00\x00" ++ "\x02\x00\x10\x00" ++ "data" ++ "\x04\x00\x00\x00" ++ "\x00\x40\x00\xc0";
    try std.testing.expectError(error.InvalidAudio, decode(std.testing.allocator, wav));
}

test "a 16-bit WAV decodes" {
    // RIFF header, fmt chunk (PCM, mono, 8000 Hz, 16 bits), data chunk with two samples.
    const wav = "RIFF" ++ "\x28\x00\x00\x00" ++ "WAVE" ++ "fmt " ++ "\x10\x00\x00\x00" ++ "\x01\x00\x01\x00" ++
        "\x40\x1f\x00\x00" ++ "\x80\x3e\x00\x00" ++ "\x02\x00\x10\x00" ++ "data" ++ "\x04\x00\x00\x00" ++ "\x00\x40\x00\xc0";
    var clip = try decode(std.testing.allocator, wav);
    defer clip.deinit(std.testing.allocator);
    try std.testing.expectEqual(8000, clip.sample_rate);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, -0.5 }, clip.samples);
    var faster = try clip.resample(std.testing.allocator, 16000);
    defer faster.deinit(std.testing.allocator);
    try std.testing.expectEqual(4, faster.samples.len);
}
