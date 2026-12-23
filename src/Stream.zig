//! Sound made while it plays: long music decoded a little at a time, or samples a function generates. The app's
//! thread fills a ring (in `Mixer.update`), and the audio thread empties it. Neither waits for the other: when the
//! ring runs dry the voice plays silence for that block, and `underruns` counts it.
//!
//! A stream is played by one voice at a time, because it has one position. For a sound heard many times at once, decode
//! it whole with `Clip`.

const Stream = @This();

const std = @import("std");
const vorbis = @import("vorbis.zig");

const log = std.log.scoped(.zound_stream);

source: Source,
/// Frames at the device's rate, `channels` samples each. Its length in frames is a power of two.
ring: []f32,
channels: u16,
/// Frames written and read since the start. Only the app's thread stores `written`, only the audio thread `read`.
written: std.atomic.Value(usize),
read: std.atomic.Value(usize),
/// Set by the app's thread once the source ended and its last frame is in the ring.
is_ended: std.atomic.Value(bool),
/// Set by the audio thread while a voice reads the ring. The app's thread restarts the stream only when it is clear.
in_use: std.atomic.Value(bool),
/// Blocks the audio thread found the ring empty before the end. Rises when `update` is called too rarely.
underruns: std.atomic.Value(u32),
/// Whether the source starts over at its end. Owned by the app's thread.
loop: bool,
resampler: Resampler,

/// Where the samples come from. Called on the app's thread only, so it may allocate, read files and take its time.
pub const Source = struct {
    context: *anyopaque,
    vtable: *const VTable,
    sample_rate: u32,
    channels: u16,

    /// What a source does. `context` is its own.
    pub const VTable = struct {
        /// Fills `out` with up to `out.len / channels` frames, interleaved. Fewer means the source ended.
        read: *const fn (context: *anyopaque, out: []f32) usize,
        /// Back to the first frame. False when the source cannot, and so cannot loop either.
        rewind: *const fn (context: *anyopaque) bool,
        /// Frees the source when the stream goes.
        deinit: *const fn (context: *anyopaque, allocator: std.mem.Allocator) void,
    };
};

/// How the stream is buffered.
pub const Options = struct {
    /// How far ahead the ring holds sound. `Mixer.update` must come at least this often, or the sound breaks up.
    buffer_seconds: f32 = 0.5,
};

/// Takes `source`, unless this fails: then the caller still has it. Most use `Mixer.addStream`, which calls this.
pub fn init(allocator: std.mem.Allocator, source: Source, device_rate: u32, options: Options) std.mem.Allocator.Error!Stream {
    const wanted: usize = @intFromFloat(@max(options.buffer_seconds, 0.01) * @as(f32, @floatFromInt(device_rate)));
    const frames = std.math.ceilPowerOfTwo(usize, @max(wanted, 256)) catch return error.OutOfMemory;
    const channels = @max(source.channels, 1);
    const ring = try allocator.alloc(f32, frames * channels);
    errdefer allocator.free(ring);
    return .{
        .source = source,
        .ring = ring,
        .channels = channels,
        .written = .init(0),
        .read = .init(0),
        .is_ended = .init(false),
        .in_use = .init(false),
        .underruns = .init(0),
        .loop = false,
        .resampler = try .init(allocator, source.sample_rate, device_rate, channels),
    };
}

pub fn deinit(self: *Stream, allocator: std.mem.Allocator) void {
    self.source.vtable.deinit(self.source.context, allocator);
    self.resampler.deinit(allocator);
    allocator.free(self.ring);
    self.* = undefined;
}

fn capacity(self: *const Stream) usize {
    return self.ring.len / self.channels;
}

/// Back to the start, with an empty ring. App's thread only, and only while no voice plays the stream.
pub fn restart(self: *Stream) void {
    if (!self.source.vtable.rewind(self.source.context)) log.warn("a stream that cannot rewind plays on from where it was", .{});
    self.resampler.reset();
    self.written.store(0, .release);
    self.read.store(0, .release);
    self.is_ended.store(false, .release);
}

/// Tops the ring up. App's thread only.
pub fn fill(self: *Stream) void {
    if (self.is_ended.load(.acquire)) return;
    const size = self.capacity();
    var written = self.written.load(.monotonic);
    // A source that rewinds but then gives nothing would spin here: one rewind per frame made.
    var has_rewound = false;
    while (true) {
        const free = size - (written - self.read.load(.acquire));
        if (free == 0) return;
        // Up to the end of the ring, so the frames are contiguous.
        const at = written & (size - 1);
        const span = @min(free, size - at);
        const made = self.resampler.produce(self.source, self.ring[at * self.channels ..][0 .. span * self.channels]);
        written += made;
        self.written.store(written, .release);
        if (made > 0) has_rewound = false;
        if (made == span) continue;
        if (self.loop and !has_rewound and self.source.vtable.rewind(self.source.context)) {
            self.resampler.reset();
            has_rewound = true;
            continue;
        }
        self.is_ended.store(true, .release);
        return;
    }
}

/// Takes up to `frames` frames for the audio thread: the slices are in the ring, and stay valid until `consume`.
/// Two slices because the frames may wrap around its end.
pub fn peek(self: *const Stream, frames: usize) [2][]const f32 {
    const size = self.capacity();
    const read = self.read.load(.monotonic);
    const available = @min(frames, self.written.load(.acquire) - read);
    const at = read & (size - 1);
    const first = @min(available, size - at);
    return .{
        self.ring[at * self.channels ..][0 .. first * self.channels],
        self.ring[0 .. (available - first) * self.channels],
    };
}

/// Gives `frames` frames back to the app's thread. Audio thread only.
pub fn consume(self: *Stream, frames: usize) void {
    _ = self.read.fetchAdd(frames, .release);
}

/// Whether the source ended and the audio thread took its last frame.
pub fn isDrained(self: *const Stream) bool {
    return self.is_ended.load(.acquire) and self.read.load(.monotonic) == self.written.load(.acquire);
}

/// Linear interpolation from the source's rate to the device's, across reads: it keeps the frame it last stood on.
const Resampler = struct {
    /// Source frames, the first being the one carried over from the last read.
    buffer: []f32,
    /// Frames in `buffer`.
    len: usize,
    /// In source frames, from the start of `buffer`.
    position: f64,
    step: f64,
    channels: u16,
    is_source_ended: bool,

    const block = 1024;

    fn init(allocator: std.mem.Allocator, from: u32, to: u32, channels: u16) std.mem.Allocator.Error!Resampler {
        return .{
            .buffer = try allocator.alloc(f32, (block + 1) * channels),
            .len = 0,
            .position = 0,
            .step = @as(f64, @floatFromInt(@max(from, 1))) / @as(f64, @floatFromInt(@max(to, 1))),
            .channels = channels,
            .is_source_ended = false,
        };
    }

    fn deinit(self: *Resampler, allocator: std.mem.Allocator) void {
        allocator.free(self.buffer);
    }

    fn reset(self: *Resampler) void {
        self.len = 0;
        self.position = 0;
        self.is_source_ended = false;
    }

    /// Fills `out` with device frames; fewer than asked when the source ended.
    fn produce(self: *Resampler, source: Source, out: []f32) usize {
        const c = self.channels;
        const wanted = out.len / c;
        var made: usize = 0;
        while (made < wanted) {
            var base: usize = @intFromFloat(self.position);
            // Needs the frame at `base` and the one after it. At the very end, the last frame stands alone.
            while (base + 1 >= self.len and !self.is_source_ended) {
                self.refill(source);
                base = @intFromFloat(self.position);
            }
            if (base >= self.len) break;
            const next = @min(base + 1, self.len - 1);
            const t: f32 = @floatCast(self.position - @as(f64, @floatFromInt(base)));
            for (0..c) |channel| {
                const a = self.buffer[base * c + channel];
                const b = self.buffer[next * c + channel];
                out[made * c + channel] = a + (b - a) * t;
            }
            made += 1;
            self.position += self.step;
        }
        return made;
    }

    /// Keeps the frame under `position`, drops the ones before it, and reads more after it.
    fn refill(self: *Resampler, source: Source) void {
        const c = self.channels;
        const keep_from: usize = @min(@as(usize, @intFromFloat(self.position)), self.len);
        const kept = self.len - keep_from;
        std.mem.copyForwards(f32, self.buffer[0 .. kept * c], self.buffer[keep_from * c .. self.len * c]);
        self.position -= @floatFromInt(keep_from);
        const space = self.buffer[kept * c ..];
        const got = source.vtable.read(source.context, space[0 .. space.len / c * c]);
        self.len = kept + got;
        if (got == 0) self.is_source_ended = true;
    }
};

/// Ogg Vorbis decoded as it plays. `bytes` must outlive the stream: embed them, or keep the file's contents.
pub fn vorbisSource(allocator: std.mem.Allocator, bytes: []const u8) error{ InvalidAudio, OutOfMemory }!Source {
    const len = std.math.cast(c_int, bytes.len) orelse return error.InvalidAudio;
    var failure: c_int = 0;
    const decoder = vorbis.stb_vorbis_open_memory(bytes.ptr, len, &failure, null) orelse {
        log.warn("an Ogg Vorbis file that does not open: stb_vorbis error {d}", .{failure});
        return error.InvalidAudio;
    };
    errdefer vorbis.stb_vorbis_close(decoder);
    const info = vorbis.stb_vorbis_get_info(decoder);
    if (info.channels <= 0 or info.sample_rate == 0) return error.InvalidAudio;
    const state = try allocator.create(Vorbis);
    state.* = .{ .decoder = decoder, .channels = @intCast(info.channels) };
    return .{
        .context = state,
        .vtable = &Vorbis.vtable,
        .sample_rate = info.sample_rate,
        .channels = @intCast(info.channels),
    };
}

const Vorbis = struct {
    decoder: *vorbis.Decoder,
    channels: c_int,

    const vtable: Source.VTable = .{ .read = read, .rewind = rewind, .deinit = deinitVorbis };

    fn read(context: *anyopaque, out: []f32) usize {
        const self: *Vorbis = @ptrCast(@alignCast(context));
        var done: usize = 0;
        const c: usize = @intCast(self.channels);
        // stb_vorbis returns at most one Vorbis frame per call; keep going until `out` is full or the file ends.
        while (done * c < out.len) {
            const rest = out[done * c ..];
            const count = std.math.cast(c_int, rest.len) orelse std.math.maxInt(c_int);
            const got = vorbis.stb_vorbis_get_samples_float_interleaved(self.decoder, self.channels, rest.ptr, count);
            if (got <= 0) break;
            done += @intCast(got);
        }
        return done;
    }

    fn rewind(context: *anyopaque) bool {
        const self: *Vorbis = @ptrCast(@alignCast(context));
        return vorbis.stb_vorbis_seek_start(self.decoder) != 0;
    }

    fn deinitVorbis(context: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *Vorbis = @ptrCast(@alignCast(context));
        vorbis.stb_vorbis_close(self.decoder);
        allocator.destroy(self);
    }
};

/// Samples a function makes as they are needed: synthesizers, procedural sound, or a decoder of the app's own.
/// `generate(context, out)` fills `out` (interleaved, `channels` per frame) and returns the frames made; fewer than
/// asked ends the sound. Rewinding is left to the generator: it is not asked to.
pub fn generatorSource(
    comptime Context: type,
    context: *Context,
    comptime generate: fn (context: *Context, out: []f32) usize,
    sample_rate: u32,
    channels: u16,
) Source {
    const Wrapper = struct {
        fn read(erased: *anyopaque, out: []f32) usize {
            return generate(@ptrCast(@alignCast(erased)), out);
        }
        fn rewind(_: *anyopaque) bool {
            return true;
        }
        fn keep(_: *anyopaque, _: std.mem.Allocator) void {}
        const vtable: Source.VTable = .{ .read = read, .rewind = rewind, .deinit = keep };
    };
    return .{ .context = context, .vtable = &Wrapper.vtable, .sample_rate = sample_rate, .channels = channels };
}

const Counter = struct {
    next: f32 = 0,
    limit: f32,

    fn generate(self: *Counter, out: []f32) usize {
        var made: usize = 0;
        for (out) |*sample| {
            if (self.next >= self.limit) break;
            sample.* = self.next;
            self.next += 1;
            made += 1;
        }
        return made;
    }
};

test "a stream at the device's rate passes its samples through the ring in order" {
    const allocator = std.testing.allocator;
    var counter: Counter = .{ .limit = 1000 };
    var stream: Stream = try .init(allocator, generatorSource(Counter, &counter, Counter.generate, 8000, 1), 8000, .{ .buffer_seconds = 0.032 });
    defer stream.deinit(allocator);
    try std.testing.expectEqual(256, stream.capacity());
    var expected: f32 = 0;
    while (!stream.isDrained()) {
        stream.fill();
        const parts = stream.peek(100);
        for (parts) |part| for (part) |sample| {
            try std.testing.expectEqual(expected, sample);
            expected += 1;
        };
        stream.consume(parts[0].len + parts[1].len);
    }
    try std.testing.expectEqual(1000, expected);
}

test "Ogg Vorbis streams at another rate" {
    const allocator = std.testing.allocator;
    const bytes = @embedFile("testdata/sine441.ogg");
    const source = try vorbisSource(allocator, bytes);
    var stream: Stream = stream: {
        errdefer source.vtable.deinit(source.context, allocator);
        break :stream try .init(allocator, source, 44100, .{});
    };
    defer stream.deinit(allocator);
    try std.testing.expectEqual(1, stream.channels);
    var frames: usize = 0;
    var peak: f32 = 0;
    // Counts the upward zero crossings: 441 Hz for half a second is about 220, at any rate.
    var crossings: usize = 0;
    var last: f32 = 0;
    while (!stream.isDrained()) {
        stream.fill();
        const parts = stream.peek(512);
        for (parts) |part| for (part) |sample| {
            peak = @max(peak, @abs(sample));
            if (last < 0 and sample >= 0) crossings += 1;
            last = sample;
        };
        frames += parts[0].len + parts[1].len;
        stream.consume(parts[0].len + parts[1].len);
    }
    // Half a second at 44.1 kHz, give or take the encoder's padding.
    try std.testing.expect(frames > 21000 and frames < 23500);
    // ffmpeg's sine source is at an eighth of full scale.
    try std.testing.expectApproxEqAbs(0.125, peak, 0.02);
    try std.testing.expect(crossings > 210 and crossings < 230);
}

test "a looping stream starts over" {
    const allocator = std.testing.allocator;
    const Ten = struct {
        counter: Counter = .{ .limit = 10 },
        fn read(context: *anyopaque, out: []f32) usize {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.counter.generate(out);
        }
        fn rewind(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.counter.next = 0;
            return true;
        }
        fn keep(_: *anyopaque, _: std.mem.Allocator) void {}
        const vtable: Source.VTable = .{ .read = read, .rewind = rewind, .deinit = keep };
    };
    var ten: Ten = .{};
    var stream: Stream = try .init(allocator, .{ .context = &ten, .vtable = &Ten.vtable, .sample_rate = 8000, .channels = 1 }, 8000, .{ .buffer_seconds = 0.032 });
    defer stream.deinit(allocator);
    stream.loop = true;
    stream.fill();
    try std.testing.expect(!stream.isDrained());
    const parts = stream.peek(25);
    try std.testing.expectEqual(25, parts[0].len);
    for (parts[0], 0..) |sample, i| try std.testing.expectEqual(@as(f32, @floatFromInt(i % 10)), sample);
}
