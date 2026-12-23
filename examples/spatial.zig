//! Plays through the default output: a hum circles the listener for four seconds, from front to right to back to left,
//! while a blip sounds every second, over music streamed from Ogg Vorbis.

const std = @import("std");
const zound = @import("zound");
const Sdl3 = @import("zound_sdl3");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const format = Sdl3.preferredFormat();
    var mixer: zound.Mixer = try .init(gpa, .{ .sample_rate = format.sample_rate, .channels = format.channels });
    defer mixer.deinit();
    var device: Sdl3 = undefined;
    try device.open(gpa, &mixer);
    defer device.close();

    const hum = try mixer.addClip(try zound.Clip.decode(gpa, @embedFile("orb_hum.wav")));
    const blip = try mixer.addClip(try zound.Clip.decode(gpa, @embedFile("blip.wav")));
    // Streamed: decoded a little ahead by `mixer.update`, never whole.
    const music = try mixer.addStream(try zound.Stream.vorbisSource(gpa, @embedFile("music.ogg")), .{});
    _ = mixer.play(.{ .clip = music, .loop = true, .gain = 0.3 });
    const voice = mixer.play(.{ .clip = hum, .loop = true, .spatial = true, .min_distance = 1, .max_distance = 12 });
    mixer.setListener(.{});

    const steps = 200;
    for (0..steps) |step| {
        const turn = @as(f32, @floatFromInt(step)) / steps * 2 * std.math.pi;
        // Starts straight ahead (-Z) and goes clockwise seen from above: right, behind, left.
        mixer.setPosition(voice, .{ 3 * @sin(turn), 0, -3 * @cos(turn) });
        if (step % 50 == 0) _ = mixer.play(.{ .clip = blip, .gain = 0.6 });
        mixer.update();
        try std.Io.sleep(init.io, .fromMilliseconds(20), .awake);
    }
    if (mixer.underruns(music) > 0) std.log.warn("the music ran dry {d} times", .{mixer.underruns(music)});
}
