//! Mixes clips into float samples: voices with gain, panning and 3D placement. It owns no device: a device (or a test)
//! calls `mix` on its audio thread, and the app calls everything else from one thread of its own.
//!
//! ```zig
//! var mixer: zound.Mixer = try .init(gpa, .{ .sample_rate = 48000 });
//! defer mixer.deinit();
//! const blip = try mixer.addClip(try zound.Clip.decode(gpa, @embedFile("blip.wav")));
//! _ = mixer.play(.{ .clip = blip, .gain = 0.8 });
//! // each frame:
//! mixer.setListener(.{ .position = eye, .forward = forward });
//! mixer.update();
//! ```
//!
//! The audio thread never waits, locks or allocates: each voice slot passes its latest state through a `Mailbox`, and
//! the mixer says which voices ended through an atomic. A clip that is removed is freed two blocks later, once the
//! mixer can no longer be reading it.
//!
//! Long music is better streamed: `addStream` takes a `Stream.Source` and gives a clip handle like any other, played
//! by one voice at a time. `update` refills the streams, so call it every frame.

const Mixer = @This();

const std = @import("std");
const Clip = @import("Clip.zig");
const Stream = @import("Stream.zig");
const Mailbox = @import("mailbox.zig").Mailbox;

const log = std.log.scoped(.zound_mixer);

allocator: std.mem.Allocator,
sample_rate: u32,
channels: u16,
clips: std.ArrayList(ClipSlot),
/// What the app wants, owned by its thread.
voices: []Voice,
/// What is playing, owned by the audio thread: the cursors that advance.
mix_voices: []Voice,
links: []Link,
listener_mail: Mailbox(Ears),
listener: Listener,
mix_ears: Ears,
master: std.atomic.Value(f32),
/// Counts finished blocks. A clip removed at epoch e is unread from e + 2.
mix_epoch: std.atomic.Value(u32),
/// Whether a device calls `mix`. Without one, removed clips are freed at once.
is_running: std.atomic.Value(bool),
next_serial: u32,

/// What the device plays, and how much at once.
pub const Options = struct {
    /// What the device plays. Clips are resampled to it when added.
    sample_rate: u32 = 48000,
    channels: u16 = 2,
    /// Sounds that can play at once. One more is dropped, not an error: cutting off one already heard would be worse.
    max_voices: u16 = 32,
};

/// A clip or a stream the mixer holds. Stale once it is removed.
pub const ClipHandle = enum(u32) { none = 0, _ };
/// One playing instance of a clip. Stale once it ends or is stopped, and never matches the voice that takes its slot.
pub const VoiceHandle = enum(u32) { none = 0, _ };

/// The ears, usually the camera.
pub const Listener = struct {
    position: [3]f32 = .{ 0, 0, 0 },
    forward: [3]f32 = .{ 0, 0, -1 },
    up: [3]f32 = .{ 0, 1, 0 },
};

/// How a placed sound fades with distance, between `min_distance` (full) and `max_distance`.
pub const Attenuation = enum {
    /// Down to silence at `max_distance`, so far voices can be skipped: the default.
    linear,
    /// `min / (min + rolloff * (d - min))`, as OpenAL's inverse distance, held at `max_distance`.
    inverse,
    /// `(d / min) ^ -rolloff`, held at `max_distance`.
    exponential,
};

/// What `play` starts.
pub const Source = struct {
    clip: ClipHandle,
    /// Back to the start at the end, instead of ending.
    loop: bool = false,
    /// Before the master volume. 1 is unchanged.
    gain: f32 = 1,
    /// Placed in the world: attenuated by distance and panned by direction. Off for music and UI sounds. Placed clips
    /// should be mono: a point has one signal, and direction comes from the panning.
    spatial: bool = false,
    position: [3]f32 = .{ 0, 0, 0 },
    min_distance: f32 = 1,
    max_distance: f32 = 100,
    attenuation: Attenuation = .linear,
    rolloff: f32 = 1,
};

const ClipSlot = struct {
    clip: ?*Clip = null,
    /// Instead of `clip`, for a streamed sound.
    stream: ?*Stream = null,
    /// The voice that last played the stream, and the first epoch where `Stream.in_use` tells whether the mixer took
    /// it: before that, a block may be about to.
    stream_voice: VoiceHandle = .none,
    stream_settled: u32 = 0,
    generation: u16 = 1,
    /// Removed, and freed once the mixer passed `free_after`.
    is_retired: bool = false,
    free_after: u32 = 0,
};

const State = enum(u8) { free, playing, paused };

const Voice = struct {
    clip: ClipHandle = .none,
    /// Looked up at `play`, so the mixer never reads `clips`.
    data: ?*const Clip = null,
    /// Instead of `data`: read from the ring, which only the mixer empties while `in_use` says so.
    stream: ?*Stream = null,
    /// In frames. Clips are at the device's rate, so it is an integer.
    cursor: usize = 0,
    state: State = .free,
    source: Source = .{ .clip = .none },
    generation: u16 = 0,
    /// One more for each `play`, echoed back by the mixer when the voice ends.
    serial: u32 = 0,
};

/// The listener and its right, precomputed by the app's thread.
const Ears = struct { listener: Listener = .{}, right: [3]f32 = .{ 1, 0, 0 } };

/// The app's thread to the audio thread, for one voice slot.
const Link = struct {
    commands: Mailbox(Voice) = .{},
    /// The serial of the latest voice the mixer saw end in this slot.
    finished: std.atomic.Value(u32) = .init(0),
};

pub fn init(allocator: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Mixer {
    const voices = try allocator.alloc(Voice, options.max_voices);
    errdefer allocator.free(voices);
    const mix_voices = try allocator.alloc(Voice, options.max_voices);
    errdefer allocator.free(mix_voices);
    const links = try allocator.alloc(Link, options.max_voices);
    @memset(voices, .{});
    @memset(mix_voices, .{});
    @memset(links, .{});
    return .{
        .allocator = allocator,
        .sample_rate = options.sample_rate,
        .channels = @max(options.channels, 1),
        .clips = .empty,
        .voices = voices,
        .mix_voices = mix_voices,
        .links = links,
        .listener_mail = .{},
        .listener = .{},
        .mix_ears = .{},
        .master = .init(1),
        .mix_epoch = .init(0),
        .is_running = .init(false),
        .next_serial = 0,
    };
}

/// The device must be stopped: nothing may call `mix` any more.
pub fn deinit(self: *Mixer) void {
    for (self.clips.items) |slot| {
        if (slot.clip) |clip| self.destroyClip(clip);
        if (slot.stream) |stream| self.destroyStream(stream);
    }
    self.clips.deinit(self.allocator);
    self.allocator.free(self.links);
    self.allocator.free(self.mix_voices);
    self.allocator.free(self.voices);
    self.* = undefined;
}

/// Takes `clip`, which must come from the mixer's allocator, resampled to the device's rate now. Returns `.none`
/// only when out of memory, after freeing the clip.
pub fn addClip(self: *Mixer, clip: Clip) std.mem.Allocator.Error!ClipHandle {
    var owned = clip;
    defer owned.deinit(self.allocator);
    const stored = try self.allocator.create(Clip);
    errdefer self.allocator.destroy(stored);
    stored.* = try owned.resample(self.allocator, self.sample_rate);
    errdefer stored.deinit(self.allocator);

    const index = try self.freeSlot();
    const slot = &self.clips.items[index];
    slot.clip = stored;
    return @fromBackingInt(@intCast(pack(index, slot.generation)));
}

/// Takes `source` and streams it: decoded as it plays, a little ahead, by `update`. Played like a clip, but by one
/// voice at a time; `play` gives `.none` while it is busy. The source is freed when the stream is removed, or with the
/// mixer, and also when this fails.
pub fn addStream(self: *Mixer, source: Stream.Source, options: Stream.Options) std.mem.Allocator.Error!ClipHandle {
    errdefer source.vtable.deinit(source.context, self.allocator);
    // First, so nothing fails once the stream exists.
    const index = try self.freeSlot();
    const stream = try self.allocator.create(Stream);
    errdefer self.allocator.destroy(stream);
    stream.* = try .init(self.allocator, source, self.sample_rate, options);
    const slot = &self.clips.items[index];
    slot.stream = stream;
    return @fromBackingInt(@intCast(pack(index, slot.generation)));
}

/// How often a stream ran dry before its end: `update` came too late, or the buffer is too short.
pub fn underruns(self: *const Mixer, handle: ClipHandle) u32 {
    const index = self.clipIndex(handle) orelse return 0;
    const stream = self.clips.items[index].stream orelse return 0;
    return stream.underruns.load(.monotonic);
}

fn freeSlot(self: *Mixer) std.mem.Allocator.Error!usize {
    for (self.clips.items, 0..) |slot, i| {
        if (slot.clip == null and slot.stream == null and !slot.is_retired) return i;
    }
    if (self.clips.items.len >= std.math.maxInt(u16)) return error.OutOfMemory;
    try self.clips.append(self.allocator, .{});
    return self.clips.items.len - 1;
}

/// Stops the clip's voices; its samples are freed once the mixer cannot be reading them.
pub fn removeClip(self: *Mixer, handle: ClipHandle) void {
    const index = self.clipIndex(handle) orelse return;
    for (self.voices, 0..) |*voice, i| {
        if (voice.clip == handle and voice.state != .free) {
            voice.state = .free;
            self.links[i].commands.publish(voice.*);
        }
    }
    const slot = &self.clips.items[index];
    slot.generation = nextGeneration(slot.generation);
    slot.is_retired = true;
    slot.free_after = self.mix_epoch.load(.acquire) +% 2;
    self.reclaim();
}

/// Starts a voice. `.none` when the clip is gone or every voice is busy: the sound is dropped.
pub fn play(self: *Mixer, source: Source) VoiceHandle {
    const index = self.clipIndex(source.clip) orelse return .none;
    const slot = &self.clips.items[index];
    const data = slot.clip;
    const stream = slot.stream;
    if (stream) |playing| {
        // One position, so one voice: and the ring can start over only once the mixer let go of it.
        const is_taken = !self.hasPassed(slot.stream_settled) or playing.in_use.load(.acquire);
        if (self.voiceIndex(slot.stream_voice) != null or is_taken) {
            log.debug("a stream already playing was played again: dropped", .{});
            return .none;
        }
    }
    for (self.voices, self.links, 0..) |*voice, *link, i| {
        if (voice.state != .free and link.finished.load(.acquire) != voice.serial) continue;
        if (stream) |playing| {
            playing.restart();
            playing.loop = source.loop;
            playing.fill();
        }
        self.next_serial +%= 1;
        voice.* = .{
            .clip = source.clip,
            .data = data,
            .stream = stream,
            .state = .playing,
            .source = source,
            .generation = nextGeneration(voice.generation),
            .serial = self.next_serial,
        };
        link.commands.publish(voice.*);
        const handle: VoiceHandle = @fromBackingInt(@intCast(pack(i, voice.generation)));
        if (stream != null) {
            slot.stream_voice = handle;
            slot.stream_settled = self.mix_epoch.load(.acquire) +% 2;
        }
        return handle;
    }
    log.debug("every voice is busy: a sound is dropped", .{});
    return .none;
}

/// Ends the voice from the next block on. Nothing happens when it ended already, as for the calls below.
pub fn stop(self: *Mixer, handle: VoiceHandle) void {
    self.change(handle, struct {
        fn apply(voice: *Voice) void {
            voice.state = .free;
        }
    }.apply);
}

/// Ends every voice, such as when a level goes.
pub fn stopAll(self: *Mixer) void {
    for (self.voices, self.links) |*voice, *link| {
        if (voice.state == .free) continue;
        voice.state = .free;
        link.commands.publish(voice.*);
    }
}

/// Holds the voice where it is, until `unpause`. It keeps its slot.
pub fn pause(self: *Mixer, handle: VoiceHandle) void {
    const i = self.voiceIndex(handle) orelse return;
    if (self.voices[i].state != .playing) return;
    self.voices[i].state = .paused;
    self.links[i].commands.publish(self.voices[i]);
}

/// Goes on from where `pause` stopped.
pub fn unpause(self: *Mixer, handle: VoiceHandle) void {
    const i = self.voiceIndex(handle) orelse return;
    if (self.voices[i].state != .paused) return;
    self.voices[i].state = .playing;
    self.links[i].commands.publish(self.voices[i]);
}

/// False once the voice ended, was stopped, or is paused.
pub fn isPlaying(self: *const Mixer, handle: VoiceHandle) bool {
    const i = self.voiceIndex(handle) orelse return false;
    return self.voices[i].state == .playing;
}

/// Whether `pause` holds it.
pub fn isPaused(self: *const Mixer, handle: VoiceHandle) bool {
    const i = self.voiceIndex(handle) orelse return false;
    return self.voices[i].state == .paused;
}

/// See `Source.gain`. Heard from the next block.
pub fn setGain(self: *Mixer, handle: VoiceHandle, gain: f32) void {
    const i = self.voiceIndex(handle) orelse return;
    self.voices[i].source.gain = gain;
    self.links[i].commands.publish(self.voices[i]);
}

/// Moves a placed sound. Heard from the next block.
pub fn setPosition(self: *Mixer, handle: VoiceHandle, position: [3]f32) void {
    const i = self.voiceIndex(handle) orelse return;
    self.voices[i].source.position = position;
    self.links[i].commands.publish(self.voices[i]);
}

/// A looping voice told not to loop ends at its clip's end.
pub fn setLooping(self: *Mixer, handle: VoiceHandle, loop: bool) void {
    const i = self.voiceIndex(handle) orelse return;
    self.voices[i].source.loop = loop;
    if (self.voices[i].stream) |stream| stream.loop = loop;
    self.links[i].commands.publish(self.voices[i]);
}

/// Moves the ears. Heard from the next block.
pub fn setListener(self: *Mixer, listener: Listener) void {
    self.listener = listener;
    self.listener_mail.publish(.{ .listener = listener, .right = rightOf(listener) });
}

/// Applied last, to everything. Clamped to [0, 1].
pub fn setMasterVolume(self: *Mixer, volume: f32) void {
    self.master.store(std.math.clamp(volume, 0, 1), .release);
}

/// As `setMasterVolume` last set it. 1 at first.
pub fn masterVolume(self: *const Mixer) f32 {
    return self.master.load(.acquire);
}

/// Voices playing or paused.
pub fn activeVoices(self: *const Mixer) u32 {
    var count: u32 = 0;
    for (0..self.voices.len) |i| {
        if (self.isLive(i)) count += 1;
    }
    return count;
}

/// Refills the streams and frees removed clips the mixer is done with. Call it once a frame: a stream whose ring
/// empties before the next call breaks up.
pub fn update(self: *Mixer) void {
    for (self.clips.items) |slot| {
        if (slot.is_retired) continue;
        if (slot.stream) |stream| stream.fill();
    }
    self.reclaim();
}

/// Called by a device when it starts and stops calling `mix`.
pub fn setRunning(self: *Mixer, running: bool) void {
    self.is_running.store(running, .release);
}

/// Fills `out` with the next block: `out.len / channels` frames, interleaved. Audio thread only: never waits, locks
/// or allocates.
pub fn mix(self: *Mixer, out: []f32) void {
    @memset(out, 0);
    const master = self.master.load(.acquire);
    if (self.listener_mail.consume()) |ears| self.mix_ears = ears;
    for (self.mix_voices, self.links) |*voice, *link| {
        const command = link.commands.consume() orelse continue;
        const is_restart = command.serial != voice.serial;
        const cursor = voice.cursor;
        const has_ended = voice.state == .free and !is_restart;
        const old_stream = voice.stream;
        voice.* = command;
        if (!is_restart) voice.cursor = cursor;
        if (has_ended) voice.state = .free;
        if (old_stream) |stream| {
            if (is_restart or voice.state == .free) stream.in_use.store(false, .release);
        }
        if (voice.stream) |stream| {
            if (voice.state != .free) stream.in_use.store(true, .release);
        }
    }

    const out_channels = self.channels;
    const out_frames = out.len / out_channels;
    for (self.mix_voices) |*voice| {
        if (voice.state != .playing) continue;
        const placed: Gains = if (voice.source.spatial) spatialGains(voice.source, self.mix_ears) else .{};
        const gain = voice.source.gain * master;
        const gains: Gains = .{ .left = placed.left * gain, .right = placed.right * gain, .other = placed.other * gain };

        var frame: usize = 0;
        if (voice.stream) |stream| {
            for (stream.peek(out_frames)) |part| {
                mixFrames(out[frame * out_channels ..], part, stream.channels, out_channels, gains);
                frame += part.len / stream.channels;
            }
            stream.consume(frame);
            if (frame < out_frames) {
                if (stream.isDrained()) voice.state = .free else _ = stream.underruns.fetchAdd(1, .monotonic);
            }
            continue;
        }
        const clip = voice.data orelse {
            voice.state = .free;
            continue;
        };
        const clip_frames = clip.frames();
        while (frame < out_frames) {
            if (voice.cursor >= clip_frames) {
                if (!voice.source.loop or clip_frames == 0) {
                    voice.state = .free;
                    break;
                }
                voice.cursor = 0;
            }
            const count = @min(out_frames - frame, clip_frames - voice.cursor);
            const part = clip.samples[voice.cursor * clip.channels ..][0 .. count * clip.channels];
            mixFrames(out[frame * out_channels ..], part, clip.channels, out_channels, gains);
            voice.cursor += count;
            frame += count;
        }
    }
    for (out) |*sample| sample.* = if (std.math.isNan(sample.*)) 0 else std.math.clamp(sample.*, -1, 1);
    for (self.mix_voices, self.links) |*voice, *link| {
        if (voice.state != .free) continue;
        if (voice.stream) |stream| stream.in_use.store(false, .release);
        voice.stream = null;
        link.finished.store(voice.serial, .release);
    }
    _ = self.mix_epoch.fetchAdd(1, .release);
}

/// `other` is for mono output and for channels past the first two.
const Gains = struct { left: f32 = 1, right: f32 = 1, other: f32 = 1 };

/// Adds interleaved frames of `channels` samples to `out`: mono to every channel, stereo left and right.
fn mixFrames(out: []f32, frames: []const f32, channels: u16, out_channels: u16, gains: Gains) void {
    if (gains.other <= 0) return;
    var done: usize = 0;
    if (out_channels == 2 and channels <= 2) {
        // The usual case, eight frames at once.
        const lanes = 16;
        const gain: @Vector(lanes, f32) = std.simd.repeat(lanes, [2]f32{ gains.left, gains.right });
        while ((done + lanes / 2) * channels <= frames.len) : (done += lanes / 2) {
            const target = out[done * 2 ..][0..lanes];
            const source: @Vector(lanes, f32) = if (channels == 2) frames[done * 2 ..][0..lanes].* else mono: {
                const half: @Vector(lanes / 2, f32) = frames[done..][0 .. lanes / 2].*;
                break :mono std.simd.interlace(.{ half, half });
            };
            target.* = @as(@Vector(lanes, f32), target.*) + source * gain;
        }
    }
    for (done..frames.len / channels) |frame| {
        const target = out[frame * out_channels ..][0..out_channels];
        for (target, 0..) |*sample, channel| {
            const source_channel = @min(channel, channels - 1);
            const gain = if (channel >= 2 or out_channels == 1) gains.other else if (channel == 0) gains.left else gains.right;
            sample.* += frames[frame * channels + source_channel] * gain;
        }
    }
}

/// Distance attenuation and equal-power panning: the gains follow a quarter circle, so the loudness stays the same as
/// a sound sweeps from left to right, where a straight crossfade would dip in the middle.
fn spatialGains(source: Source, ears: Ears) Gains {
    const offset = sub(source.position, ears.listener.position);
    const distance = @sqrt(dot(offset, offset));
    const near = @max(source.min_distance, 1e-4);
    const far = @max(source.max_distance, near);
    const clamped = std.math.clamp(distance, near, far);
    const attenuation: f32 = switch (source.attenuation) {
        .linear => if (far == near) 1 else 1 - (clamped - near) / (far - near),
        .inverse => near / (near + source.rolloff * (clamped - near)),
        .exponential => std.math.pow(f32, clamped / near, -source.rolloff),
    };
    var pan: f32 = 0;
    if (distance > 1e-4) pan = std.math.clamp(dot(offset, ears.right) / distance, -1, 1);
    const angle = (pan + 1) * 0.25 * std.math.pi;
    return .{ .left = @cos(angle) * attenuation, .right = @sin(angle) * attenuation, .other = attenuation };
}

fn rightOf(listener: Listener) [3]f32 {
    const f = listener.forward;
    const u = listener.up;
    const r: [3]f32 = .{ f[1] * u[2] - f[2] * u[1], f[2] * u[0] - f[0] * u[2], f[0] * u[1] - f[1] * u[0] };
    const len = @sqrt(dot(r, r));
    return if (len > 1e-6) .{ r[0] / len, r[1] / len, r[2] / len } else .{ 1, 0, 0 };
}

/// Whether the mixer finished the block that makes `epoch`. Without a device no block is ever in progress.
fn hasPassed(self: *const Mixer, epoch: u32) bool {
    if (!self.is_running.load(.acquire)) return true;
    // Wrapping: the counter may have started over in between.
    return @as(i32, @bitCast(self.mix_epoch.load(.acquire) -% epoch)) >= 0;
}

fn reclaim(self: *Mixer) void {
    for (self.clips.items) |*slot| {
        if (!slot.is_retired or !self.hasPassed(slot.free_after)) continue;
        if (slot.clip) |clip| self.destroyClip(clip);
        if (slot.stream) |stream| self.destroyStream(stream);
        slot.clip = null;
        slot.stream = null;
        slot.stream_voice = .none;
        slot.is_retired = false;
    }
}

fn destroyClip(self: *Mixer, clip: *Clip) void {
    clip.deinit(self.allocator);
    self.allocator.destroy(clip);
}

fn destroyStream(self: *Mixer, stream: *Stream) void {
    stream.deinit(self.allocator);
    self.allocator.destroy(stream);
}

fn change(self: *Mixer, handle: VoiceHandle, comptime apply: fn (*Voice) void) void {
    const i = self.voiceIndex(handle) orelse return;
    apply(&self.voices[i]);
    self.links[i].commands.publish(self.voices[i]);
}

fn isLive(self: *const Mixer, i: usize) bool {
    const voice = &self.voices[i];
    return voice.state != .free and self.links[i].finished.load(.acquire) != voice.serial;
}

fn voiceIndex(self: *const Mixer, handle: VoiceHandle) ?usize {
    const index, const generation = unpack(@backingInt(handle)) orelse return null;
    if (index >= self.voices.len or self.voices[index].generation != generation) return null;
    return if (self.isLive(index)) index else null;
}

fn clipIndex(self: *const Mixer, handle: ClipHandle) ?usize {
    const index, const generation = unpack(@backingInt(handle)) orelse return null;
    if (index >= self.clips.items.len) return null;
    const slot = self.clips.items[index];
    const is_held = slot.clip != null or slot.stream != null;
    return if (slot.generation == generation and is_held and !slot.is_retired) index else null;
}

/// Slot + 1 in the low half, so 0 is never a handle; the generation in the high half.
fn pack(index: usize, generation: u16) u32 {
    return @as(u32, generation) << 16 | @as(u32, @intCast(index + 1));
}

fn unpack(value: u32) ?struct { usize, u16 } {
    const low: u16 = @truncate(value);
    if (low == 0) return null;
    return .{ low - 1, @intCast(value >> 16) };
}

fn nextGeneration(generation: u16) u16 {
    return if (generation == std.math.maxInt(u16)) 1 else generation + 1;
}

fn sub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

test "a placed sound pans toward its side and fades" {
    const allocator = std.testing.allocator;
    var mixer: Mixer = try .init(allocator, .{ .sample_rate = 8000, .channels = 2, .max_voices = 2 });
    defer mixer.deinit();
    // A constant signal makes the gains easy to read.
    const samples = try allocator.alloc(f32, 64);
    @memset(samples, 0.5);
    const clip = try mixer.addClip(.{ .samples = samples, .sample_rate = 8000, .channels = 1 });
    const voice = mixer.play(.{ .clip = clip, .spatial = true, .position = .{ 5, 0, 0 }, .max_distance = 10, .loop = true });
    var out: [16]f32 = undefined;
    mixer.mix(&out);
    try std.testing.expect(out[1] > out[0]); // right louder: the listener faces -Z, so +X is its right
    // Distance 5 of 1 to 10 keeps 1 - 4/9 of the level; fully right, the right channel gets all of it.
    try std.testing.expectApproxEqAbs(0.5 * (1.0 - 4.0 / 9.0), out[1], 1e-5);

    mixer.stop(voice);
    mixer.mix(&out);
    try std.testing.expect(!mixer.isPlaying(voice));
    try std.testing.expectEqual(0, out[0]);
    mixer.removeClip(clip);
    try std.testing.expectEqual(.none, mixer.play(.{ .clip = clip }));
}

test "a placed sound fades on mono and surround outputs too" {
    const allocator = std.testing.allocator;
    for ([_]u16{ 1, 6 }) |channels| {
        var mixer: Mixer = try .init(allocator, .{ .sample_rate = 8000, .channels = channels, .max_voices = 1 });
        defer mixer.deinit();
        const samples = try allocator.alloc(f32, 8);
        @memset(samples, 0.5);
        const clip = try mixer.addClip(.{ .samples = samples, .sample_rate = 8000, .channels = 1 });
        _ = mixer.play(.{ .clip = clip, .spatial = true, .position = .{ 0, 0, -5.5 }, .max_distance = 10 });
        var out: [8 * 6]f32 = undefined;
        mixer.mix(out[0 .. 8 * @as(usize, channels)]);
        try std.testing.expectApproxEqAbs(0.25, out[channels - 1], 1e-5);
    }
}

test "every frame is mixed, whatever the block's size and the channels" {
    for ([_][2]u16{ .{ 1, 2 }, .{ 2, 2 }, .{ 1, 1 }, .{ 2, 6 } }) |counts| {
        const channels, const out_channels = counts;
        var mixer: Mixer = try .init(std.testing.allocator, .{ .channels = out_channels });
        defer mixer.deinit();
        const samples = try std.testing.allocator.alloc(f32, 21 * @as(usize, channels));
        for (samples, 1..) |*sample, i| sample.* = @as(f32, @floatFromInt(i)) / 64;
        const clip = try mixer.addClip(.{ .samples = samples, .channels = channels, .sample_rate = mixer.sample_rate });
        _ = mixer.play(.{ .clip = clip });
        // 13 frames, then the 8 left and silence.
        var out: [26 * 6]f32 = undefined;
        for (0..2) |block| mixer.mix(out[block * 13 * out_channels ..][0 .. 13 * @as(usize, out_channels)]);
        for (0..26) |frame| for (0..out_channels) |channel| {
            const index = frame * channels + @min(channel, channels - 1);
            const expected: f32 = if (frame < 21) @as(f32, @floatFromInt(index + 1)) / 64 else 0;
            try std.testing.expectEqual(expected, out[frame * out_channels + channel]);
        };
    }
}

test "a voice that ends frees its slot" {
    const allocator = std.testing.allocator;
    var mixer: Mixer = try .init(allocator, .{ .sample_rate = 8000, .channels = 1, .max_voices = 1 });
    defer mixer.deinit();
    const clip = try mixer.addClip(try Clip.silence(allocator, 0.001, 8000, 1));
    const first = mixer.play(.{ .clip = clip });
    try std.testing.expectEqual(.none, mixer.play(.{ .clip = clip }));
    var out: [64]f32 = undefined;
    mixer.mix(&out);
    try std.testing.expect(!mixer.isPlaying(first));
    try std.testing.expect(mixer.play(.{ .clip = clip }) != .none);
}

test "a streamed sound plays once at a time, and again after it ends" {
    const allocator = std.testing.allocator;
    var mixer: Mixer = try .init(allocator, .{ .sample_rate = 8000, .channels = 2, .max_voices = 2 });
    defer mixer.deinit();
    const Ramp = struct {
        next: usize = 0,
        fn generate(self: *@This(), out: []f32) usize {
            const made = @min(out.len, 100 - @min(self.next, 100));
            for (out[0..made], self.next..) |*sample, i| sample.* = @as(f32, @floatFromInt(i)) / 1000;
            self.next += made;
            return made;
        }
    };
    var ramp: Ramp = .{};
    const music = try mixer.addStream(Stream.generatorSource(Ramp, &ramp, Ramp.generate, 8000, 1), .{});
    const voice = mixer.play(.{ .clip = music });
    try std.testing.expect(voice != .none);
    try std.testing.expectEqual(.none, mixer.play(.{ .clip = music }));

    var out: [2 * 64]f32 = undefined;
    mixer.mix(&out);
    // Mono to both sides, in order.
    try std.testing.expectEqual(@as(f32, 0.005), out[10]);
    try std.testing.expectEqual(out[10], out[11]);
    mixer.mix(&out);
    // 100 frames: 64 in the first block, 36 in the second, then silence and the end.
    try std.testing.expectEqual(@as(f32, 0.099), out[2 * 35]);
    try std.testing.expectEqual(0, out[2 * 36]);
    try std.testing.expect(!mixer.isPlaying(voice));
    try std.testing.expectEqual(0, mixer.underruns(music));

    ramp.next = 0;
    const again = mixer.play(.{ .clip = music });
    try std.testing.expect(again != .none);

    // Stopped before a running mixer looked: a block may be taking the voice right now, so the stream is still busy.
    mixer.setRunning(true);
    mixer.stop(again);
    ramp.next = 0;
    const third = mixer.play(.{ .clip = music });
    mixer.stop(third);
    try std.testing.expectEqual(.none, mixer.play(.{ .clip = music }));
    mixer.mix(&out);
    mixer.mix(&out);
    try std.testing.expect(mixer.play(.{ .clip = music }) != .none);
    mixer.setRunning(false);
    mixer.removeClip(music);
}
