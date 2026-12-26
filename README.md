# zound

Sound for games and apps, in Zig. It decodes clips, streams music, mixes voices and places them in 3D. The mixer owns no device and no thread: a device calls `Mixer.mix` on its audio thread, which never waits, locks or allocates.

- **Clips:** WAV (8 to 32 bits, and float) and Ogg Vorbis, resampled once when loaded.
- **Streams:** long music decoded as it plays, or sound your own function generates.
- **Voices:** gain, looping, pause, handles that go stale instead of reaching another sound.
- **3D:** three ways to fade with distance, and panning at constant loudness.
- **Devices:** SDL3, and `Null` for tests and machines without sound. One more is a function that calls `mix`.

It depends on no engine: positions are plain `[3]f32`.

## Example

```zig
const zound = @import("zound");
const Speaker = @import("zound_sdl3");

const format = Speaker.preferredFormat();
var mixer: zound.Mixer = try .init(gpa, .{ .sample_rate = format.sample_rate, .channels = format.channels });
defer mixer.deinit();
var speaker: Speaker = undefined;
try speaker.open(gpa, &mixer);
defer speaker.close();

const hum = try mixer.addClip(try .decode(gpa, @embedFile("hum.wav")));
const voice = mixer.play(.{ .clip = hum, .loop = true, .spatial = true, .position = .{ 3, 0, 0 } });
const music = try mixer.addStream(try zound.Stream.vorbisSource(gpa, @embedFile("music.ogg")), .{});
_ = mixer.play(.{ .clip = music, .loop = true, .gain = 0.3 });

// Each frame:
mixer.setListener(.{ .position = eye, .forward = forward });
mixer.setPosition(voice, orb);
mixer.update(); // refills the streams
```

## Use it

```sh
zig fetch --save git+https://github.com/Aura3D-Team/zound
```

```zig
// build.zig
const zound = b.dependency("zound", .{ .target = target, .optimize = optimize, .device = .sdl3 });
exe.root_module.addImport("zound", zound.module("zound"));
exe.root_module.addImport("zound_sdl3", zound.module("zound_sdl3"));
```

## Build

Needs Zig 0.17.1, and SDL3 for sound. Ogg Vorbis is read by [stb_vorbis](https://github.com/nothings/stb), so an app links libc.

| Command | |
|---|---|
| `zig build run` | a hum circling the listener over music |
| `zig build test` | unit tests |
| `zig build test-leaks` | the tests again, with each allocation failing in turn: nothing may leak or crash |
| `zig build docs` | API documentation, in `zig-out/docs` |
| `zig build lint` | check the code against the standard. `-- --fix` formats it |
| `-Dtarget=x86_64-windows-gnu`, `aarch64-macos`, `wasm32-wasi` | cross-compiles, tests included |
| `-Dtarget=aarch64-linux-android --libc <file>` | the same. The file says where the NDK has its libc: `zig libc` prints an example |
| `-Ddevice=sdl3` or `-Ddevice=none` | with or without `zound_sdl3`, on the SDL3 installed here (pkg-config `sdl3`). Native builds default to `sdl3` |

`SDL_AUDIO_DRIVER=disk` writes what would play to `sdlaudio.raw` (float, interleaved), to check the output without speakers.

## More

- [docs/LAYOUT.md](docs/LAYOUT.md): how the code is organized, and what runs on which thread
- [CHANGELOG.md](CHANGELOG.md)
- [PROJECT_STANDARDS.md](https://github.com/Aura3D-Team/zlinter/blob/main/PROJECT_STANDARDS.md): conventions of the code, in zlinter

Licensed under [Apache-2.0](LICENSE).
