# paperdrop

A standalone MilkDrop visualizer for Wayland. It uses Zig 0.15.2,
libprojectM 4.1.8, and desktop OpenGL 3.3 Core through EGL. Licensed
GPL-3.0-only.

## Run

~~~sh
nix build .
./result/bin/paperdrop --test-beat
./result/bin/paperdrop --output DP-1 --screensaver --dismiss-on-input --audio
./result/bin/paperdrop --list-bundled-presets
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
- The 12 bundled starters are original GPL-3.0-only presets. Paperdrop looks
  in `PAPERDROP_PRESETS_DIR` if set, otherwise in `../share/paperdrop/presets`
  relative to the executable, then in `./presets`. `--list-bundled-presets`
  must be used alone. It prints the selectable `.milk` basenames in sorted
  order to stdout and exits without starting graphics or audio. The bundled
  catalog only accepts regular files, not symlinks.
- Use `--bundled-preset FILENAME` to fix Deck A and `--deck-b-bundled FILENAME`
  to fix Deck B, without passing full paths. Each selector takes a basename
  ending in `.milk`, without path separators, `..`, or control characters.
  Use `--preset PATH` or `--deck-b PATH` for files outside the bundle. With no
  Deck A selection, Paperdrop cycles through the bundled presets. To cycle a
  different directory, use `--preset-dir DIR`. The default interval is 30
  seconds; set `--preset-duration` to change it.
- `--mashup motion.milk,overlays.milk,warp.milk,comp.milk` takes each domain
  from its named file. `--mashup-seed 42` picks the four sources reproducibly
  from the sorted bundled catalog; they may repeat. Add `--mashup-dir DIR`
  to use a different catalog, or use `--mashup-dir DIR` alone for a random
  mashup. Deck A takes only one source option; Deck B stays fixed.
  Add `--export-mashup PATH` to save the splice as a `.milk` file without
  starting graphics or audio. It atomically replaces a regular file and
  rejects directories, symlinks, and special files.
- Blend weight defaults to 0.5 with Deck B, otherwise 0. In `radial-split`,
  Deck A is inside a circle that shrinks as weight moves toward Deck B.
  `beat-crossfade` uses PCM energy to animate the mix, and uses the weight
  alone when silent. `spiral-wipe` sweeps an animated spiral across the frame.
  Use `--mirror horizontal|vertical|quad` to fold the image across one or both
  axes and `--bloom 0..1` to add glow around highlights. Mirror, bloom,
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

## Status pipe and development

Pass an inherited writable descriptor >=3 via `--status-fd FD`. The engine emits
`READY\n` after the first real buffer on each selected output,
`WAITING_FOR_OUTPUT\n` if no selected output is present, and best-effort
`ERROR <name>\n` on a fatal runtime failure. Status is only available in
Wayland mode. ProjectM preset-switch failure callbacks also go to stderr.

~~~sh
nix develop -c zig build test
nix build .
nix flake check
# Requires sway, swaymsg, grim, wtype, ImageMagick, strace and dbus-run-session on PATH.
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
nix develop -c sh -c 'cc -shared -fPIC $(pkg-config --cflags egl wayland-client) -o /tmp/paperdrop-faults.so tests/runtime_faults.c -ldl'
PAPERDROP_TEST_SHIM=/tmp/paperdrop-faults.so dbus-run-session -- python3 tests/verify.py ./result/bin/paperdrop /tmp/paperdrop-fault-evidence
~~~
