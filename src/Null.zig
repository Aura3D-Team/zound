//! A device with no hardware: a thread that calls `Mixer.mix` at the pace of real playback and throws the samples
//! away. For tests, CI and machines without sound, where every other call still works.

const Null = @This();

const std = @import("std");
const Mixer = @import("Mixer.zig");

mixer: *Mixer,
io: std.Io,
buffer: []f32,
thread: ?std.Thread,
is_stopping: std.atomic.Value(bool),
allocator: std.mem.Allocator,

/// How much it pulls at once.
pub const block_frames = 512;

/// Starts pulling. `mixer` must outlive the device, and the device must stay where it is until `stop`.
pub fn start(self: *Null, allocator: std.mem.Allocator, io: std.Io, mixer: *Mixer) !void {
    self.* = .{
        .mixer = mixer,
        .io = io,
        .buffer = try allocator.alloc(f32, block_frames * mixer.channels),
        .thread = null,
        .is_stopping = .init(false),
        .allocator = allocator,
    };
    errdefer allocator.free(self.buffer);
    mixer.setRunning(true);
    errdefer mixer.setRunning(false);
    self.thread = try std.Thread.spawn(.{}, run, .{self});
}

/// Waits for the thread, after which `mix` is no longer called.
pub fn stop(self: *Null) void {
    self.is_stopping.store(true, .release);
    if (self.thread) |thread| thread.join();
    self.mixer.setRunning(false);
    self.allocator.free(self.buffer);
    self.* = undefined;
}

fn run(self: *Null) void {
    const block_ns = block_frames * std.time.ns_per_s / self.mixer.sample_rate;
    while (!self.is_stopping.load(.acquire)) {
        self.mixer.mix(self.buffer);
        std.Io.sleep(self.io, .fromNanoseconds(block_ns), .awake) catch return;
    }
}
