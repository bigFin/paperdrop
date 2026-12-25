# SPDX-License-Identifier: GPL-3.0-only
"""Run with dbus-run-session; writes logs, PNGs, and the process trace to evidence/."""
import contextlib
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import statistics
import struct
import subprocess as sp
import sys
import tempfile
import termios
import time
import wave
from helper_lifecycle import check_helpers, children, state, wait_for

binary, evidence = map(lambda x: Path(x).resolve(), sys.argv[1:3])
evidence.mkdir(parents=True, exist_ok=False)
presets = sorted(Path("presets").glob("*.milk"))
assert len(presets) == 48, presets
width, height = 640, 360
blend_modes = ("mix", "add", "screen", "multiply", "difference", "luma-key", "wipe",
               "radial-split", "beat-crossfade", "spiral-wipe",
               "luma-mask", "kaleido-merge", "wave-wipe", "ring-burst")


def interrupt(*_):
    raise KeyboardInterrupt


@contextlib.contextmanager
def process(args, **kwargs):
    p = sp.Popen(args, **kwargs)
    try:
        yield p
    finally:
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=8)
            except sp.TimeoutExpired:
                p.kill()
                p.wait()
                raise


def call(args, *, check=True, timeout=30, **kwargs):
    print("+", *args, flush=True)
    return sp.run(args, check=check, timeout=timeout, **kwargs)


def rgb(path):
    data = call(["magick", path, "-alpha", "off", "-depth", "8", "rgb:-"], stdout=sp.PIPE).stdout
    assert len(data) == width * height * 3, (path, len(data))
    return data


def variance(data, channels):
    return sum(statistics.pvariance(data[c::channels]) for c in range(3)) / 3


def metric(path, *, blank=False, min_variance=5, min_lit=100):
    data = rgb(path)
    spread = variance(data, 3)
    lit = sum(any(data[i:i+3]) for i in range(0, len(data), 3))
    print(f"{path.stem}: variance={spread:.2f} lit_pixels={lit}/{width*height}", flush=True)
    assert (spread == 0 and lit == 0) if blank else (spread >= min_variance and lit >= min_lit), path
    return data


def render(name, *args, test_beat=True, blank=False, trace=False, cwd=None, min_variance=5, min_lit=100, env=None):
    path = evidence / f"{name}.png"
    cmd = [binary, *args, "--export-still-png", path, "--width", str(width),
           "--height", str(height), "--frames", "30"]
    if test_beat:
        cmd.append("--test-beat")
    if trace:
        cmd = ["strace", "-f", "-e", "trace=execve,execveat,connect", "-o", evidence / "silent.trace", *cmd]
    log_path = evidence / (name + ".log")
    result = call(cmd, stderr=sp.PIPE, cwd=cwd, env=env, check=False)
    log_path.write_bytes(result.stderr)
    log = log_path.read_text()
    assert "preset_switch_failed" not in log, log
    assert result.returncode == 0, (cmd, result.returncode, log)
    assert all(line.startswith(("info: ", "MESA-EGL: warning:")) for line in log.splitlines()), log
    return metric(path, blank=blank, min_variance=min_variance, min_lit=min_lit)


@contextlib.contextmanager
def client(name, *args, env=None, control=False, ignore_sigchld=False):
    r, w = os.pipe()
    try:
        with os.fdopen(r, "rb", buffering=0) as reader, (evidence / (name + ".log")).open("wb") as log:
            cmd = [binary, "--status-fd", str(w), *args]
            print("+", *cmd, flush=True)
            with process(cmd, pass_fds=(w,), stderr=log, env=env,
                         stdin=sp.PIPE if control else None, bufsize=0,
                         preexec_fn=ignore_child_signal if ignore_sigchld else None) as p:
                os.close(w)
                w = None

                def expect(line):
                    assert select.select([reader], [], [], 12)[0], line
                    actual = reader.readline()
                    assert actual == line + b"\n", (actual, line)
                    print(name, actual.decode().rstrip(), flush=True)

                yield p, expect
                if p.poll() is None:
                    p.terminate()
                    assert p.wait(timeout=8) == 0
    finally:
        if w is not None:
            os.close(w)


def ignore_child_signal():
    signal.signal(signal.SIGCHLD, signal.SIG_IGN)


def difference(a, b):
    return sum(abs(x-y) for x, y in zip(a, b, strict=True)) / len(a)


def output(name, action):
    reply = call(["swaymsg", "-r", "output", name, action], stdout=sp.PIPE).stdout
    assert all(result["success"] for result in json.loads(reply)), reply


def shader_preset(root, name, expression):
    preset = root / (name + ".milk")
    prefix = presets[0].read_text().split("comp_1=", 1)[0]
    preset.write_text(prefix + f"comp_1=`shader_body\ncomp_2=`{{\ncomp_3=`ret = {expression};\ncomp_4=`}}\n")
    return preset


def assert_no_runtime_activity(path, *, no_egl=False):
    trace = path.read_text()
    forbidden = ("pw-record", "pw-dump", "wpctl", "/pipewire-", "sun_path=\"wayland", "/wayland-")
    if no_egl:
        forbidden += ("no-egl.json", "egl_vendor.d", "libEGL_mesa", "/dev/dri/")
    for term in forbidden:
        assert term not in trace, (term, path)


def offscreen_env():
    return {k: v for k, v in os.environ.items() if k not in ("WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DISPLAY")}


def check_offline_render(root):
    kick = root / "2s-kick.wav"
    rate = 48000
    with wave.open(str(kick), "wb") as wav:
        wav.setparams((2, 2, rate, 0, "NONE", "not compressed"))
        pcm = bytearray()
        for i in range(2 * rate):
            t = (i % (rate // 2)) / rate
            level = int(28000 * math.exp(-19*t) * math.sin(2*math.pi*(49*t + 2.1*(1-math.exp(-38*t)))))
            pcm += struct.pack("<hh", level, level // 2)
        wav.writeframes(pcm)
    args = [binary, "--render-frames", "320x180", "--fps", "30", "--audio-wav", kick,
            "--bundled-preset", "19-everforest-canopy.milk", "--deck-b-bundled", "23-golden-spiral.milk",
            "--blend-mode", "beat-crossfade"]

    def logs(name, log):
        (evidence / f"{name}.log").write_bytes(log)
        assert b"preset_switch_failed" not in log, log
        for deck, preset in (("A", "19-everforest-canopy"), ("B", "23-golden-spiral")):
            assert log.count(f"info: deck {deck}: {preset}.milk\n".encode()) == 1, log

    trace = evidence / "offline.trace"
    rendered = call(["strace", "-f", "-e", "trace=execve,execveat,connect", "-o", trace, *args],
                    timeout=90, cwd=root, capture_output=True)
    logs("offline-framed", rendered.stderr)
    header, frames = rendered.stdout.split(b"\n", 1)
    stride = 320 * 180 * 4
    assert header == b"paperdrop-render/1 320 180 30 60 rgba8" and len(frames) == 60 * stride
    assert len({hashlib.sha256(frames[i:i+stride]).digest() for i in range(0, len(frames), stride)}) == 60
    assert_no_runtime_activity(trace)

    mp4 = evidence / "offline-kick.mp4"
    with (evidence / "offline-raw.log").open("wb") as log:
        with process([*args, "--raw-rgba"], cwd=root, stdout=sp.PIPE, stderr=log) as app:
            call(["ffmpeg", "-nostdin", "-v", "error", "-f", "rawvideo", "-pixel_format", "rgba",
                  "-video_size", "320x180", "-framerate", "30", "-i", "pipe:0", "-i", kick,
                  "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", mp4], stdin=app.stdout, timeout=90)
            app.stdout.close()
            assert app.wait(timeout=8) == 0
    logs("offline-raw", (evidence / "offline-raw.log").read_bytes())
    probe = json.loads(call(["ffprobe", "-v", "error", "-count_frames", "-show_format", "-show_streams",
                             "-of", "json", mp4], capture_output=True).stdout)
    vid, snd = probe["streams"]
    assert (vid["codec_name"], snd["codec_name"]) == ("h264", "aac"), probe
    assert (vid["width"], vid["height"], vid["avg_frame_rate"], vid["nb_read_frames"]) == (320, 180, "30/1", "60"), probe
    assert all(float(s["duration"]) == 2 for s in (vid, snd, probe["format"])), probe
    call(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-i", mp4, "-f", "null", "-"])
    (evidence / "offline-ffprobe.json").write_text(json.dumps(probe, indent=2) + "\n")
    print(f"offline: {len(frames)} framed RGBA bytes, 60 distinct frames; raw pipe produced a decodable 2.0s H.264/AAC MP4", flush=True)

    # An anti-phase single-sample hit near the end of frame 1 is outside the
    # first projectM block and would vanish if stereo were averaged to mono.
    impulse = root / "impulse.wav"
    with wave.open(str(impulse), "wb") as wav:
        wav.setparams((2, 2, 44100, 0, "NONE", "not compressed"))
        samples = bytearray(8821 * 4)
        struct.pack_into("<hh", samples, 8460 * 4, -32768, 32767)
        wav.writeframes(samples)
    red = shader_preset(root, "offline-red", "float3(0.8,0.1,0.2)")
    blue = shader_preset(root, "offline-blue", "float3(0.1,0.2,0.8)")
    small = [binary, "--render-frames", "16x12", "--fps", "10", "--audio-wav", impulse,
             "--preset", red, "--deck-b", blue, "--blend-mode", "beat-crossfade", "--blend-weight", "0"]
    expected_a = (204, 26, 51)
    expected_b = (26, 51, 204)
    swing = 0.5 - 0.5 * math.cos(math.tau * 1.7 / 10)
    expected_hit = tuple(round(a + swing*(b-a)) for a, b in zip(expected_a, expected_b, strict=True))
    result = call(small, capture_output=True)
    assert b"preset_switch_failed" not in result.stderr
    header, pixels = result.stdout.split(b"\n", 1)
    assert header == b"paperdrop-render/1 16 12 10 3 rgba8" and len(pixels) == 16*12*4*3
    for i, want in enumerate((expected_a, expected_hit, expected_a)):
        start = i * 16*12*4
        assert all(abs(a-b) <= 1 for a, b in zip(pixels[start:start+4], (*want, 255), strict=True)), (i, pixels[start:start+4], want)
    extended = call([*small, "--duration", "0.4", "--raw-rgba"], capture_output=True).stdout
    assert len(extended) == 16*12*4*4 and extended.startswith(pixels) and extended[-4:] == pixels[-4:]
    cut = call([*small, "--duration", "0.07", "--raw-rgba"], capture_output=True).stdout
    assert cut == pixels[:16*12*4]

    orientation = shader_preset(root, "offline-y", "float3(uv.y,0.2,0.3)")
    gradient = call([binary, "--render-frames", "16x12", "--duration", "0.01", "--preset", orientation,
                     "--raw-rgba"], capture_output=True).stdout
    png = root / "offline-y.png"
    call([binary, "--export-still-png", png, "--width", "16", "--height", "12", "--frames", "1", "--preset", orientation])
    assert gradient == call(["magick", png, "-depth", "8", "rgba:-"], capture_output=True).stdout
    assert abs(gradient[0] - gradient[-4]) > 100

    for broken in (root / "fifo.wav", root / "truncated.wav"):
        error = "WavNotRegularFile" if broken.name == "fifo.wav" else "TruncatedWav"
        if broken.name == "fifo.wav":
            os.mkfifo(broken)
        else:
            broken.write_bytes(b"RIFF\x01\x00\x00\x00WAVE")
        failed = call([binary, "--render-frames", "16x12", "--audio-wav", broken], check=False, capture_output=True, timeout=5)
        assert failed.returncode == 1 and not failed.stdout and error.encode() in failed.stderr, failed
    with process(args, cwd=root, stdout=sp.PIPE, stderr=sp.PIPE) as app:
        assert app.stdout.read(1) == b"p"
        app.stdout.close()
        assert app.wait(timeout=5) == 0, app.stderr.read()
    print("offline: one-sample peak held at frame 1, exact duration overrides and top-down RGBA; rejected FIFO/truncation and exited 0 on a closed pipe", flush=True)


def check_external_fifo(root):
    fifo = root / "writerless.milk"
    os.mkfifo(fifo)
    env = dict(offscreen_env(), __EGL_VENDOR_LIBRARY_FILENAMES=str(root / "no-egl.json"))
    for flag in ("--preset", "--deck-b"):
        start = time.monotonic()
        result = call([binary, "--preview-live", "--frames", "1", flag, fifo],
                      cwd=root, env=env, capture_output=True, check=False, timeout=2)
        assert result.returncode == 1 and result.stderr == b"error: NotRegularFile\n" and not result.stdout, result
        print(f"writerless FIFO {flag}: NotRegularFile in {time.monotonic() - start:.3f}s", flush=True)


def check_blend_math(root):
    # Constant shader outputs isolate the compositor from timing and PCM variation.
    # Use distinct, non-neutral palettes so swapping a texture or mode is observable.
    a = shader_preset(root, "swatch-a", "float3(0.2, 0.4, 0.6)")
    b = shader_preset(root, "swatch-b", "float3(0.8, 0.3, 0.1)")
    # Expected at weight 0.5. Rounding into and out of textures may shift by 1.
    expected = {"mix": (128, 89, 89), "add": (153, 140, 166), "screen": (133, 125, 158),
                "multiply": (46, 66, 84), "difference": (102, 64, 140)}
    for mode in (*expected, "luma-key", "wipe", "radial-split", "beat-crossfade",
                 "luma-mask", "kaleido-merge", "wave-wipe", "ring-burst"):
        path = evidence / f"swatch-{mode}.png"
        weight = "0.65" if mode == "radial-split" else "0.5"
        call([binary, "--preset", a, "--deck-b", b, "--blend-mode", mode,
              "--blend-weight", weight,
              "--width", str(width), "--height", str(height), "--frames", "1", "--export-still-png", path])
        data = rgb(path)

        def pixel(x, y=height // 2):
            index = (y * width + x) * 3
            return data[index:index+3]

        def matches(actual, target):
            return all(abs(x-y) <= 2 for x, y in zip(actual, target, strict=True))

        if mode == "wipe":
            assert matches(pixel(width // 4), (204, 77, 26)), (mode, list(pixel(width // 4)))
            assert matches(pixel(3 * width // 4), (51, 102, 153)), (mode, list(pixel(3 * width // 4)))
        elif mode == "radial-split":
            # Radius in screen units is 0.35 * hypot(width,height)/2. The same
            # physical offset across both axes must select the same deck.
            for offset, target in ((120, (51, 102, 153)), (140, (204, 77, 26))):
                assert matches(pixel(width // 2 + offset), target), (mode, offset)
                assert matches(pixel(width // 2, height // 2 + offset), target), (mode, offset)
            assert 80 < pixel(width // 2 + 128)[0] < 180, mode
        elif mode == "luma-mask":
            assert matches(pixel(width // 2), (104, 93, 109)), (mode, list(pixel(width // 2)))
        elif mode == "kaleido-merge":
            assert matches(pixel(width // 4), (51, 102, 153)), (mode, list(pixel(width // 4)))
            assert matches(pixel(3 * width // 4), (51, 102, 153)), (mode, list(pixel(3 * width // 4)))
            assert matches(pixel(width // 2, height // 4), (204, 77, 26)), (mode, list(pixel(width // 2, height // 4)))
            assert matches(pixel(width // 2, 3 * height // 4), (204, 77, 26)), (mode, list(pixel(width // 2, 3 * height // 4)))
        elif mode == "wave-wipe":
            assert matches(pixel(width // 4), (204, 77, 26)), (mode, list(pixel(width // 4)))
            assert matches(pixel(3 * width // 4), (51, 102, 153)), (mode, list(pixel(3 * width // 4)))
            assert matches(pixel(width // 2, int(height * 0.1)), (204, 77, 26)), (mode, list(pixel(width // 2, int(height * 0.1))))
            assert matches(pixel(width // 2, int(height * 0.3)), (51, 102, 153)), (mode, list(pixel(width // 2, int(height * 0.3))))
        elif mode == "ring-burst":
            assert matches(pixel(width // 2), (51, 102, 153)), (mode, list(pixel(width // 2)))
            for offset, target in ((37, (204, 77, 26)), (73, (51, 102, 153)), (110, (204, 77, 26))):
                assert matches(pixel(width // 2 + offset), target), (mode, offset, list(pixel(width // 2 + offset)))
                assert matches(pixel(width // 2, height // 2 + offset), target), (mode, offset, list(pixel(width // 2, height // 2 + offset)))
        else:
            # B's luma is about 0.39; smoothstep(0.2, 0.8) yields ~0.24.
            target = expected["mix"] if mode == "beat-crossfade" else expected.get(mode, (69, 99, 138))
            assert matches(pixel(width // 2), target), (mode, list(pixel(width // 2)), target)
        print(mode, "RGB probes:", list(pixel(width // 4)), list(pixel(3 * width // 4)), flush=True)
    return a, b


def check_post_fx(root):
    fixture = shader_preset(root, "asymmetric", "float3(uv.x, uv.y, 0.2 + 0.5 * uv.x * uv.y)")
    base = render("mirror-off", "--preset", fixture, "--mirror", "off", test_beat=False)
    images = []
    for mode, horizontal, vertical in (("horizontal", True, False), ("vertical", False, True), ("quad", True, True)):
        data = render(f"mirror-{mode}", "--preset", fixture, "--mirror", mode, test_beat=False)
        rows = [data[i:i+width*3] for i in range(0, len(data), width*3)]
        hflip = b"".join(row[i:i+3] for row in rows for i in range(width*3-3, -1, -3))
        vflip = b"".join(reversed(rows))
        hm, vm = difference(data, hflip), difference(data, vflip)
        assert (hm < 0.5 if horizontal else hm > 5) and (vm < 0.5 if vertical else vm > 5), (mode, hm, vm)
        assert difference(data, base) > 5, mode
        images.append(data)
        print(f"mirror {mode}: horizontal MAE={hm:.3f} vertical MAE={vm:.3f}", flush=True)
    assert len({hashlib.sha256(data).digest() for data in [base, *images]}) == 4

    # A fixed sub-white stripe lets us check visible light outside the bright
    # edge, exact equality far from it, and lack of new clipped channels.
    stripe = shader_preset(root, "bright-stripe", "abs(uv.x - 0.5) < 0.07 ? float3(0.98, 0.86, 0.70) : float3(0.03, 0.03, 0.03)")
    plain = render("bloom-0", "--preset", stripe, test_beat=False)
    for amount in ("0.5", "0.8", "1"):
        glow = render(f"bloom-{amount}", "--preset", stripe, "--bloom", amount, test_beat=False)
        edge = (height // 2 * width + int(width * 0.57) + 2) * 3
        lift = max(y-x for x, y in zip(plain[edge:edge+3], glow[edge:edge+3], strict=True))
        assert lift >= 12 and glow[:3] == plain[:3] and glow.count(255) == plain.count(255) == 0, (amount, lift)
        print(f"bloom {amount}: glow outside stripe +{lift}/255, 0 clipped RGB channels", flush=True)

    # Six taps land in white around the center row, and the two horizontal
    # taps remain below the bright threshold. The halo is therefore constant
    # across the ramp; strong bloom must not reverse its brightness order.
    gradient = shader_preset(root, "dark-gradient",
                             "abs(uv.y - 0.5) < 0.0035 ? float3(0.02, 0.02, 0.02) + 0.25 * uv.x : float3(1.0, 1.0, 1.0)")
    dry = render("bloom-ramp-0", "--preset", gradient, test_beat=False)
    wet = render("bloom-ramp-1", "--preset", gradient, "--bloom", "1", test_beat=False)
    start = (height // 2 * width + 16) * 3
    end = start + (width - 32) * 3
    for channel in range(3):
        ramp = dry[start+channel:end:3]
        lit = wet[start+channel:end:3]
        assert ramp[-1] - ramp[0] >= 50 and all(a <= b for a, b in zip(ramp, ramp[1:])), ramp
        assert lit[-1] > lit[0] and all(a <= b for a, b in zip(lit, lit[1:])), (channel, min(lit), max(lit))
        assert min(lit) >= 100 and max(lit) < 255, (channel, min(lit), max(lit))
    print(f"bloom ramp: {len(lit)} samples per channel, {ramp[0]}→{ramp[-1]} dry, {lit[0]}→{lit[-1]} wet, 0 inversions", flush=True)

    # A nonuniform grayscale input makes color dispersion visible as a split
    # and lets us check vignette attenuation without relying on a preset's time.
    ramp = shader_preset(root, "neutral-radial-ramp", "float3(0.2, 0.2, 0.2) + 0.65*uv.x")
    dry = render("radial-fx-default", "--preset", ramp, test_beat=False)
    off = render("radial-fx-explicit-zero", "--preset", ramp, "--vignette", "0", "--chromatic", "0", test_beat=False)
    assert dry == off
    vignette = render("vignette-0.8", "--preset", ramp, "--vignette", "0.8", test_beat=False)
    dispersed = render("chromatic-0.8", "--preset", ramp, "--chromatic", "0.8", test_beat=False)
    beat = render("chromatic-0.8-beat", "--preset", ramp, "--chromatic", "0.8")

    def at(data, x, y):
        i = 3 * (y * width + x)
        return tuple(data[i:i+3])

    center = (width//2, height//2)
    corner = (width-1, height-1)
    assert at(vignette, *center) == at(dry, *center)
    assert 0.18 < sum(at(vignette, *corner)) / sum(at(dry, *corner)) < 0.25
    # Equal physical axis offsets receive equal attenuation (to rounding).
    ratios = []
    for x, y in ((center[0] + 165, center[1]), (center[0], center[1] + 165)):
        ratios.append(sum(at(vignette, x,y)) / sum(at(dry, x,y)))
    assert abs(ratios[0] - ratios[1]) < 0.015, ratios
    assert all(dispersed[i] == beat[i] == dry[i] for i in range(1, len(dry), 3))
    assert at(dispersed, *center) == at(dry, *center)
    edge = (width-14, height//2)
    r, g, b = at(dispersed, *edge)
    rb, gb, bb = at(beat, *edge)
    # Mean over an edge band is less sensitive than a single byte to RGB8 rounding.
    def edge_gap(data):
        values = [at(data, x, y) for x in range(width-40, width-8) for y in range(height//4, 3*height//4)]
        return statistics.mean(r - b for r, _, b in values)

    dry_gap, beat_gap = edge_gap(dispersed), edge_gap(beat)
    assert r > g > b and gb == g and beat_gap > dry_gap + 0.1, (r, g, b, rb, gb, bb, dry_gap, beat_gap)
    print(f"vignette corner {at(dry, *corner)} → {at(vignette, *corner)}, center unchanged; "
          f"chromatic edge {at(dry, *edge)} → {(r,g,b)} silent / {(rb,gb,bb)} beat, "
          f"edge band mean red–blue split {dry_gap:.2f} / {beat_gap:.2f}", flush=True)
    return fixture


def check_live_blend_rejection(swatches):
    a, b = swatches
    fps = 30
    with client("live-blend", "--live-control", "--output", "HEADLESS-1", "--fps", str(fps),
                "--preset", a, "--deck-b", b, "--blend-weight", "0.5", control=True) as (app, expect):
        expect(b"READY")

        def send(command, reply):
            app.stdin.write(command + b"\n")
            expect(reply)

        def capture(label):
            path = evidence / f"live-blend-{label}.png"
            call(["grim", "-o", "HEADLESS-1", path])
            return rgb(path)

        def show(label, horizontal, vertical):
            def displayed():
                data = capture(label)
                for x, y, expected in ((width // 4, height // 2, horizontal),
                                       (width // 2, height // 4, vertical)):
                    offset = 3 * (y * width + x)
                    if any(abs(actual - want) > 2 for actual, want in zip(data[offset:offset+3], expected, strict=True)):
                        return None
                return data

            return wait_for(displayed, timeout=3)

        show("initial-mix", (128, 89, 89), (128, 89, 89))
        send(b"BLEND 1 kaleido-merge", b"OK 1")
        committed = show("committed-kaleido-merge", (51, 102, 153), (204, 77, 26))
        for command, reply, label in (
            (b"BLEND 2 invalid-mode", b"ERR 2 InvalidBlendMode", "invalid-mode"),
            (b"BLEND 3", b"ERR 3 InvalidBlendMode", "missing-mode"),
            (b"BLEND 4 screen extra", b"ERR 4 ExtraArguments", "extra-argument"),
        ):
            send(command, reply)
            # ERR may arrive before the next draw. Allow several scheduled
            # frames so the capture doesn't just read the pre-command buffer.
            time.sleep(6 / fps)
            assert capture(label) == committed, (command, "changed the rendered frame")

        # The re-created surface must also render the last accepted mode,
        # rather than passing because an old buffer is still on screen.
        output("HEADLESS-1", "disable")
        expect(b"WAITING_FOR_OUTPUT")
        output("HEADLESS-1", "enable")
        expect(b"READY")
        assert show("returned-output", (51, 102, 153), (204, 77, 26)) == committed
        send(b"BLEND 5 screen", b"OK 5")
        show("accepted-screen", (133, 125, 158), (133, 125, 158))
        app.stdin.close()
        assert app.wait(timeout=8) == 0
    print("live BLEND: all three rejected commands retained the exact swatch frame; output recovery retained it and valid screen changed it", flush=True)


def check_live_control(root):
    replies = []
    frames = []
    capture = root / "managed-audio"
    capture.mkdir()
    # Feed real PCM through Paperdrop's capture subprocess path without
    # depending on, or connecting to, the desktop audio session.
    helpers = {
        "wpctl": '''print('node.name = "managed.fixture"\\nmedia.class = "Audio/Sink"\\nobject.serial = "81"')''',
        "pw-record": '''import math, os, struct, time
chunk = b"".join(struct.pack("<hh", v, v) for v in
                 (int(12500*math.sin(i*2*math.pi/480)) for i in range(480)))
while True:
    os.write(1, chunk)
    time.sleep(0.01)
''',
    }
    for name, body in helpers.items():
        helper = capture / name
        helper.write_text(f"#!{sys.executable}\n{body}\n")
        helper.chmod(0o755)
    live_options = ("--live-control", "--audio", "--output", "HEADLESS-1", "--blend-weight", "0")
    with client("managed-control", *live_options, control=True, env=dict(os.environ, PATH=str(capture))) as (app, expect):
        expect(b"READY")
        pid = app.pid
        capture_pid, = wait_for(lambda: children(pid))

        def alive():
            assert app.pid == pid and app.poll() is None
            assert children(pid) == [capture_pid] and state(capture_pid) not in (None, "Z")

        def frame(label):
            alive()
            path = evidence / f"managed-{label}.png"
            call(["grim", "-o", "HEADLESS-1", path])
            data = rgb(path)
            return path, data

        def sample(label, previous=None):
            # Screenshots may race the next Wayland swap. Require a visible,
            # nonblank frame and keep trying briefly if the old frame is shown.
            for i in range(8):
                path, data = frame(f"{label}-{i}")
                spread = variance(data, 3)
                lit = sum(any(data[i:i+3]) for i in range(0, len(data), 3))
                assert spread > 5 and lit > 2000, (path, spread, lit)
                if previous is None or difference(data, previous) > 0.9:
                    frames.append({"label": label, "variance": spread, "lit_pixels": lit,
                                   "sha256": hashlib.sha256(data).hexdigest()})
                    return data
            raise AssertionError((label, "no visible frame change", pid))

        def send(command, reply):
            app.stdin.write(command + b"\n")
            expect(reply)
            alive()
            replies.append(reply.decode())

        before = sample("before")
        send(b"FX 1 bloom=0.7 kaleido=4 mirror=quad vignette=0.5 chromatic=0.4 hue=90 beat=1.4", b"OK 1")
        after_fx = sample("fx", before)
        send(b"MASHUP 2 99", b"OK 2")
        after_mashup = sample("mashup", after_fx)
        send(b"NEXT 3", b"OK 3")
        after_next = sample("next", after_mashup)
        send(b"FX 4 bloom=9.9", b"ERR 4 OutOfRange")
        sample("after-invalid", after_next)

        # Read fragmented lines, drain an oversized line, then resume parsing
        # a CRLF command in the same burst. Invalid UTF-8 still has a sequence.
        app.stdin.write(b"FX 5 bright=0 ")
        send(b"\xff", b"ERR 5 InvalidUtf8")
        app.stdin.write(b"FX 6 " + b"x" * 4500 + b"\nFX 7\r\n")
        for reply in (b"ERR 6 LineTooLong", b"OK 7"):
            expect(reply)
            replies.append(reply.decode())
        send(b"FX 8 bright=0 bloom=9.9", b"ERR 8 OutOfRange")
        sample("after-oversize-and-invalid")  # Invalid FX did not set brightness to zero.

        output("HEADLESS-1", "disable")
        expect(b"WAITING_FOR_OUTPUT")
        send(b"PREV 9", b"OK 9")
        send(b"FX 90 hue=0", b"OK 90")
        output("HEADLESS-1", "enable")
        expect(b"READY")
        returned = sample("returned-output")
        send(b"PRESET 10 23-golden-spiral.milk", b"OK 10")
        golden = sample("golden-spiral", returned)
        send(b"DECK_B 11 19-everforest-canopy.milk", b"OK 11")
        send(b"FX 12 blend=beat-crossfade weight=0.5", b"OK 12")
        dual = sample("canopy-crossfade", golden)
        send(b"BLEND 120 kaleido-merge", b"OK 120")
        kaleido_blend = sample("canopy-kaleido-merge", dual)
        send(b"BLEND 121 ring-burst", b"OK 121")
        ring_blend = sample("canopy-ring-burst", kaleido_blend)
        send(b"DECK_B 13 off", b"OK 13")
        single = sample("deck-b-off", ring_blend)
        send(b"PRESET 14 ../escape.milk", b"ERR 14 InvalidBundledBasename")
        send(b"DECK_B 15 19-everforest-canopy.milk", b"OK 15")
        send(b"DECK_B 16 24-midnight-rain.milk", b"OK 16")
        replaced = sample("deck-b-replaced", single)
        send(b"DECK_B 17 missing.milk", b"ERR 17 BundledPresetNotFound")
        output("HEADLESS-1", "disable")
        expect(b"WAITING_FOR_OUTPUT")
        send(b"DECK_B 18 22-liquid-mercury.milk", b"OK 18")
        send(b"BLEND 180 wave-wipe", b"OK 180")
        output("HEADLESS-1", "enable")
        expect(b"READY")
        sample("returned-with-deferred-deck-b", replaced)
        app.stdin.write(b"FX 19 bright=0")  # EOF discards an unterminated command.
        app.stdin.close()
        assert app.wait(timeout=8) == 0
        assert state(capture_pid) is None

    log = (evidence / "managed-control.log").read_text()
    assert "preset_switch_failed" not in log and "OpenGL frame failed" not in log, log
    assert log.count("PipeWire desktop capture: managed.fixture") == 1 and "capture stopped" not in log
    selected = [line.removeprefix("info: deck A: ") for line in log.splitlines() if line.startswith("info: deck A: ")]
    assert selected == [presets[0].name, "mashup", presets[1].name, presets[0].name,
                        "23-golden-spiral.milk", "23-golden-spiral.milk"], log
    assert [line for line in log.splitlines() if line.startswith("info: deck B: ")] == [
        "info: deck B: 19-everforest-canopy.milk", "info: deck B: 19-everforest-canopy.milk",
        "info: deck B: 24-midnight-rain.milk", "info: deck B: 22-liquid-mercury.milk"], log
    assert len({frame["sha256"] for frame in frames}) == len(frames)
    result = {"pid": pid, "capture_pid": int(capture_pid), "replies": replies, "frames": frames, "exit": 0, "deck_a": selected}
    (evidence / "managed-control.json").write_text(json.dumps(result, indent=2) + "\n")
    print(f"live control: PID {pid} and PCM helper PID {capture_pid} unchanged, {len(frames)} distinct nonblank Wayland frames, "
          f"{len(replies)} exact replies, output recovery and EOF exit 0", flush=True)

    # A pinned single preset has no playlist but can still roll. A hot roll
    # must use the original catalog even if its pathname is replaced.
    catalog = root / "managed-catalog"
    catalog.mkdir()
    (catalog / presets[0].name).write_bytes(presets[0].read_bytes())
    with client("managed-pinned", "--live-control", "--preset", presets[0], "--output", "HEADLESS-1",
                env=dict(os.environ, PAPERDROP_PRESETS_DIR=str(catalog)), control=True) as (app, expect):
        expect(b"READY")
        original = root / "managed-original"
        catalog.rename(original)
        catalog.mkdir()
        (catalog / presets[0].name).write_text("not a preset")
        app.stdin.write(f"NEXT 1\nMASHUP 2 99\nPRESET 20 {presets[0].name}\nDECK_B 21 {presets[0].name}\n".encode())
        expect(b"ERR 1 NoPlaylist")
        expect(b"OK 2")
        expect(b"OK 20")
        expect(b"OK 21")
        (original / presets[0].name).unlink()
        (original / presets[0].name).symlink_to(presets[0].resolve())
        app.stdin.write(f"MASHUP 3 99\nPRESET 22 {presets[0].name}\nDECK_B 23 {presets[0].name}\nFX 4\n".encode())
        expect(b"ERR 3 SymLinkLoop")
        expect(b"ERR 22 SymLinkLoop")
        expect(b"ERR 23 SymLinkLoop")
        (original / presets[0].name).unlink()
        os.mkfifo(original / presets[0].name)
        app.stdin.write(f"DECK_B 24 {presets[0].name}\n".encode())
        expect(b"OK 4")
        expect(b"ERR 24 NotRegularFile")
        app.stdin.close()
        assert app.wait(timeout=8) == 0
    assert "preset_switch_failed" not in (evidence / "managed-pinned.log").read_text()

    external = root / "managed-external"
    external.mkdir()
    candidate = external / "source.milk"
    candidate.symlink_to(presets[0].resolve())
    with client("managed-external", "--live-control", "--mashup-dir", external, "--mashup-seed", "0",
                "--output", "HEADLESS-1", control=True) as (app, expect):
        expect(b"READY")
        app.stdin.write(b"MASHUP 1 99\n")
        expect(b"OK 1")
        candidate.unlink()
        app.stdin.write(b"MASHUP 2 99\n")
        expect(b"ERR 2 NoMilkPresets")
        candidate.symlink_to(presets[1].resolve())
        app.stdin.write(b"MASHUP 3 99\n")
        app.stdin.close()
        expect(b"OK 3")
        assert app.wait(timeout=8) == 0
    log = (evidence / "managed-external.log").read_text()
    assert "preset_switch_failed" not in log and log.count("info: deck A: mashup") == 3, log


def check_control_eof_drain():
    commands = [(f"FX {seq}\n", f"OK {seq}\n") if seq % 2 else
                (f"BAD {seq}\n", f"ERR {seq} UnknownCommand\n") for seq in range(1, 451)]
    burst = "".join(cmd for cmd, _ in commands).encode()
    expected = "".join(reply for _, reply in commands).encode()
    for resume in (True, False):
        r, w = os.pipe()
        try:
            capacity = fcntl.fcntl(w, fcntl.F_SETPIPE_SZ, 4096)
            assert len(burst) <= os.fpathconf(w, "PC_PIPE_BUF") and len(expected) > capacity
            name = "resume-status" if resume else "wedged-status"
            with (evidence / (name + ".log")).open("wb") as log, process(
                [binary, "--live-control", "--output", "NO-SUCH-OUTPUT", "--status-fd", str(w)],
                pass_fds=(w,), stderr=log, stdin=sp.PIPE, bufsize=0,
            ) as app:
                os.close(w)
                w = None
                assert select.select([r], [], [], 8)[0] and os.read(r, 512) == b"WAITING_FOR_OUTPUT\n"
                assert app.stdin.write(burst) == len(burst)
                wait_for(lambda: struct.unpack("i", fcntl.ioctl(r, termios.FIONREAD, bytes(4)))[0] >= capacity - 32)
                before = time.monotonic()
                app.stdin.close()
                if resume:
                    time.sleep(0.15)  # Let the renderer see HUP while still backpressured.
                    assert app.poll() is None
                    replies = bytearray()
                    end = time.monotonic() + 5
                    while True:
                        assert select.select([r], [], [], max(0, end - time.monotonic()))[0]
                        chunk = os.read(r, 8192)
                        if not chunk:
                            break
                        replies.extend(chunk)
                    assert replies == expected, (len(replies), len(expected), replies[-80:])
                    assert app.wait(timeout=5) == 0
                    print(f"stdin HUP with full status pipe: drained all {len(commands)} ordered replies; exit 0", flush=True)
                else:
                    assert app.wait(timeout=5) == 0
                    elapsed = time.monotonic() - before
                    assert 1.8 <= elapsed < 4.5, elapsed
                    print(f"stdin HUP with permanently wedged status pipe: exit 0 in {elapsed:.3f}s", flush=True)
        finally:
            os.close(r)
            if w is not None:
                os.close(w)

    # Keep the peer open after shutdown(SHUT_WR): only RDHUP is reported.
    # Fill status ourselves and wait for the client's first 512-byte read,
    # which leaves both userspace-buffered commands and unread socket data.
    for resume in (True, False):
        name = "resume-socket-status" if resume else "wedged-socket-status"
        r, w = os.pipe()
        try:
            capacity = fcntl.fcntl(w, fcntl.F_SETPIPE_SZ, 4096)
            peer, child = socket.socketpair()
            with peer, child, (evidence / (name + ".log")).open("wb") as log, process(
                [binary, "--live-control", "--output", "NO-SUCH-OUTPUT", "--status-fd", str(w)],
                pass_fds=(w,), stderr=log, stdin=child, bufsize=0,
            ) as app:
                assert select.select([r], [], [], 8)[0] and os.read(r, 512) == b"WAITING_FOR_OUTPUT\n"
                filler = b"x" * capacity
                assert os.write(w, filler) == capacity
                os.close(w)
                w = None
                peer.sendall(burst)
                # UNIX sockets may report FIONREAD per skb until it's consumed;
                # a peek observes the byte offset even inside the sk_buff.
                wait_for(lambda: child.recv(len(burst), socket.MSG_PEEK | socket.MSG_DONTWAIT) == burst[512:])
                before = time.monotonic()
                peer.shutdown(socket.SHUT_WR)
                if resume:
                    time.sleep(0.15)
                    assert app.poll() is None
                    replies = bytearray()
                    end = time.monotonic() + 5
                    while True:
                        assert select.select([r], [], [], max(0, end - time.monotonic()))[0]
                        chunk = os.read(r, 8192)
                        if not chunk:
                            break
                        replies.extend(chunk)
                    assert replies == filler + expected, (len(replies), len(filler + expected), replies[-80:])
                    assert app.wait(timeout=5) == 0
                    print(f"socket half-close with full status pipe: drained all {len(commands)} ordered replies; exit 0", flush=True)
                else:
                    assert app.wait(timeout=5) == 0
                    elapsed = time.monotonic() - before
                    assert 1.8 <= elapsed < 4.5, elapsed
                    print(f"socket half-close with permanently wedged status pipe: exit 0 in {elapsed:.3f}s", flush=True)
        finally:
            os.close(r)
            if w is not None:
                os.close(w)

    # /dev/null returns a read EOF, not POLLHUP. Detect it even when the
    # first status notification cannot fit in the pipe.
    r, w = os.pipe()
    try:
        capacity = fcntl.fcntl(w, fcntl.F_SETPIPE_SZ, 4096)
        assert os.write(w, b"x" * capacity) == capacity
        with (evidence / "wedged-status-devnull.log").open("wb") as log, process(
            [binary, "--live-control", "--output", "NO-SUCH-OUTPUT", "--status-fd", str(w)],
            pass_fds=(w,), stderr=log, stdin=sp.DEVNULL,
        ) as app:
            assert app.wait(timeout=5) == 0
        print("stdin read EOF without POLLHUP and wedged status pipe: exit 0", flush=True)
    finally:
        os.close(w)
        os.close(r)


def check_mashup_export(root):
    env = dict(offscreen_env(), __EGL_VENDOR_LIBRARY_FILENAMES=str(root / "no-egl.json"))
    dest = evidence / "exported-seed-42.milk"
    trace = evidence / "mashup-export.trace"

    def export(path, *source, check=True, traced=False):
        cmd = [binary, "--export-mashup", path, *source]
        if traced:
            cmd = ["strace", "-f", "-e", "trace=execve,execveat,connect,openat", "-o", trace, *cmd]
        return call(cmd, cwd=root, env=env, capture_output=True, check=check)

    seed = ("--mashup-seed", "42")
    first = export(dest, *seed, traced=True)
    assert not first.stdout and b"info: mashup: " in first.stderr, first
    assert_no_runtime_activity(trace, no_egl=True)
    data = dest.read_bytes()
    assert data.startswith(b"MILKDROP_PRESET_VERSION=201\n") and b"\n[preset00]\n" in data and b"\0" not in data
    dest.write_bytes(b"previous file\n")
    with dest.open("rb") as old:
        export(dest, *seed)
        assert old.read() == b"previous file\n" and dest.read_bytes() == data
    digest = hashlib.sha256(data).hexdigest()
    print(f"mashup export: {len(data)} bytes, SHA256={digest}, no EGL, Wayland or PipeWire activity", flush=True)
    sources = first.stderr.decode().strip().removeprefix("info: mashup: ").split(", ")
    explicit = root / "explicit.milk"
    export(explicit, "--mashup", ",".join(str((Path("presets") / name).resolve()) for name in sources))
    assert explicit.read_bytes() == data
    directory = root / "directory.milk"
    export(directory, "--mashup-dir", Path("presets").resolve(), *seed)
    assert directory.read_bytes() == data

    fifo, symlink, subdir = (root / (name + ".milk") for name in ("fifo", "symlink", "subdir"))
    os.mkfifo(fifo)
    symlink.symlink_to(dest)
    subdir.mkdir()
    before = list(sorted(root.iterdir()))
    for bad in (fifo, symlink, subdir):
        rejected = export(bad, *seed, check=False)
        assert rejected.returncode == 1 and b"NotRegularFile" in rejected.stderr, rejected
    for bad_source in (root / "does-not-exist.milk", fifo):
        failure = export(dest, "--mashup", ",".join([str(bad_source)] * 4), check=False)
        assert failure.returncode == 1 and dest.read_bytes() == data
    assert list(sorted(root.iterdir())) == before and fifo.is_fifo() and symlink.is_symlink() and subdir.is_dir()
    render("exported-mashup-reloaded", "--preset", dest, env=offscreen_env(), min_variance=50, min_lit=2000)
    print("all 3 mashup source forms matched byte for byte; reloaded with 0 preset_switch_failed callbacks", flush=True)


def check_live_preview(root, swatches, fixture):
    preview = [binary, "--preview-live"]
    header = b"paperdrop-live/1 384 216 rgba8\n"
    env = offscreen_env()
    stream_size = 384 * 216 * 4

    def decode(result, expected, count, size):
        assert result.returncode == 0 and b"preset_switch_failed" not in result.stderr, result
        actual, sep, raw = result.stdout.partition(b"\n")
        assert actual + sep == expected and len(raw) == count * size, (actual, len(raw))
        frames = [raw[i:i+size] for i in range(0, len(raw), size)]
        assert all(frame[3::4] == b"\xff" * (size // 4) for frame in frames)
        return frames

    trace = evidence / "preview-live.trace"
    beat = [*preview, "--bundled-preset", "10-aurora-warp.milk", "--deck-b-bundled", "07-kaleido-lotus.milk",
            "--blend-mode", "beat-crossfade", "--bloom", "0.6", "--test-beat", "--frames", "6"]
    result = call(["strace", "-f", "-e", "trace=execve,execveat,connect", "-o", trace, *beat],
                  cwd=root, env=env, capture_output=True)
    (evidence / "preview-live.log").write_bytes(result.stderr)
    frames = decode(result, header, 6, stream_size)
    hashes = [hashlib.sha256(frame).hexdigest() for frame in frames]
    spreads = [variance(frame, 4) for frame in frames]
    assert len(set(hashes)) == 6 and min(spreads) > 50, (hashes, spreads)
    assert_no_runtime_activity(trace)
    print(f"preview header: {header!r}; 6 x {stream_size} bytes; RGB variances {', '.join(f'{s:.2f}' for s in spreads)}", flush=True)
    print(f"preview distinct SHA256: {', '.join(hashes)}; no Wayland or PipeWire activity", flush=True)

    opts = ["--preset", fixture, "--width", str(width), "--height", str(height), "--frames", "1"]
    still = evidence / "orientation.png"
    call([binary, *opts, "--export-still-png", still], env=env)
    frame, = decode(call([*preview, *opts], env=env, capture_output=True),
                    f"paperdrop-live/1 {width} {height} rgba8\n".encode(), 1, width*height*4)
    image = call(["magick", still, "-depth", "8", "rgba:-"], stdout=sp.PIPE).stdout
    assert frame == image and frame[:width*4] != frame[-width*4:]
    print("preview RGBA matches PNG byte for byte on an asymmetric image", flush=True)

    a, b = swatches
    small = b"paperdrop-live/1 96 64 rgba8\n"
    dual = [*preview, "--preset", a, "--deck-b", b, "--frames", "6", "--width", "96", "--height", "64"]
    for mode, args, unique in (("spiral-wipe", [], 6), ("wave-wipe", [], 6), ("ring-burst", ["--test-beat"], 6),
                               ("beat-crossfade", [], 1), ("beat-crossfade", ["--test-beat"], 6)):
        result = call([*dual, "--blend-mode", mode, *args], env=env, capture_output=True)
        assert len(set(decode(result, small, 6, 96*64*4))) == unique, (mode, args)
    print("solid-deck controls: animated spiral, fixed silent crossfade, changing beat crossfade", flush=True)

    mashup = [*preview, "--mashup-seed", "42", "--kaleidoscope", "4", "--mirror", "quad",
              "--hue-shift", "45", "--bloom", "0.8", "--fps", "5", "--frames", "3"]
    with process(mashup, cwd=root, env=env, stdout=sp.PIPE, stderr=sp.PIPE, bufsize=0) as p:
        assert select.select([p.stdout], [], [], 12)[0] and p.stdout.readline() == header
        ready = time.monotonic()
        raw, stderr = p.communicate(timeout=12)
        elapsed = time.monotonic() - ready
        assert elapsed >= 0.37, elapsed  # Two 200 ms frame intervals after frame one.
        frames = decode(sp.CompletedProcess(mashup, p.returncode, header + raw, stderr), header, 3, stream_size)
        assert min(variance(frame, 4) for frame in frames) > 50
        print(f"preview mashup with mirror, kaleidoscope, bloom and color grade: 3 frames at 5 fps in {elapsed:.3f}s", flush=True)

    for stop in (None, signal.SIGPIPE, signal.SIGINT, signal.SIGTERM):
        with process(preview, cwd=root, env=env, stdout=sp.PIPE, stderr=sp.PIPE, bufsize=0) as p:
            assert select.select([p.stdout], [], [], 12)[0] and p.stdout.readline() == header
            # Wait for pixel data, then leave the pipe unread so it backs up.
            assert select.select([p.stdout], [], [], 12)[0]
            if stop is None:
                p.stdout.close()
            else:
                p.send_signal(stop)
            assert p.wait(timeout=5) == 0, (stop, p.stderr.read())
    print("preview exit 0 on reader EOF, SIGPIPE, SIGINT, and SIGTERM with stdout backpressured", flush=True)


def check_mashup_compatibility(root):
    base = presets[0].read_text().split("[preset00]\n", 1)[1].split("warp_1=", 1)[0]
    shaderless = root / "shaderless.milk"
    shaderless.write_text("MILKDROP_PRESET_VERSION=201\n[preset00]\n" + base)
    sparse = root / "sparse.milk"
    sparse.write_text("MILKDROP_PRESET_VERSION=201\n[preset00]\n"
                      "warp_0=ignored\nwarp_2=ignored\ncomp_2=ignored\n"
                      "WaRp_LaNg=shader_body { ret = 1; }\nCoMp_LaNg=GLSL_330\n")
    swatch = "comp_1=`shader_body { ret = float3(0.2, 0.4, 0.6); }\n"
    legacy = root / "legacy-v200.milk"
    legacy.write_text("MILKDROP_PRESET_VERSION=200\nPSVERSION=2\n[preset00]\n" + base + swatch)
    mixed = root / "mixed-case.milk"
    mixed.write_text("MILKDROP_PRESET_VERSION=201\n[preset00]\nCoMp_LaNg=GLSL_330\n" + swatch.replace("comp_1", "CoMp_1"))

    def do_mashup(warp, comp):
        return ",".join(map(str, (shaderless, shaderless, warp, comp)))

    # Solid swatches distinguish executing shader code from silently falling back.
    for name, args in (
        ("legacy-direct", ("--preset", legacy)),
        ("legacy-mashup", ("--mashup", do_mashup(sparse, legacy))),
        ("mixed-case-mashup", ("--mashup", do_mashup(sparse, mixed))),
    ):
        png = evidence / (name + ".png")
        with (evidence / (name + ".log")).open("wb") as log:
            call([binary, *args, "--export-still-png", png, "--width", str(width),
                  "--height", str(height), "--frames", "3"], stderr=log)
        trace = (evidence / (name + ".log")).read_text()
        assert all(line.startswith(("info: ", "MESA-EGL: warning:")) for line in trace.splitlines()), trace
        data = rgb(png)
        target = [51, 102, 153]
        center = (width * (height // 2) + width // 2) * 3
        assert all(abs(x-y) <= 1 for x, y in zip(data[center:center+3], target, strict=True)), (name, data[center:center+3])
        print(f"{name}: exact shader probe {list(data[center:center+3])}", flush=True)
    render("sparse-mashup", "--mashup", do_mashup(sparse, sparse))
    render("shaderless-mashup", "--mashup", do_mashup(shaderless, shaderless))


def check_runtime_faults(root):
    shim = os.environ.get("PAPERDROP_TEST_SHIM")
    if not shim:
        print("Optional EGL/Wayland/projectM fault injection not requested (PAPERDROP_TEST_SHIM unset)", flush=True)
        return
    env = dict(os.environ, LD_PRELOAD=shim)
    render("egl-device-fallback", "--preset", presets[0], test_beat=False,
           env=dict(env, PD_TEST_EGL_DEVICE="1"))
    assert "using EGL_PLATFORM_DEVICE_EXT" in (evidence / "egl-device-fallback.log").read_text()
    with client("layer-close-in-roundtrip", "--output", "HEADLESS-1", env=dict(env, PD_TEST_CLOSE_LAYER="1")) as (_, expect):
        expect(b"READY")
        trace = (evidence / "layer-close-in-roundtrip.log").read_text()
        assert "injected layer closed" in trace and "replacement layer created" in trace, trace
        print("closed during READY roundtrip: replacement layer committed before READY", flush=True)
    with client("cleanup-context-failure", "--output", "HEADLESS-1",
                env=dict(env, PD_TEST_CLOSE_LAYER="1", PD_TEST_REJECT_CURRENT="1")) as (app, expect):
        expect(b"ERROR CleanupCurrent")
        assert app.wait(timeout=8) == 1
        trace = (evidence / "cleanup-context-failure.log").read_text()
        assert "invalid GL deletion" not in trace, trace
        print("teardown without a current EGL context: returned error without GL deletion", flush=True)

    catalog = root / "rollback-catalog"
    catalog.mkdir()
    red = shader_preset(catalog, "01-red", "float3(0.8,0.1,0.2)")
    blue = shader_preset(catalog, "02-blue", "float3(0.1,0.2,0.8)")
    roll_catalog = root / "rollback-roll"
    roll_catalog.mkdir()
    roll_source = roll_catalog / red.name
    roll_source.write_bytes(red.read_bytes())
    external_a = root / "startup-a.milk"
    external_b = root / "startup-b.milk"
    playlist = root / "startup-playlist"
    playlist.mkdir()
    playlist_initial = playlist / "01-initial.milk"
    playlist_red = playlist / "02-committed.milk"
    playlist_blue = playlist / "03-candidate.milk"
    red_source = red.read_bytes()
    blue_source = blue.read_bytes()
    for path in (external_a, external_b, playlist_initial):
        path.write_bytes(red_source)
    # Distinguish the later selection from startup even though both are red.
    playlist_source = red_source + b"\n// later playlist entry\n"
    playlist_red.write_bytes(playlist_source)
    playlist_blue.write_bytes(blue_source)

    def check_resources(trace, live, created):
        kinds = ("deck", "fbo", "texture")
        active = {kind: set() for kind in kinds}
        allocations = dict.fromkeys(kinds, 0)
        for line in trace.splitlines():
            if not line.startswith("fixture resource: "):
                continue
            kind, action, resource = line.removeprefix("fixture resource: ").split()
            if action == "+":
                assert resource not in active[kind] and int(resource, 0) != 0, trace
                active[kind].add(resource)
                allocations[kind] += 1
            else:
                assert action == "-" and resource in active[kind], trace
                active[kind].remove(resource)
        assert all(len(ids) == live for ids in active.values()), (live, active, trace)
        assert all(n == created for n in allocations.values()), (created, allocations, trace)

    for verb in ("NEXT", "PREV", "MASHUP", "PRESET", "DECK_B", "DECK_B_LAZY", "STARTUP_A", "PLAYLIST_A", "STARTUP_B"):
        name = "rollback-" + verb.lower()
        deck = "B" if verb.startswith("DECK_B") or verb == "STARTUP_B" else "A"
        committed = red.name
        target = blue.name
        original = None
        initial = ()
        prefix = None
        command = lambda seq: f"{verb} {seq}\n".encode()
        if verb == "NEXT":
            original = red_source
        elif verb == "MASHUP":
            initial = ("--mashup", ",".join([str(red)] * 4))
            prefix = command = lambda seq: f"MASHUP {seq} 99\n".encode()
            committed = target = "mashup"
        elif verb == "PRESET":
            prefix = lambda seq: f"PRESET {seq} {red.name}\n".encode()
            command = lambda seq: f"PRESET {seq} {blue.name}\n".encode()
        elif verb == "STARTUP_A":
            initial = ("--preset", external_a)
            committed = str(external_a)
            original = red_source
            command = lambda seq: f"PRESET {seq} {blue.name}\n".encode()
        elif verb == "PLAYLIST_A":
            initial = ("--preset-dir", playlist)
            committed, target = str(playlist_red), str(playlist_blue)
            original = playlist_source
            prefix = command = lambda seq: f"NEXT {seq}\n".encode()
        elif verb == "STARTUP_B":
            initial = ("--bundled-preset", blue.name, "--deck-b", external_b, "--blend-weight", "1")
            committed = str(external_b)
            original = red_source
            command = lambda seq: f"DECK_B {seq} {blue.name}\n".encode()
        elif deck == "B":
            initial = ("--bundled-preset", red.name, "--blend-weight", "1")
            command = lambda seq: f"DECK_B {seq} {blue.name}\n".encode()
            if verb == "DECK_B":
                prefix = lambda seq: f"DECK_B {seq} {red.name}\n".encode()
        fixture_env = dict(env, PD_TEST_FAIL_SMOOTH_LOAD="4" if verb in ("MASHUP", "PRESET", "PLAYLIST_A") else "2",
                           PAPERDROP_PRESETS_DIR=str(roll_catalog if verb == "MASHUP" else catalog))
        if verb == "DECK_B_LAZY":
            # shader_preset inherits the base preset name for both swatches.
            # Match blue's shader body so initial red A loads do not count.
            fixture_env["PD_TEST_FAIL_LOAD_CONTAINS"] = "ret = float3(0.1,0.2,0.8);"
            fixture_env["PD_TEST_DECK_RESOURCES"] = "1"
        if original is not None:
            fixture_env["PD_TEST_PRESET_BYTES"] = "1"
        with client(name, "--live-control", *initial, env=fixture_env, control=True) as (app, expect):
            expect(b"READY")
            if prefix:
                app.stdin.write(prefix(0))
                expect(b"OK 0")
            if verb == "MASHUP":
                # The last committed red mashup is now owned by the live
                # controller, and no longer matches the catalog on disk.
                roll_source.write_bytes(blue.read_bytes())
            if verb in ("PRESET", "DECK_B"):
                red.write_bytes(blue.read_bytes())  # Rollback must use the committed snapshot.
            if verb == "NEXT":
                red.unlink()
            if verb == "STARTUP_A":
                external_a.write_bytes(blue_source)
            if verb == "PLAYLIST_A":
                playlist_red.unlink()
            if verb == "STARTUP_B":
                external_b.unlink()
            app.stdin.write(command(1))
            expect(b"ERR 1 PresetSwitchFailed")
            trace = (evidence / (name + ".log")).read_text()
            _, after = trace.split("injected second-output load failure\n")
            info = [line for line in after.splitlines() if line.startswith("info: ")]
            assert info == ([] if verb == "DECK_B_LAZY" else [f"info: deck {deck}: {committed}"]), trace
            if original is not None:
                h = 14695981039346656037
                for byte in original:
                    h = ((h ^ byte) * 1099511628211) & ((1 << 64) - 1)
                signature = f"fixture source: {len(original)} {h:016x}"
                assert trace.splitlines().count(signature) == 3 and after.startswith(signature + "\n"), trace
            if verb == "DECK_B_LAZY":
                check_resources(trace, live=2, created=4)
            for output_name in ("HEADLESS-1", "HEADLESS-2"):
                image = evidence / f"{name}-{output_name}.png"
                call(["grim", "-o", output_name, image])
                pixels = rgb(image)
                offset = 3 * (width * (height // 2) + width // 2)
                pixel = pixels[offset:offset+3]
                assert all(abs(a - b) <= 1 for a, b in zip(pixel, (204, 26, 51), strict=True)), (name, output_name, pixel)
            app.stdin.write(command(2))
            expect(b"OK 2")  # The failed switch did not advance the cursor.
            app.stdin.close()
            assert app.wait(timeout=8) == 0
        if verb in ("NEXT", "PRESET", "DECK_B"):
            red.write_bytes(red_source)
        trace = (evidence / (name + ".log")).read_text()
        selections = [line for line in trace.splitlines() if line.startswith("info: ")]
        assert selections[-2:] == [f"info: deck {deck}: {target}"] * 2, trace
        if verb == "DECK_B_LAZY":
            check_resources(trace, live=0, created=6)
        print(f"{verb}: second output failed; both outputs kept the committed image; retry succeeded", flush=True)

    with client("deck-b-resources", "--live-control", "--bundled-preset", red.name, control=True,
                env=dict(env, PAPERDROP_PRESETS_DIR=str(catalog), PD_TEST_DECK_RESOURCES="1")) as (app, expect):
        expect(b"READY")
        log = evidence / "deck-b-resources.log"
        check_resources(log.read_text(), live=2, created=2)
        for cycle in range(3):
            seq = cycle * 3
            for step, target in enumerate((red.name, blue.name, "off")):
                app.stdin.write(f"DECK_B {seq + step} {target}\n".encode())
                expect(f"OK {seq + step}".encode())
                check_resources(log.read_text(), live=2 if target == "off" else 4, created=4 + 2*cycle)
        app.stdin.close()
        assert app.wait(timeout=8) == 0
    check_resources(log.read_text(), live=0, created=8)
    print("Deck B lifetime: 3 two-output on/replace/off cycles, matching projectM/FBO/texture destruction before each off reply", flush=True)


def check_bundled_catalog(root):
    # Run outside the repo before Sway exists and with no usable EGL vendor.
    env = dict(os.environ, __EGL_VENDOR_LIBRARY_FILENAMES=str(root / "no-egl.json"))

    def command(*args, **kwargs):
        return call([binary, *args], cwd=root, capture_output=True, text=True, **kwargs)

    listing = command("--list-bundled-presets", env=env)
    expected = "".join(f"{p.name}\n" for p in presets)
    assert listing.stdout == expected and not listing.stderr, listing
    (evidence / "bundled-presets.txt").write_text(listing.stdout)
    json_listing = command("--list-bundled-presets-json", env=env)
    assert not json_listing.stderr, json_listing
    catalog_json = json.loads(json_listing.stdout)
    assert len(catalog_json) == len(presets), catalog_json
    valid_moods = {"ambient", "geometric", "psychedelic", "cyber", "organic", "minimal"}
    for idx, (entry, preset) in enumerate(zip(catalog_json, presets, strict=True)):
        assert set(entry.keys()) == {"index", "name", "mood"}, entry
        assert entry["index"] == idx and entry["name"] == preset.name and entry["mood"] in valid_moods, entry
    (evidence / "bundled-presets.json").write_text(json_listing.stdout)
    cyber_json = command("--list-bundled-presets-json", "--mood", "cyber", env=env)
    assert not cyber_json.stderr, cyber_json
    cyber_entries = json.loads(cyber_json.stdout)
    expected_cyber = [entry for entry in catalog_json if entry["mood"] == "cyber"]
    assert len(cyber_entries) == 11 and cyber_entries == expected_cyber, cyber_entries
    ambient_json = command("--mood", "ambient", "--list-bundled-presets-json", env=env)
    assert not ambient_json.stderr, ambient_json
    ambient_entries = json.loads(ambient_json.stdout)
    expected_ambient = [entry for entry in catalog_json if entry["mood"] == "ambient"]
    assert len(ambient_entries) == 9 and ambient_entries == expected_ambient, ambient_entries
    print(f"listed {len(presets)} installed presets (plain + JSON + mood filters: {len(cyber_entries)} cyber, {len(ambient_entries)} ambient) without a display or EGL vendor", flush=True)

    for list_flag in ("--list-bundled-presets", "--list-bundled-presets-json"):
        for other in (("--fps", "60"), ("--audio",), ("--export-still-png", "out.png"),
                      ("--status-fd", "3"), ("--preset", "any.milk"), ("--help",), ("--version",)):
            for args in ((list_flag, *other), (*other, list_flag)):
                conflict = command(*args, env=env, check=False)
                assert conflict.returncode == 2 and not conflict.stdout and "ConflictingListOptions" in conflict.stderr, conflict
    bad_mood = command("--list-bundled-presets-json", "--mood", "unknown", env=env, check=False)
    assert bad_mood.returncode == 2 and not bad_mood.stdout and "InvalidMood" in bad_mood.stderr, bad_mood
    list_plain_mood = command("--list-bundled-presets", "--mood", "cyber", env=env, check=False)
    assert list_plain_mood.returncode == 2 and not list_plain_mood.stdout and "ConflictingListOptions" in list_plain_mood.stderr, list_plain_mood
    mood_fixed = command("--mood", "cyber", "--bundled-preset", "02-neon-vortex.milk", env=env, check=False)
    assert mood_fixed.returncode == 2 and "ConflictingMoodOptions" in mood_fixed.stderr, mood_fixed
    cycle_b_alone = command("--cycle-deck-b", env=env, check=False)
    assert cycle_b_alone.returncode == 2 and "CycleDeckBRequiresAutoCycle" in cycle_b_alone.stderr, cycle_b_alone
    no_deck_b = command("--cycle-seconds", "5", "--cycle-deck-b", env=env, check=False)
    assert no_deck_b.returncode == 2 and "CycleDeckBRequiresDeckB" in no_deck_b.stderr, no_deck_b
    for args, error in (
        (("--cycle-seconds", "5", "--preset-duration", "1"), "ConflictingCycleOptions"),
        (("--cycle-bars", "1"), "CycleBarsRequiresBeatClock"),
        (("--cycle-seconds", "5", "--screensaver", "--export-still-png", "out.png"), "ConflictingCycleOptions"),
        (("--cycle-seconds", "5", "--render-frames", "320x180", "--duration", "1"), "ConflictingRenderOptions"),
    ):
        result = command("--cycle-deck-b", "--deck-b-bundled", "05-cyber-grid.milk", *args, env=env, check=False)
        assert result.returncode == 2 and not result.stdout and error in result.stderr, result
    assert not (root / "out.png").exists()
    print("bundled listing (plain + JSON) and mood/cycle-deck-b CLI conflict checks passed", flush=True)

    for flag in ("--bundled-preset", "--deck-b-bundled"):
        traversal = command(flag, "../foo.milk", env=env, check=False)
        assert traversal.returncode == 2 and "InvalidBundledBasename" in traversal.stderr, traversal
        missing = command(flag, "not-bundled.milk", env=env, check=False)
        assert missing.returncode == 1 and "BundledPresetNotFound" in missing.stderr, missing

    override = root / "override"
    override.mkdir()
    for name in ("z.milk", "a.milk", "ignore.txt", "break\nline.milk"):
        (override / name).write_text("fixture")
    (override / "directory.milk").mkdir()
    linked = "linked.milk"
    (override / linked).symlink_to(presets[0].resolve())
    bundled_env = dict(env, PAPERDROP_PRESETS_DIR=str(override))
    list_flag = "--list-bundled-presets"
    custom = command(list_flag, env=bundled_env)
    assert custom.stdout == "a.milk\nz.milk\n" and not custom.stderr, custom
    for flag in ("--bundled-preset", "--deck-b-bundled"):
        rejected = command(flag, linked, env=bundled_env, check=False)
        assert rejected.returncode == 1 and "BundledPresetNotFound" in rejected.stderr, rejected

    linked_dir = root / "linked-presets"
    linked_dir.mkdir()
    (linked_dir / linked).symlink_to(presets[0].resolve())
    rejected = command("--mashup-seed", "42", env=dict(env, PAPERDROP_PRESETS_DIR=str(linked_dir)), check=False)
    assert rejected.returncode == 1 and "NoMilkPresets" in rejected.stderr and "info: mashup:" not in rejected.stderr, rejected
    print("bundled listing, both selectors, and standalone mashups excluded an external symlink", flush=True)
    return linked_dir


def mashup_sources(name):
    lines = (evidence / f"{name}.log").read_text().splitlines()
    prefix = "info: mashup: "
    selected = [line.removeprefix(prefix) for line in lines if line.startswith(prefix)]
    assert len(selected) == 1, selected
    sources = [Path(path).name for path in selected[0].split(", ")]
    assert len(sources) == 4 and set(sources) <= {p.name for p in presets}, sources
    return sources


def beat_port():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def drive_beats(sender, port, seconds, *, playing=True, until=None):
    start = time.monotonic()
    while (dt := time.monotonic() - start) < seconds:
        beat = dt * 2 if playing else 0
        packet = f"PAPERBEAT/1 120 {beat:.3f} 4 {int(playing)} {time.monotonic_ns()} verify"
        sender.sendto(packet.encode(), ("127.0.0.1", port))
        if until is not None and until():
            return
        time.sleep(0.04)
    assert until is None, "expected beat-driven transition did not occur"


def check_singleton_mood_control(root):
    playlist = root / "singleton-mood-controls"
    playlist.mkdir()
    eligible = playlist / "03-solar-flare.milk"
    shutil.copyfile(presets[2], eligible)
    shutil.copyfile(presets[1], playlist / presets[1].name)  # filtered out
    name = "singleton-mood-controls"
    log = evidence / f"{name}.log"
    eligible_load = f"info: deck A: {eligible}\n"
    port = beat_port()
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender, client(
            name, "--live-control", "--beat-clock", str(port), "--cycle-bars", "1", "--cycle-deck-b",
            "--preset-dir", playlist, "--mood", "ambient", "--deck-b-bundled", "06-deep-nebula.milk",
            "--output", "HEADLESS-1", "--fps", "30", control=True) as (p, expect):
        expect(b"READY")

        def send(verb, seq, value):
            p.stdin.write(f"{verb} {seq} {value}\n".encode())
            expect(f"OK {seq}".encode())

        send("PRESET", 1, "02-neon-vortex.milk")
        drive_beats(sender, port, 8, until=lambda: log.read_text().count(eligible_load) == 2)
        drive_beats(sender, port, 0.3, playing=False)

        # Reset alternation, then occupy the sole eligible A entry with B.
        send("DECK_B", 2, "off")
        send("DECK_B", 3, eligible.name)
        send("MASHUP", 4, "42")
        drive_beats(sender, port, 2.8)
        drive_beats(sender, port, 0.3, playing=False)
        assert log.read_text().count(eligible_load) == 2, log.read_text()

        send("DECK_B", 5, "off")
        drive_beats(sender, port, 8, until=lambda: log.read_text().count(eligible_load) == 3)
        actual_a = [line for line in log.read_text().splitlines() if line.startswith("info: deck A: ")]
        assert actual_a == [eligible_load.strip(), "info: deck A: 02-neon-vortex.milk", eligible_load.strip(),
                            "info: deck A: mashup", eligible_load.strip()], actual_a
    print("singleton mood: next A turn restored PRESET with B active, skipped B's occupied entry, then restored MASHUP with B off", flush=True)


def check_failed_restoration_reopen(root):
    if not (shim := os.environ.get("PAPERDROP_TEST_SHIM")):
        return
    catalog = root / "failed-restoration-catalog"
    catalog.mkdir()
    red = shader_preset(catalog, "01-red", "float3(0.8,0.1,0.2)")
    blue = shader_preset(catalog, "02-blue", "float3(0.1,0.2,0.8)")
    name = "failed-restoration-reopen"
    log = evidence / f"{name}.log"
    port = beat_port()
    env = dict(os.environ, LD_PRELOAD=shim, PD_TEST_FAIL_SMOOTH_LOAD="2", PD_TEST_FAIL_RESTORE="1",
               PAPERDROP_PRESETS_DIR=str(catalog))
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender, client(
            name, "--live-control", "--beat-clock", str(port), "--cycle-bars", "1", "--cycle-deck-b",
            "--deck-b", presets[6], "--blend-weight", "0", "--fps", "30", env=env, control=True) as (p, expect):
        expect(b"READY")
        marker = "fixture: replacement deck drew its first frame"
        drive_beats(sender, port, 8, until=lambda: marker in log.read_text())
        drive_beats(sender, port, 0.3, playing=False)
        trace = log.read_text()
        sequence = ("injected second-output load failure", "injected first-output restoration failure",
                    "reopening layer", "fixture: quarantined deck destroyed", f"info: deck A: {red.name}", marker)
        for entry in sequence:
            _, separator, trace = trace.partition(entry)
            assert separator, (entry, log.read_text())
        assert "fixture: rendered quarantined deck" not in log.read_text(), log.read_text()

        def both_display(label, target):
            for output_name in ("HEADLESS-1", "HEADLESS-2"):
                image = evidence / f"{name}-{label}-{output_name}.png"

                def matches():
                    call(["grim", "-o", output_name, image])
                    pixels = rgb(image)
                    offset = 3 * (width * (height // 2) + width // 2)
                    return all(abs(a - b) <= 1 for a, b in zip(pixels[offset:offset+3], target, strict=True))

                wait_for(matches, timeout=8)

        both_display("restored", (204, 26, 51))
        p.stdin.write(f"PRESET 1 {blue.name}\n".encode())
        expect(b"OK 1")
        both_display("retry", (26, 51, 204))
        assert log.read_text().count(f"info: deck A: {blue.name}\n") == 3, log.read_text()
    print("failed restoration: no tentative frame rendered; replacement and survivor showed the committed preset, then both accepted retry", flush=True)


def check_mood_and_dual_cycling(root):
    def loads(name):
        trace = (evidence / (name + ".log")).read_text()
        assert "preset_switch_failed" not in trace, trace
        return [line.removeprefix("info: deck ") for line in trace.splitlines() if line.startswith("info: deck ")]

    def wait_loads(name, expected, timeout=7):
        deadline = time.monotonic() + timeout
        while True:
            actual = loads(name)
            assert expected[:len(actual)] == actual, (name, expected, actual)
            if actual == expected:
                return time.monotonic()
            assert time.monotonic() < deadline, (name, expected, actual)
            time.sleep(0.04)

    # A custom directory uses basenames, not the directory's own mood. A
    # configured Deck B stays fixed unless --cycle-deck-b is passed.
    local = root / "organic-forest-custom"
    local.mkdir()
    for name, preset in (("a-forest.milk", presets[0]), ("b-plain.milk", presets[2]), ("c-plain.milk", presets[5])):
        shutil.copyfile(preset, local / name)
    with client("mood-no-matches", "--preset-dir", local, "--mood", "cyber") as (p, expect):
        expect(b"ERROR NoMilkPresets")
        assert p.wait(timeout=8) == 1
    with client("mood-external-live", "--preset-dir", local, "--mood", "ambient", "--preset-duration", "0.4",
                "--deck-b-bundled", "05-cyber-grid.milk", "--output", "HEADLESS-1", "--fps", "30") as (_, expect):
        expect(b"READY")
        expected = ["B: 05-cyber-grid.milk", *(f"A: {local / (letter + '-plain.milk')}" for letter in "bcb")]
        wait_loads("mood-external-live", expected)
    print("external mood rotation: no-match failure, ambient-only loop, fixed B without opt-in", flush=True)

    # In a private copy, damage B's next eligible file after startup. B must
    # skip it without changing A, and A can load it once restored.
    catalog = root / "r8-catalog"
    shutil.copytree("presets", catalog)
    reloadable = "15-retro-oscilloscope.milk"
    env = {**os.environ, "PAPERDROP_PRESETS_DIR": str(catalog)}
    name = "cycle-seconds-dual-mood"
    # The timer is anchored in the startup render iteration, before the
    # initial shaders compile and READY is reported.
    started = time.monotonic()
    with client(name, "--cycle-seconds", "5", "--cycle-deck-b", "--mood", "cyber", "--test-beat",
                "--deck-b-bundled", "05-cyber-grid.milk", "--blend-mode", "screen", "--output", "HEADLESS-1", "--fps", "30",
                env=env) as (_, expect):
        expect(b"READY")
        expected = ["B: 05-cyber-grid.milk", "A: 02-neon-vortex.milk"]
        assert loads(name) == expected
        (catalog / reloadable).write_bytes(b"invalid\0preset\n")
        elapsed = []
        for i, entry in enumerate(("A: 11-hyper-tunnel.milk", "B: 21-synth-canyon.milk", "A: " + reloadable), 1):
            expected.append(entry)
            elapsed.append(wait_loads(name, expected) - started)
            assert elapsed[-1] - (elapsed[-2] if i > 1 else 0) >= 4.5, elapsed
            if i <= 2:
                path = evidence / f"{name}-turn-{i}.png"
                call(["grim", "-o", "HEADLESS-1", path])
                metric(path)
            if i == 2:
                shutil.copyfile(Path("presets") / reloadable, catalog / reloadable)
    print(f"timed mood/dual rotation: {expected}; ticks at {[round(t, 2) for t in elapsed]}s; bad B candidate skipped and restored", flush=True)

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    name = "cycle-bars-dual-mood"
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender, client(
            name, "--beat-clock", str(port), "--cycle-bars", "1", "--cycle-deck-b", "--mood", "ambient",
            "--deck-b-bundled", "06-deep-nebula.milk", "--output", "HEADLESS-1", "--fps", "30",
            "--live-control", control=True) as (p, expect):
        expect(b"READY")
        expected = ["B: 06-deep-nebula.milk", "A: 03-solar-flare.milk"]

        def drive(seconds, playing, entries=()):
            expected.extend(entries)
            start = time.monotonic()
            while (dt := time.monotonic() - start) < seconds:
                # Start each phase at beat 0; a new transport anchor has no
                # already-passed bar to act on. Allow two seconds per bar so
                # cold software shader compilation fits between boundaries.
                beat = dt * 2 if playing else 0
                packet = f"PAPERBEAT/1 120 {beat:.3f} 4 {int(playing)} {time.monotonic_ns()} verify"
                sender.sendto(packet.encode(), ("127.0.0.1", port))
                actual = loads(name)
                assert expected[:len(actual)] == actual, (expected, actual)
                if playing and actual == expected:
                    assert dt >= 3.7, (dt, actual)
                    return
                time.sleep(0.04)
            assert not playing and loads(name) == expected, (expected, loads(name))

        drive(2.3, False)
        drive(10, True, ("A: 10-aurora-warp.milk", "B: 14-molten-amber.milk"))
        drive(0.3, False)
        p.stdin.write(b"DECK_B 1 off\n")
        expect(b"OK 1")
        drive(10, True, ("A: 14-molten-amber.milk", "A: 18-starlight-warp.milk"))
        drive(0.3, False)
        p.stdin.write(b"DECK_B 2 28-aurora-waves.milk\n")
        expect(b"OK 2")
        expected.append("B: 28-aurora-waves.milk")
        drive(10, True, ("A: 37-solar-prominence.milk", "B: 45-solar-corona.milk"))
    print(f"beat mood/dual rotation paused, continued A-only after B off, then resumed alternating: {expected}", flush=True)

    if shim := os.environ.get("PAPERDROP_TEST_SHIM"):
        # The one-entry A playlist has no alternate, but B still gets a turn.
        # Reject its first smooth switch on output 2, after removing the
        # external startup B file. Rollback must use the original snapshot.
        singleton = root / "single-deck-a"
        singleton.mkdir()
        initial_a = singleton / "03-solar-flare.milk"
        initial_b = root / "external-startup-b.milk"
        shutil.copyfile(presets[2], initial_a)
        shutil.copyfile(presets[6], initial_b)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]
        name = "cycle-bars-dual-rollback"
        env = dict(os.environ, LD_PRELOAD=shim, PD_TEST_FAIL_SMOOTH_LOAD="2", PD_TEST_PRESET_BYTES="1")
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender, client(
                name, "--beat-clock", str(port), "--cycle-bars", "1", "--cycle-deck-b", "--mood", "ambient",
                "--preset-dir", singleton, "--deck-b", initial_b, "--fps", "30", env=env) as (_, expect):
            expect(b"READY")
            initial_b.unlink()
            start = time.monotonic()
            while (dt := time.monotonic() - start) < 8:
                packet = f"PAPERBEAT/1 240 {dt * 4:.3f} 4 1 {time.monotonic_ns()} verify"
                sender.sendto(packet.encode(), ("127.0.0.1", port))
                trace = (evidence / (name + ".log")).read_text()
                if trace.count("info: deck B: 10-aurora-warp.milk\n") == 2:
                    break
                time.sleep(0.04)
            before, after = trace.split("injected second-output load failure\n")
            byte_signatures = [line for line in before.splitlines() if line.startswith("fixture source:")]
            startup_bytes = byte_signatures[0]
            assert startup_bytes != byte_signatures[-1], trace
            assert after.startswith(startup_bytes + f"\ninfo: deck B: {initial_b}\n"), trace
            actual = [line for line in trace.splitlines() if line.startswith("info: deck ")]
            assert actual == ([f"info: deck B: {initial_b}", f"info: deck A: {initial_a}"] * 2 +
                              ["info: deck B: 06-deep-nebula.milk", f"info: deck B: {initial_b}"] +
                              ["info: deck B: 10-aurora-warp.milk"] * 2), trace

        print("dual rotation rollback: second output rejected smooth load; restored deleted startup B by snapshot and advanced both outputs", flush=True)


def check_milk2_and_speed(root, swatches):
    a, b = swatches
    pair = root / "input.milk2"
    pair.write_bytes(("blending_pattern=side\nblending_progress=.75\nblending_direction=-1\nrandom_2=.125\n"
                      "[PRESET1_BEGIN]\n" + a.read_text() + "[PRESET1_END]\n"
                      "[PRESET2_BEGIN]\n" + b.read_text() + "[PRESET2_END]\n"
                      "[SPRITES_BEGIN]\nignored sprite\n[SPRITES_END]\n").replace("\n", "\r\n").encode())
    export = evidence / "round8-export.milk2"
    trace = evidence / "round8-milk2-export.trace"
    no_egl = dict(offscreen_env(), __EGL_VENDOR_LIBRARY_FILENAMES=str(root / "no-egl.json"))
    call(["strace", "-f", "-e", "trace=execve,execveat,connect,openat", "-o", trace,
          binary, "--milk2", pair, "--export-milk2", export], env=no_egl)
    assert_no_runtime_activity(trace, no_egl=True)
    text = export.read_text()
    assert "blending_progress=0.25\n" in text and "random_2=1.25e-1\n" in text, text[:200]
    assert "ignored sprite" not in text
    direct = evidence / "round8-export-direct.milk2"
    call([binary, "--preset", a, "--deck-b", b, "--blend-mode", "screen", "--blend-weight", "0.7",
          "--export-milk2", direct], env=no_egl)
    assert direct.read_text().startswith("blending_pattern=screen\nblending_progress=0.7\n")
    mashup = evidence / "round8-export-mashup.milk2"
    call([binary, "--mashup-seed", "42", "--deck-b-bundled", presets[1].name, "--export-milk2", mashup], env=no_egl)
    assert "[PRESET2_BEGIN]\n" + presets[1].read_text() in mashup.read_text()
    bad = root / "bad-pair.milk2"
    bad.write_bytes(pair.read_bytes().split(b"[PRESET2_END]")[0])
    fifo, symlink = root / "pair-fifo", root / "pair-symlink"
    os.mkfifo(fifo)
    symlink.symlink_to(export)
    for flags, problem in ((["--milk2", bad, "--export-milk2", export], b"InvalidMilk2Blocks"),
                           *[(["--milk2", pair, "--export-milk2", target], b"NotRegularFile")
                             for target in (fifo, symlink, root)]):
        failure = call([binary, *flags], env=no_egl, capture_output=True, check=False, timeout=3)
        assert failure.returncode == 1 and problem in failure.stderr, failure
    assert export.read_text() == text

    limit = 8 * 1024 * 1024
    boundary = []
    for i, preset in enumerate((a, b)):
        body = preset.read_bytes() + b"\n;"
        payload = body + bytes([ord("a") + i]) * (limit - len(body) - 1) + b"\n"
        assert len(payload) == limit
        path = root / f"boundary-deck-{i}.milk"
        path.write_bytes(payload)
        boundary.append(path)
    full = root / "boundary.milk2"
    reimport = root / "boundary-reimport.milk2"
    call([binary, "--preset", boundary[0], "--deck-b", boundary[1], "--export-milk2", full], env=no_egl)
    call([binary, "--milk2", full, "--export-milk2", reimport], env=no_egl)
    assert hashlib.sha256(full.read_bytes()).digest() == hashlib.sha256(reimport.read_bytes()).digest()
    before = export.stat()
    for i, path in enumerate(boundary):
        with path.open("r+b") as stream:
            stream.seek(-1, os.SEEK_END)
            stream.write(b"x")
        failure = call([binary, "--preset", boundary[0], "--deck-b", boundary[1], "--export-milk2", export],
                       env=no_egl, capture_output=True, check=False, timeout=15)
        assert failure.returncode == 1 and b"Milk2TooLarge" in failure.stderr, (i, failure)
        after = export.stat()
        assert (after.st_ino, after.st_size, after.st_mtime_ns) == (before.st_ino, before.st_size, before.st_mtime_ns)
        assert export.read_text() == text
        with path.open("r+b") as stream:
            stream.seek(-1, os.SEEK_END)
            stream.write(b"\n")
    print("round8 milk2 boundary: both 8 MiB decks reimported; both oversized serialized variants left the existing file untouched", flush=True)

    img = evidence / "round8-pair.png"
    still = call([binary, "--milk2", pair, "--export-still-png", img, "--width", str(width),
                  "--height", str(height), "--frames", "1"], capture_output=True)
    assert b"deck A: milk2 preset 1" in still.stderr and b"deck B: milk2 preset 2" in still.stderr
    pixels = rgb(img)
    assert color_close(pixels[:3], (204, 77, 26)) and color_close(pixels[-3:], (51, 102, 153)), (pixels[:3], pixels[-3:])
    preview = call([binary, "--milk2", export, "--blend-mode", "mix", "--blend-weight", "0", "--preview-live",
                    "--width", "96", "--height", "54", "--frames", "1"], capture_output=True)
    header, data = preview.stdout.split(b"\n", 1)
    assert header == b"paperdrop-live/1 96 54 rgba8" and len(data) == 96 * 54 * 4
    assert color_close(data[:3], (51, 102, 153)) and data[-4:-1] == data[:3]

    def offline(*flags, env=None):
        result = call([binary, "--render-frames", "96x54", "--fps", "30", "--duration", "1",
                       *flags], capture_output=True, env=env)
        header, frames = result.stdout.split(b"\n", 1)
        stride = 96 * 54 * 4
        assert header == b"paperdrop-render/1 96 54 30 30 rgba8" and len(frames) == 30 * stride
        return [frames[i:i+stride] for i in range(0, len(frames), stride)]

    assert offline("--milk2", export)[0][:3] == pixels[:3]
    wave_flags = ["--milk2", export, "--blend-mode", "wave-wipe", "--blend-weight", "0.5"]
    slow = offline(*wave_flags, "--speed", "0.5")
    fast = offline(*wave_flags, "--speed", "2")
    for frame in (3, 5, 7):
        assert slow[frame * 4] == fast[frame] and slow[frame] != fast[frame], frame
    assert offline(*wave_flags, "--speed", "1") == offline(*wave_flags)

    ramp = shader_preset(root, "projectm-speed-probe", "float3(saturate(time * 0.4), min(fps / 120.0, 1.0), 0.1)")
    # At 1x, projectM must still use wall time, not the compositor's fixed
    # step. Use a nonuniform fixture clock so those paths cannot accidentally
    # produce the same pixels. The other speeds use the real fixed-step path.
    clock_probe = root / "projectm-clock.so"
    call(["cc", "-shared", "-fPIC", "-o", clock_probe, "tests/projectm_clock.c", "-ldl"])
    clock_env = dict(os.environ, LD_PRELOAD=str(clock_probe))
    samples = {}
    for speed in (0.5, 1, 2):
        frames = offline("--preset", ramp, "--speed", str(speed), env=clock_env if speed == 1 else None)
        red = [frame[0] for frame in frames]
        timestamps = [(i * 23 + (i % 4) * 4) / 1000 if speed == 1 else i * speed / 30 for i in range(len(frames))]
        assert red[0] == 0, (speed, red[0])
        for i, (actual, stamp) in enumerate(zip(red, timestamps, strict=True)):
            assert abs(actual - round(min(stamp * 0.4, 1) * 255)) <= 1, (speed, i, actual, stamp)
        if speed == 1:
            assert offline("--preset", ramp, env=clock_env) == frames
        expected = (red[20] - red[5]) / 255
        slope = expected / ((timestamps[20] - timestamps[5]) / speed)
        assert abs(slope - speed * 0.4) <= 0.025, (speed, red, slope)
        assert abs(frames[20][1] - (30 / speed) / 120 * 255) <= 2, frames[20][:4]
        args = [binary, "--preview-live", "--preset", ramp, "--speed", str(speed), "--fps", "30",
                "--width", "96", "--height", "54", "--frames", "19"]
        with process(args, stdout=sp.PIPE, stderr=sp.PIPE) as app:
            assert app.stdout.readline() == b"paperdrop-live/1 96 54 rgba8\n"
            observed = []
            for _ in range(19):
                rgba = app.stdout.read(96 * 54 * 4)
                assert len(rgba) == 96 * 54 * 4
                observed.append((time.monotonic(), rgba[0]))
            assert app.wait(timeout=5) == 0, app.stderr.read()
        wall_slope = (observed[18][1] - observed[3][1]) / 255 / (observed[18][0] - observed[3][0])
        assert abs(wall_slope - speed * 0.4) <= 0.09, (speed, wall_slope)
        samples[str(speed)] = {"red": red, "timestamps_seconds": timestamps, "red_slope_per_second": slope, "green_fps_pixel": frames[20][1],
                               "live_preview_red_slope_per_second": wall_slope}
    (evidence / "round8-speed.json").write_text(json.dumps(samples, indent=2) + "\n")
    print("round8 milk2: export/reimport, explicit overrides, PNG/preview/offline, and atomic refusal passed", flush=True)
    print(f"round8 speed: matched compositor phases and projectM measured slopes {[(s, v['red_slope_per_second']) for s, v in samples.items()]}", flush=True)
    return pair


def color_close(actual, expected):
    return all(abs(a - b) <= 2 for a, b in zip(actual, expected, strict=True))


def check_round8_live(root, pair):
    def color_probe(label):
        path = evidence / f"round8-{label}.png"
        sp.run(["grim", "-o", "HEADLESS-1", path], check=True, timeout=5)
        return sp.check_output(["magick", path, "-crop", "1x1+0+0", "-alpha", "off", "-depth", "8", "rgb:-"], timeout=5)

    with client("round8-live-pair", "--milk2", pair, "--live-control", "--output", "HEADLESS-1", "--fps", "30",
                control=True) as (app, expect):
        expect(b"READY")

        def send(text, reply):
            app.stdin.write(text + b"\n")
            expect(reply)

        send(b"COLOR_UNDO 1", b"ERR 1 NoColorUndo")
        send(b"UNDO 2", b"ERR 2 NoUndo")
        send(b"FX 3 speed=.5", b"OK 3")
        send(b"FX 4 speed=2", b"OK 4")
        send(b"FX 5 hardcut=medium", b"ERR 5 HardcutRequiresLivePlaylistAndBeat")
        base = color_probe("original")
        assert color_close(base, (204, 77, 26)), base
        send(b"COLOR_ROLL 6 1234", b"OK 6")

        def rolled():
            value = color_probe("rolled")
            return value if value != base else None

        grade = wait_for(rolled)
        send(b"COLOR_UNDO 7", b"OK 7")
        wait_for(lambda: color_probe("restored") == base)
        send(b"COLOR_ROLL 8 1234", b"OK 8")
        wait_for(lambda: color_probe("rolled-again") == grade)
        send(b"COLOR_UNDO 9", b"OK 9")
        wait_for(lambda: color_probe("restored-again") == base)
        send(b"MASHUP 10 99", b"OK 10")
        send(b"UNDO 11", b"OK 11")
        send(b"UNDO 12", b"ERR 12 NoUndo")
        wait_for(lambda: color_probe("undo-mashup") == base)
    trace = (evidence / "round8-live-pair.log").read_text()
    assert [line for line in trace.splitlines() if "info: deck " in line] == [
        "info: deck B: milk2 preset 2", "info: deck A: milk2 preset 1", "info: deck A: mashup", "info: deck A: milk2 preset 1"
    ], trace

    launched = time.monotonic()
    with client("round8-hardcut", "--test-beat", "--mood", "cyber", "--deck-b-bundled", "05-cyber-grid.milk",
                "--live-control", "--output", "HEADLESS-1", "--fps", "30", "--hardcut", "punchy",
                "--hardcut-cooldown", "0.5", "--cycle-seconds", "5", control=True) as (app, expect):
        expect(b"READY")
        start = time.monotonic()
        log = evidence / "round8-hardcut.log"

        def load(prefix):
            return [line.removeprefix(prefix) for line in log.read_text().splitlines() if line.startswith(prefix)]

        def cuts():
            return load("info: hardcut deck A: ")

        wait_for(cuts, timeout=4)
        first = time.monotonic() - start
        wait_for(lambda: len(cuts()) >= 2, timeout=4)
        second = time.monotonic() - start
        assert first >= 0.42 and second - first >= 0.44, (first, second)
        app.stdin.write(b"FX 1 hardcut=off\n")
        expect(b"OK 1")
        before = cuts()
        assert before[:2] == ["11-hyper-tunnel.milk", "15-retro-oscilloscope.milk"], before
        chosen = load("info: deck A: ")
        assert "05-cyber-grid.milk" not in chosen, chosen
        wait_for(lambda: len(load("info: deck A: ")) > len(chosen), timeout=7)
        # The rotation timer starts before READY (before the first shader
        # compilation), so compare with the launch rather than the first buffer.
        elapsed = time.monotonic() - launched
        assert 4.6 <= elapsed <= 7.5 and cuts() == before, (elapsed, cuts(), before)
        app.stdin.write(b"UNDO 2\nUNDO 3\n")
        expect(b"OK 2")
        expect(b"OK 3")
        assert load("info: deck A: ")[-2:] == [before[-1], before[-2]], log.read_text()
    print(f"round8 Wayland: milk2, 12 control replies, deterministic color restore, Deck A undo; hardcuts at {first:.2f}s/{second:.2f}s and timed cycle at {elapsed:.2f}s", flush=True)

    playlist = root / "round8-clock-playlist"
    playlist.mkdir()
    for i in range(3):
        shader_preset(playlist, f"clock-{i}", f"float3(0.2, 0.{i + 1}, 0.6)")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
        sender.bind(("127.0.0.1", 0))
        port = sender.getsockname()[1]
    with client("round8-hardcut-clock", "--beat-clock", str(port), "--preset-dir", playlist,
                "--cycle-bars", "2", "--hardcut", "medium", "--hardcut-cooldown", "0.5",
                "--output", "HEADLESS-1", "--fps", "30") as (_, expect):
        expect(b"READY")
        log = evidence / "round8-hardcut-clock.log"
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
            start = time.monotonic()
            while time.monotonic() - start < 6:
                beat = (time.monotonic() - start) * 2
                sender.sendto(f"PAPERBEAT/1 120 {beat:.6f} 2 1 {time.monotonic_ns()} round8".encode(), ("127.0.0.1", port))
                text = log.read_text()
                cuts = text.count("info: hardcut deck A: ")
                loads = text.count("info: deck A: ")
                if cuts > 0 and loads >= cuts + 2:
                    break
                time.sleep(0.025)
            assert cuts > 0 and loads >= cuts + 2, text
    print(f"round8 beat clock: {cuts} hardcuts and {loads - cuts - 1} scheduled bar rotation(s)", flush=True)


def exercise(root, linked_dir):
    check_singleton_mood_control(root)
    check_failed_restoration_reopen(root)
    check_mood_and_dual_cycling(root)
    check_helpers(root, evidence, client)
    check_runtime_faults(root)
    swatches = check_blend_math(root)
    check_round8_live(root, check_milk2_and_speed(root, swatches))
    fixture = check_post_fx(root)
    check_live_preview(root, swatches, fixture)
    check_mashup_compatibility(root)
    render("external-preset-dir-symlink", "--preset-dir", linked_dir, test_beat=False)
    render("external-mashup-dir-symlink", "--mashup-dir", linked_dir, "--mashup-seed", "42")
    assert f"info: deck A: {linked_dir / 'linked.milk'}" in (evidence / "external-preset-dir-symlink.log").read_text()
    assert f"info: mashup: {', '.join([str(linked_dir / 'linked.milk')] * 4)}" in (evidence / "external-mashup-dir-symlink.log").read_text()
    print("explicit preset and mashup directories still follow symlinks", flush=True)

    def starter(p, mode):
        name = f"{p.stem}-{mode}"
        data = render(name, "--bundled-preset", p.name, cwd=root, test_beat=mode == "beat",
                      min_variance=50, min_lit=2000)
        lines = (evidence / f"{name}.log").read_text().splitlines()
        loaded = [Path(line.removeprefix("info: deck A: ")).name for line in lines if line.startswith("info: deck A: ")]
        assert loaded == [p.name], (p, loaded)
        return data

    for p in presets:
        starter(p, "silent")
    rendered = [starter(p, "beat") for p in presets]
    print(f"{len(presets) * 2} bundled renders passed both image thresholds with zero preset_switch_failed callbacks", flush=True)

    bundled_dual = render("bundled-dual-screen", "--bundled-preset", "10-aurora-warp.milk",
                          "--deck-b-bundled", "07-kaleido-lotus.milk", "--blend-mode", "screen", cwd=root,
                          min_variance=50, min_lit=2000)
    decks = (evidence / "bundled-dual-screen.log").read_text().splitlines()
    assert [Path(line.removeprefix("info: deck A: ")).name for line in decks if line.startswith("info: deck A: ")] == ["10-aurora-warp.milk"], decks
    assert [Path(line.removeprefix("info: deck B: ")).name for line in decks if line.startswith("info: deck B: ")] == ["07-kaleido-lotus.milk"], decks
    for p, plain in zip(presets, rendered, strict=True):
        if p.name in ("07-kaleido-lotus.milk", "10-aurora-warp.milk"):
            assert difference(bundled_dual, plain) > 3, p
    dual = render("dual-screen-k4-h45", "--preset", presets[0], "--deck-b", presets[1],
                  "--blend-mode", "screen", "--blend-weight", "0.5", "--kaleidoscope", "4", "--hue-shift", "45")
    for name, plain in zip(("A", "B"), rendered[:2], strict=True):
        mae = difference(dual, plain)
        print(f"dual vs. deck {name} alone: RGB mean absolute difference={mae:.2f}", flush=True)
        assert mae > 3
    for mode in ("mix", "add", "multiply", "difference", "luma-key", "wipe"):
        render("dual-" + mode, "--preset", presets[0], "--deck-b", presets[1], "--blend-mode", mode)
    blend_images = {"screen": bundled_dual}
    for mode in blend_modes:
        if mode != "screen":
            blend_images[mode] = render("bundled-dual-" + mode, "--bundled-preset", "10-aurora-warp.milk",
                                        "--deck-b-bundled", "07-kaleido-lotus.milk", "--blend-mode", mode,
                                        cwd=root, min_variance=50, min_lit=2000)
    assert len({hashlib.sha256(data).digest() for data in blend_images.values()}) == len(blend_modes) == 14
    print("14 blend modes produced 14 distinct nonblank images with zero preset_switch_failed callbacks", flush=True)
    render("black-grade", "--preset", presets[0], "--brightness", "0", blank=True)
    render("mashup", "--mashup", ",".join(map(str, (presets[0], presets[1], presets[2], presets[5]))))
    render("seeded-mashup-dir", "--mashup-dir", "presets", "--mashup-seed", "42")
    for name in ("seeded-mashup-bundled-a", "seeded-mashup-bundled-b"):
        render(name, "--mashup-seed", "42", cwd=root, min_variance=50, min_lit=2000)
    sources = mashup_sources("seeded-mashup-bundled-a")
    assert sources == mashup_sources("seeded-mashup-bundled-b") == mashup_sources("seeded-mashup-dir"), sources
    print(f"same mashup seed selected the same four sources: {', '.join(sources)}", flush=True)

    # Run outside the repo to force executable-relative bundled preset discovery.
    render("silent-installed-default", cwd=root, test_beat=False, trace=True)
    trace = (evidence / "silent.trace").read_text()
    assert all(tool not in trace for tool in ("pw-record", "wpctl", "/pipewire-")), trace[-2000:]
    print("silent: no PipeWire socket or helper execution in strace", flush=True)

    bad = root / "bad.milk"
    bad.write_text(presets[4].read_text().replace("abs(sin(x*", "abs(sin(uv_orig.x*"))
    with client("preset-failure", "--preset", bad) as (p, expect):
        expect(b"ERROR PresetSwitchFailed")
        assert p.wait(timeout=8) == 1
    assert "preset_switch_failed" in (evidence / "preset-failure.log").read_text()

    with client("headless-live", "--output", "HEADLESS-1", "--test-beat", "--fps", "30") as (_, expect):
        expect(b"READY")
        path = evidence / "headless-live.png"
        call(["grim", "-o", "HEADLESS-1", path])
        metric(path)
        output("HEADLESS-1", "disable")
        expect(b"WAITING_FOR_OUTPUT")
        output("HEADLESS-1", "enable")
        expect(b"READY")
    check_live_blend_rejection(swatches)
    check_live_control(root)
    check_control_eof_drain()
    with client("two-outputs", "--deck-b", presets[1], "--test-beat") as (_, expect):
        expect(b"READY")
    with client("screensaver", "--screensaver", "--dismiss-on-input", "--output", "HEADLESS-1", "--test-beat") as (p, expect):
        # Register a virtual keyboard without typing so Sway advertises the capability.
        expect(b"READY")
        with process(["wtype", "-s", "500", "a"]):
            assert p.wait(timeout=8) == 0
        print("screensaver dismissed on a Wayland keyboard event", flush=True)

    with client("rotation", "--preset-dir", "presets", "--preset-duration", "0.15", "--output", "HEADLESS-1") as (_, expect):
        expect(b"READY")
        deadline = time.monotonic() + 12
        log = evidence / "rotation.log"
        while True:
            trace = log.read_text()
            assert "preset_switch_failed" not in trace, trace
            actual = [line for line in trace.splitlines() if line.startswith("info: deck A:")]
            if len(actual) >= len(presets):
                break
            assert time.monotonic() < deadline, trace
            time.sleep(0.05)
        assert actual[:len(presets)] == [f"info: deck A: {p}" for p in presets], actual
        print(f"preset rotation visited all {len(presets)} in sorted order", flush=True)

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    with client("cycle-bars-live", "--beat-clock", str(port), "--cycle-bars", "1", "--output", "HEADLESS-1", "--fps", "30") as (_, expect):
        expect(b"READY")
        log = evidence / "cycle-bars-live.log"
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
            bpm = 240.0
            quantum = 4.0
            t0 = time.monotonic()
            deadline = t0 + 8.0
            actual = []
            seen_at = []
            while time.monotonic() < deadline:
                now = time.monotonic()
                beat = (now - t0) * (bpm / 60.0)
                pkt = f"PAPERBEAT/1 {bpm:.3f} {beat:.3f} {quantum:.3f} 1 {time.monotonic_ns()} verify".encode()
                sender.sendto(pkt, ("127.0.0.1", port))
                trace = log.read_text()
                assert "preset_switch_failed" not in trace, trace
                actual = [line for line in trace.splitlines() if line.startswith("info: deck A: ")]
                while len(seen_at) < len(actual):
                    seen_at.append(now - t0)
                if len(actual) >= 3:
                    break
                time.sleep(0.08)
            assert actual[:3] == [f"info: deck A: {p.name}" for p in presets[:3]], actual
            dt1 = seen_at[1] - seen_at[0]
            dt2 = seen_at[2] - seen_at[1]
            assert seen_at[1] >= 0.7 and dt2 >= 0.7, (seen_at, dt1, dt2)
            print(f"--cycle-bars log order matched {presets[0].name} -> {presets[1].name} (+{dt1:.2f}s) -> {presets[2].name} (+{dt2:.2f}s)", flush=True)

    with client("cycle-seconds-live", "--cycle-seconds", "5", "--output", "HEADLESS-1", "--fps", "30", "--test-beat") as (_, expect):
        expect(b"READY")
        ready_at = time.monotonic()
        log = evidence / "cycle-seconds-live.log"
        deadline = ready_at + 10.0
        actual = []
        switched_at = None
        while time.monotonic() < deadline:
            now = time.monotonic()
            trace = log.read_text()
            assert "preset_switch_failed" not in trace, trace
            actual = [line for line in trace.splitlines() if line.startswith("info: deck A: ")]
            if len(actual) >= 2:
                switched_at = now
                break
            time.sleep(0.1)
        assert actual[:2] == [f"info: deck A: {p.name}" for p in presets[:2]], actual
        elapsed = switched_at - ready_at
        assert elapsed >= 4.5, (elapsed, actual)
        print(f"--cycle-seconds log order matched {presets[0].name} -> {presets[1].name} after {elapsed:.2f}s (>=4.5s floor)", flush=True)


signal.signal(signal.SIGTERM, interrupt)
with tempfile.TemporaryDirectory(prefix="pd-", dir=os.getenv("PAPERDROP_TEST_TMPDIR")) as tmp:
    root = Path(tmp)
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "SWAYSOCK", "I3SOCK",
                "PIPEWIRE_REMOTE", "PIPEWIRE_RUNTIME_DIR", "PAPERDROP_PRESETS_DIR"):
        os.environ.pop(key, None)
    os.environ.update(HOME=tmp, XDG_RUNTIME_DIR=tmp, XDG_CONFIG_HOME=tmp, XDG_DATA_HOME=tmp,
                      XDG_STATE_HOME=tmp, XDG_CACHE_HOME=tmp, WLR_BACKENDS="headless",
                      WLR_LIBINPUT_NO_DEVICES="1", WLR_HEADLESS_OUTPUTS="2", WLR_RENDERER="pixman",
                      GIO_USE_VFS="local",
                      LIBGL_ALWAYS_SOFTWARE="1")
    linked_dir = check_bundled_catalog(root)
    check_external_fifo(root)
    check_mashup_export(root)
    check_offline_render(root)
    config = root / "sway.conf"
    config.write_text(f"xwayland disable\noutput * mode {width}x{height}\n")
    with (evidence / "sway.log").open("wb") as log:
        with process(["sway", "-c", config], stdout=log, stderr=log) as sway:
            deadline = time.monotonic() + 10
            while True:
                wayland = [p for p in root.glob("wayland-*") if p.is_socket()]
                ipc = list(root.glob("sway-ipc.*.sock"))
                if wayland and ipc:
                    break
                assert sway.poll() is None and time.monotonic() < deadline, (evidence / "sway.log").read_text()
                time.sleep(0.05)
            os.environ.update(WAYLAND_DISPLAY=wayland[0].name, SWAYSOCK=str(ipc[0]))
            exercise(root, linked_dir)
print("Headless Sway verification passed", flush=True)
