//! Sound through SDL3, for apps that already have it (desktop and Android). SDL asks for samples on its audio thread;
//! the callback mixes them into a buffer made in advance, so nothing waits or allocates there.
//!
//! ```zig
//! const format = zound_sdl3.preferredFormat();
//! var mixer: zound.Mixer = try .init(gpa, .{ .sample_rate = format.sample_rate, .channels = format.channels });
//! var device: zound_sdl3 = undefined;
//! try device.open(gpa, &mixer);
//! defer device.close();
//! ```

const Sdl3 = @This();

const std = @import("std");
const zound = @import("zound");
const sdl = @import("sdl");

const log = std.log.scoped(.zound_sdl3);

stream: *sdl.SDL_AudioStream,
mixer: *zound.Mixer,
/// One block of samples for the callback.
buffer: []f32,
allocator: std.mem.Allocator,

const block_frames = 1024;

/// What a device plays: give both to `Mixer.Options`.
pub const Format = struct { sample_rate: u32, channels: u16 };

pub const Error = error{ AudioUnavailable, AudioDeviceFailed } || std.mem.Allocator.Error;

/// What the default output plays natively, to give the mixer. 48 kHz stereo when SDL cannot tell.
pub fn preferredFormat() Format {
    const fallback: Format = .{ .sample_rate = 48000, .channels = 2 };
    if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) return fallback;
    defer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
    var frames: c_int = 0;
    var spec: sdl.SDL_AudioSpec = undefined;
    if (!sdl.SDL_GetAudioDeviceFormat(sdl.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, &frames)) return fallback;
    return .{ .sample_rate = @intCast(@max(spec.freq, 8000)), .channels = @intCast(std.math.clamp(spec.channels, 1, 8)) };
}

/// Opens the default output and starts playing `mixer`. The device must stay where it is until `close`.
pub fn open(self: *Sdl3, allocator: std.mem.Allocator, mixer: *zound.Mixer) Error!void {
    if (!sdl.SDL_InitSubSystem(sdl.SDL_INIT_AUDIO)) {
        log.warn("no audio: {s}", .{sdl.SDL_GetError()});
        return error.AudioUnavailable;
    }
    errdefer sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
    const buffer = try allocator.alloc(f32, block_frames * mixer.channels);
    errdefer allocator.free(buffer);
    const spec: sdl.SDL_AudioSpec = .{ .format = sdl.SDL_AUDIO_F32, .channels = mixer.channels, .freq = @intCast(mixer.sample_rate) };
    self.* = .{ .stream = undefined, .mixer = mixer, .buffer = buffer, .allocator = allocator };
    self.stream = sdl.SDL_OpenAudioDeviceStream(sdl.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, onAudio, self) orelse {
        log.warn("cannot open the audio device: {s}", .{sdl.SDL_GetError()});
        return error.AudioDeviceFailed;
    };
    mixer.setRunning(true);
    _ = sdl.SDL_ResumeAudioStreamDevice(self.stream);
}

/// Stops the callback, after which `mix` is no longer called.
pub fn close(self: *Sdl3) void {
    sdl.SDL_DestroyAudioStream(self.stream);
    self.mixer.setRunning(false);
    self.allocator.free(self.buffer);
    sdl.SDL_QuitSubSystem(sdl.SDL_INIT_AUDIO);
    self.* = undefined;
}

/// SDL's audio thread, asking for `additional` more bytes.
fn onAudio(user_data: ?*anyopaque, stream: ?*sdl.SDL_AudioStream, additional: c_int, _: c_int) callconv(.c) void {
    const self: *Sdl3 = @ptrCast(@alignCast(user_data.?));
    const channels: usize = self.mixer.channels;
    // Whole frames, at least as many as asked for.
    var needed = std.math.divCeil(usize, @intCast(@max(additional, 0)), @sizeOf(f32) * channels) catch unreachable;
    while (needed > 0) {
        const frames = @min(needed, block_frames);
        const block = self.buffer[0 .. frames * channels];
        self.mixer.mix(block);
        _ = sdl.SDL_PutAudioStreamData(stream, block.ptr, @intCast(@sizeOf(f32) * block.len));
        needed -= frames;
    }
}
