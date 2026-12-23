# zound code organization

Names follow [PROJECT_STANDARDS.md](https://github.com/Aura3D-Team/zlinter/blob/main/PROJECT_STANDARDS.md): `PascalCase.zig` is a type, `snake_case.zig` is a namespace.

```
src/
  root.zig          # public face
  Mixer.zig         # voices, clips, listener; `mix` for the audio thread
  Clip.zig          # samples in memory: WAV, Ogg Vorbis, sine, silence, resampling
  Stream.zig        # sound made as it plays: a ring the app fills, Ogg Vorbis and generator sources
  mailbox.zig       # Mailbox(T): latest value from one thread to another, never waiting
  Null.zig          # a device with no hardware: a thread that pulls at playback pace
  vorbis.zig        # the stb_vorbis functions, compiled from c/vorbis.c
  testdata/         # a short Ogg file for the stream test
  device/
    Sdl3.zig        # module zound_sdl3: output through SDL3's audio streams
examples/
  spatial.zig       # a hum circling the listener, over streamed music
```

## Threads

- The app's thread owns the `Mixer`: every call but `mix`. One thread only; there is no lock.
- The audio thread calls `mix`. It reads each voice's latest state from its `Mailbox`, says which voices ended through an atomic serial, and counts blocks in `mix_epoch`.
- A stream's ring is filled by `update` on the app's thread and emptied by `mix`. Each side stores only its own counter. The mixer sets `Stream.in_use` while a voice reads the ring, and `play` restarts a stream only once that flag is clear, so a stream plays one voice at a time.
- A removed clip or stream is freed by `update` two blocks later, when the mixer can no longer be reading it, or at once when no device runs.

## 3D

Distance attenuation between `min_distance` and `max_distance`: `linear` (to silence, the default), `inverse` or `exponential`, with a rolloff. Then equal-power panning against the listener's right. Placed clips should be mono.

## Not here yet

- Other devices than SDL3. [miniaudio](https://miniaud.io) would cover apps without SDL: a device only has to call `Mixer.mix` on its audio thread, as `device/Sdl3.zig` does.
- Doppler and HRTF. Panning is between two speakers.
