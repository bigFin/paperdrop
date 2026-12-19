# paper-drop

A standalone MilkDrop visualizer for Wayland. It uses Zig 0.15.2,
libprojectM 4.1.8, and desktop OpenGL 3.3 Core through EGL. Licensed
GPL-3.0-only.

## Run

~~~sh
nix build .
./result/bin/paper-drop --test-beat
./result/bin/paper-drop --output DP-1 --screensaver --dismiss-on-input --audio
./result/bin/paper-drop --preset presets/01-everforest-pulse.milk \
  --deck-b presets/02-neon-vortex.milk --blend-mode screen --blend-weight 0.5 \
  --kaleidoscope 4 --hue-shift 45 --test-beat --export-still-png preview.png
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
- The bundled presets are found via `PAPER_DROP_PRESETS_DIR`, next to the
  installed program in `../share/paper-drop/presets`, or in `./presets`. A preset
  directory cycles through sorted `.milk` files every 30 seconds by default.
  Override this with `--preset-duration`. `--preset` fixes Deck A to one file.
- `--mashup motion.milk,overlays.milk,warp.milk,comp.milk` takes each domain
  from its named file. `--mashup-dir DIR --mashup-seed 42` picks the four sources
  reproducibly from a sorted directory; they may repeat. Deck B stays fixed.
- Blend weight defaults to 0.5 with Deck B, otherwise 0. The kaleidoscope and
  color grade work with either one or two decks. See `--help` for ranges.

## Status pipe and development

Pass an inherited writable descriptor >=3 via `--status-fd FD`. The engine emits
`READY\n` after the first real buffer on each selected output,
`WAITING_FOR_OUTPUT\n` if no selected output is present, and best-effort
`ERROR <name>\n` on a fatal runtime failure. Status is not available for still
export. ProjectM preset-switch failure callbacks also go to stderr.

~~~sh
nix develop -c zig build test
nix build .
nix flake check
# Requires sway, swaymsg, grim, wtype, ImageMagick, strace and dbus-run-session on PATH.
dbus-run-session -- python3 tests/verify.py ./result/bin/paper-drop /tmp/opencode/paper-drop-evidence
~~~

Optional audio routing check (needs PipeWire and WirePlumber tools on your
`PATH`). It uses private daemons and virtual nodes, not physical audio devices.

~~~sh
dbus-run-session -- python3 tests/verify-pipewire.py ./result/bin/paper-drop
~~~

The Sway fixture also checks helper lifetime and both audio modes for every
starter. To exercise the EGL fallback and layer-close races on demand, build
and enable the fixture-only fault shim:

~~~sh
nix develop -c sh -c 'cc -shared -fPIC $(pkg-config --cflags egl wayland-client) -o /tmp/paper-drop-faults.so tests/runtime_faults.c -ldl'
PAPER_DROP_TEST_SHIM=/tmp/paper-drop-faults.so dbus-run-session -- python3 tests/verify.py ./result/bin/paper-drop /tmp/paper-drop-fault-evidence
~~~
