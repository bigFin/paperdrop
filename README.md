# paperdrop

A standalone MilkDrop visualizer for Wayland. It uses Zig 0.15.2,
libprojectM 4.1.8, and desktop OpenGL 3.3 Core through EGL. Licensed
GPL-3.0-only.

## Run

~~~sh
nix build .
./result/bin/paperdrop --test-beat
./result/bin/paperdrop --output DP-1 --screensaver --dismiss-on-input --audio
./result/bin/paperdrop --beat-clock --bundled-preset 25-holo-tunnel.milk \
  --deck-b-bundled 26-orbital-rings.milk --blend-mode beat-crossfade
./result/bin/paperdrop --list-bundled-presets
./result/bin/paperdrop --list-bundled-presets-json
./result/bin/paperdrop --list-bundled-presets-json --mood cyber
./result/bin/paperdrop --cycle-seconds 30 --mood ambient --test-beat
./result/bin/paperdrop --beat-clock --cycle-bars 8 --cycle-deck-b \
  --deck-b-bundled 26-orbital-rings.milk --blend-mode beat-crossfade
./result/bin/paperdrop --bundled-preset 10-aurora-warp.milk \
  --deck-b-bundled 07-kaleido-lotus.milk --blend-mode screen \
  --test-beat --export-still-png preview.png
./result/bin/paperdrop --mashup-seed 42 --test-beat --export-still-png mashup.png
./result/bin/paperdrop --mashup-seed 42 --export-mashup mashup.milk
./result/bin/paperdrop --preview-live --bundled-preset 10-aurora-warp.milk \
  --deck-b-bundled 07-kaleido-lotus.milk --blend-mode beat-crossfade \
  --bloom 0.6 --test-beat --frames 6 > preview.rgba-stream
~~~

The default is a click-through wallpaper across all Wayland outputs. Use
`--output NAME` to select one, or `--screensaver` to cover the selected
outputs. `--dismiss-on-input` closes the overlay on keyboard or pointer activity.
The overlay is not a screen locker. Live display needs a compositor with
wlr-layer-shell. Still export uses surfaceless EGL (tested with Mesa) and does
not require a display. Its defaults are 1280×720 and 30 frames at 60 FPS.

## Audio and presets

- Silent mode never contacts PipeWire. `--test-beat` uses a deterministic 124 BPM
  stereo beat without capturing anything. Presets may still use their own
  real-time animation or randomness, so complete PNGs need not be bit-identical.
- `--audio` opts into capture and uses the desktop sink monitor by default.
  Install PipeWire's `pw-record` and WirePlumber's `wpctl` on your `PATH` to use it;
  the Nix wrapper does not install or start either service. If the sink cannot
  be resolved or goes away, the visualizer continues without audio, never with
  a fallback microphone. To record the default source, explicitly opt in with
  `--audio --audio-source mic`.
- `--beat-clock [PORT]` opens a loopback-only UDP receiver on `127.0.0.1`
  (default port `41920`, valid ports `1024..65535`) for `PAPERBEAT/1` transport
  clock packets (`PAPERBEAT/1 <bpm> <beat_pos> <quantum> <playing:0|1> <ts_ns> [source]`
  or the matching JSON object `{"v":1,"bpm":...,"beat":...,"quantum":...,"playing":true,"ts_ns":...}`).
  While locked, it synthesizes phase-locked low-end kick/beat PCM bursts for
  libprojectM and drives dual-deck `beat-crossfade` on exact bar and beat
  downbeats without opening PipeWire when `--audio` is omitted, or blends
  cleanly with live capture when `--audio` is also active. If packets stop for
  two seconds, the clock fades smoothly over 250 ms back to silence or live
  audio. `--beat-clock` cannot be combined with `--render-frames`,
  `--test-beat`, or `--export-mashup`.
- The 48 bundled starters are original GPL-3.0-only presets. Paperdrop looks
  in `PAPERDROP_PRESETS_DIR` if set, otherwise in `../share/paperdrop/presets`
  relative to the executable, then in `./presets`. `--list-bundled-presets`
  must be used alone. It prints the selectable `.milk` basenames in sorted
  order to stdout and exits without starting graphics or audio.
  `--list-bundled-presets-json` prints a JSON array of
  `{"index": N, "name": "...", "mood": "..."}` entries classified into
  `ambient`, `geometric`, `psychedelic`, `cyber`, `organic`, or `minimal`.
  You can combine it with `--mood TAG` to print only the matching entries
  while keeping their original catalog `index`, `name`, and `mood`.
  The bundled catalog only accepts regular files, not symlinks.
- Use `--mood TAG` (`ambient`, `cyber`, `geometric`, `minimal`, `organic`, or
  `psychedelic`) to limit playlist rotation and auto-cycling to presets with
  that mood tag. For `--preset-dir`, mood is inferred from the filename;
  unclassified names are ambient. A playlist with no matches fails to start.
  It cannot be combined with a fixed Deck A selection such as
  `--bundled-preset`, `--preset`, `--mashup`, `--mashup-dir`, or
  `--mashup-seed`.
- Use `--bundled-preset FILENAME` to fix Deck A and `--deck-b-bundled FILENAME`
  to fix Deck B, without passing full paths. Each selector takes a basename
  ending in `.milk`, without path separators, `..`, or control characters.
  Use `--preset PATH` or `--deck-b PATH` for files outside the bundle. With no
  Deck A selection, Paperdrop cycles through the bundled presets. To cycle a
  different directory, use `--preset-dir DIR`. The default interval is 30
  seconds; set `--preset-duration` to change it.
- In live wallpaper mode, use `--cycle-seconds 5..86400` to rotate Deck A
  smoothly through the active playlist on a wall-clock interval using
  projectM's transition blend across all selected outputs. Alternatively, pass
  `--beat-clock [PORT] --cycle-bars 1..64` to rotate smoothly on `PAPERBEAT/1`
  bar boundaries while the transport clock is locked and playing. Add
  `--cycle-deck-b` to make the decks take turns, starting with Deck A. Deck A
  rotates through its playlist and Deck B through the bundled catalog (filtered
  by `--mood` if set). Each skips the other deck's current preset; if no new
  preset is available, that deck stays put. This requires `--cycle-seconds` or
  `--cycle-bars` and either a Deck B selector or `--live-control`. When Deck B
  is off, only Deck A rotates. `--cycle-seconds` and `--cycle-bars` cannot be combined with
  each other, with `--preset-duration`, with a fixed Deck A preset or mashup,
  or with offline export and preview modes. When omitted, existing behavior is
  unchanged.
- `--mashup motion.milk,overlays.milk,warp.milk,comp.milk` takes each domain
  from its named file. `--mashup-seed 42` picks the four sources reproducibly
  from the sorted bundled catalog; they may repeat. Add `--mashup-dir DIR`
  to use a different catalog, or use `--mashup-dir DIR` alone for a random
  mashup. Deck A takes only one source option; Deck B stays fixed.
  Add `--export-mashup PATH` to save the splice as a `.milk` file without
  starting graphics or audio. It atomically replaces a regular file and
  rejects directories, symlinks, and special files.
- `--blend-mode` selects one of 14 dual-deck modes: `mix`, `add`, `screen`,
  `multiply`, `difference`, `luma-key`, `wipe`, `radial-split`,
  `beat-crossfade`, `spiral-wipe`, `luma-mask`, `kaleido-merge`, `wave-wipe`,
  or `ring-burst`. Blend weight defaults to 0.5 with Deck B, otherwise 0.
  `luma-key` keys Deck B by its own highlights, while `luma-mask` keys Deck B
  cleanly through Deck A's dark regions while keeping Deck A's luminous
  foreground on top. In `radial-split`, Deck A is inside a circle that shrinks
  as weight moves toward Deck B. `beat-crossfade` uses PCM energy to animate
  the mix, locks to exact bar and beat downbeats when `--beat-clock` is active,
  and uses the weight alone when silent. `spiral-wipe` sweeps an animated
  spiral across the frame, `kaleido-merge` alternates Deck A and Deck B across
  symmetric angular kaleidoscope wedges, `wave-wipe` separates the decks along
  a smooth sinusoidal traveling wave boundary, and `ring-burst` alternates the
  decks across concentric beat-pulsing radial rings.
  Use `--mirror horizontal|vertical|quad` to fold the image across one or both
  axes and `--bloom 0..1` to add glow around highlights. Use `--vignette 0..1`
  to darken the edges and `--chromatic 0..1` for beat-sensitive color separation.
  Both default to zero. Mirror, bloom, vignette, chromatic,
  kaleidoscope, and color grade work with either one or two decks.

## Headless live preview

`--preview-live` uses the same headless compositor as PNG export, without a
Wayland connection or PipeWire capture. It runs silently by default or uses
`--test-beat`. The default size is 384×216 at 24 FPS. Use `--width`, `--height`,
and `--fps 1..60` to override it.

Stdout starts with `paperdrop-live/1 <width> <height> rgba8\n`, followed by
`width * height * 4` raw bytes per frame in top-to-bottom row order. There
are no separators between frames. Logs go to stderr. `--frames N` stops after
exactly N frames; without it, close the read end or send SIGINT or SIGTERM to
stop. If stopped during a write, discard any incomplete final frame.

## Offline WAV-synced frames

`--render-frames WxH` renders as fast as the machine allows, without a
Wayland connection or PipeWire capture. Set `--fps` from 1 to 240 (default
60). Use `--audio-wav PATH` for mono or stereo PCM16 or IEEE float32 WAV
audio. Without a WAV, set `--duration SECONDS`; the renderer is silent
unless you add `--test-beat`. With a WAV, `--duration` overrides its length:
shorter renders stop early and longer renders pad with silence. A partial
final video frame is rounded up to a whole frame.

Stdout starts with `paperdrop-render/1 <width> <height> <fps> <total_frames> rgba8\n`
followed by top-to-bottom RGBA8 frames with no separators. Use `--raw-rgba`
to omit the header when piping to an encoder. Logs go to stderr. Closing
the pipe exits cleanly. The compositor uses `frame / fps` for its time and
the WAV peak for each frame; libprojectM still owns timing inside its
individual presets.

~~~sh
paperdrop --render-frames 320x180 --fps 30 --audio-wav kick.wav --raw-rgba \
  --bundled-preset 19-everforest-canopy.milk --deck-b-bundled 23-golden-spiral.milk \
  --blend-mode beat-crossfade |
  ffmpeg -f rawvideo -pixel_format rgba -video_size 320x180 -framerate 30 -i - \
    -i kick.wav -c:v libx264 -pix_fmt yuv420p -c:a aac kick.mp4
~~~

## Managed Wayland control

Pass an inherited writable descriptor >=3 via `--status-fd FD`. The engine emits
`READY\n` after the first real buffer on each selected output,
`WAITING_FOR_OUTPUT\n` if no selected output is present, and best-effort
`ERROR <name>\n` on a fatal runtime failure. Status is only available in
Wayland mode. ProjectM preset-switch failure callbacks also go to stderr.

Add `--live-control` to read UTF-8 commands from stdin, one line at a time
(up to 4096 bytes before the newline). Keep the status pipe drained: for
each command with a decimal sequence token the engine writes `OK <seq>\n`
or `ERR <seq> <reason>\n` there. Start sending after `READY` or
`WAITING_FOR_OUTPUT`. Close stdin to stop the process cleanly. Paperdrop drains
pending commands and replies after stdin closes. If the status pipe stays
blocked for two seconds during that drain, Paperdrop exits anyway.

| Command | Effect |
| --- | --- |
| `FX 1 bloom=0.7 mirror=quad` | Update only the named controls. The keys are `blend`, `weight`, `kaleido`, `mirror`, `bloom`, `vignette`, `chromatic`, `hue`, `sat`, `bright`, and `beat`. Values use the same ranges and modes as the corresponding flags. An invalid update changes nothing. |
| `BLEND 5 kaleido-merge` | Hot-swap the dual-deck blend mode (`mix`, `add`, `screen`, `multiply`, `difference`, `luma-key`, `wipe`, `radial-split`, `beat-crossfade`, `spiral-wipe`, `luma-mask`, `kaleido-merge`, `wave-wipe`, or `ring-burst`) in place without restarting decks, surfaces, or audio, keeping the current blend weight and post-FX. |
| `NEXT 2` / `PREV 3` | Soft-switch Deck A around the active playlist. A single selected preset or startup mashup returns `NoPlaylist`. |
| `MASHUP 4 99` | Soft-switch Deck A to a four-way splice from the pinned bundled catalog or the active `--mashup-dir`, seeded with an unsigned 64-bit decimal. This keeps the playlist position if one is active. |
| `PRESET 10 23-golden-spiral.milk` | Soft-switch Deck A to a basename from the pinned bundled catalog. If that catalog is the active playlist, the new preset becomes the playlist position. |
| `DECK_B 11 19-everforest-canopy.milk` / `DECK_B 13 off` | Load or replace a bundled preset on Deck B, or stop compositing Deck B. This keeps the current `FX` settings, including blend mode and weight. |

Commands keep the Wayland surfaces, projectM decks, and audio capture running.
If the selected output is absent, a preset command records the selection for
when the output returns; shader compilation still requires a renderable output.
If a mood-filtered playlist has just one preset, the next automatic Deck A turn
restores it after a manual `PRESET` or `MASHUP`, unless Deck B is using it.

## Development

~~~sh
nix develop -c zig build test
nix build .
nix flake check
# Requires sway, swaymsg, grim, wtype, ImageMagick, strace, ffmpeg, ffprobe and dbus-run-session on PATH.
dbus-run-session -- python3 tests/verify.py ./result/bin/paperdrop /tmp/opencode/paperdrop-evidence
~~~

Optional audio routing check (needs PipeWire and WirePlumber tools on your
`PATH`). It uses private daemons and virtual nodes, not physical audio devices.

~~~sh
dbus-run-session -- python3 tests/verify-pipewire.py ./result/bin/paperdrop
~~~

The Sway fixture also checks helper lifetime and both audio modes for every
starter. To exercise the EGL fallback and layer-close races on demand, build
and enable the fixture-only fault shim:

~~~sh
nix develop -c sh -c 'cc -shared -fPIC $(pkg-config --cflags egl wayland-client projectM-4) -o /tmp/paperdrop-faults.so tests/runtime_faults.c -ldl'
PAPERDROP_TEST_SHIM=/tmp/paperdrop-faults.so dbus-run-session -- python3 tests/verify.py ./result/bin/paperdrop /tmp/paperdrop-fault-evidence
~~~
