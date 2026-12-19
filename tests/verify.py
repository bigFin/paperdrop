# SPDX-License-Identifier: GPL-3.0-only
"""Run with dbus-run-session; writes logs, PNGs, and the process trace to evidence/."""
import contextlib
import json
import os
from pathlib import Path
import select
import signal
import statistics
import subprocess as sp
import sys
import tempfile
import time
from helper_lifecycle import check_helpers

binary, evidence = map(lambda x: Path(x).resolve(), sys.argv[1:3])
evidence.mkdir(parents=True, exist_ok=False)
presets = sorted(Path("presets").glob("*.milk"))
assert len(presets) == 6, presets
width, height = 640, 360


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


def call(args, **kwargs):
    print("+", *args, flush=True)
    return sp.run(args, check=True, timeout=30, **kwargs)


def rgb(path):
    data = call(["magick", path, "-alpha", "off", "-depth", "8", "rgb:-"], stdout=sp.PIPE).stdout
    assert len(data) == width * height * 3, (path, len(data))
    return data


def metric(path, *, blank=False, min_variance=5, min_lit=100):
    data = rgb(path)
    variance = sum(statistics.pvariance(data[c::3]) for c in range(3)) / 3
    lit = sum(any(data[i:i+3]) for i in range(0, len(data), 3))
    print(f"{path.stem}: variance={variance:.2f} lit_pixels={lit}/{width*height}", flush=True)
    assert (variance == 0 and lit == 0) if blank else (variance > min_variance and lit > min_lit), path
    return data


def render(name, *args, test_beat=True, blank=False, trace=False, cwd=None, min_variance=5, min_lit=100, env=None):
    path = evidence / f"{name}.png"
    cmd = [binary, *args, "--export-still-png", path, "--width", str(width),
           "--height", str(height), "--frames", "30"]
    if test_beat:
        cmd.append("--test-beat")
    if trace:
        cmd = ["strace", "-f", "-e", "trace=execve,execveat,connect", "-o", evidence / "silent.trace", *cmd]
    with (evidence / (name + ".log")).open("wb") as log:
        call(cmd, stderr=log, cwd=cwd, env=env)
    log = (evidence / (name + ".log")).read_text()
    assert all(line.startswith(("info: ", "MESA-EGL: warning:")) for line in log.splitlines()), log
    return metric(path, blank=blank, min_variance=min_variance, min_lit=min_lit)


@contextlib.contextmanager
def client(name, *args, env=None):
    r, w = os.pipe()
    try:
        with os.fdopen(r, "rb", buffering=0) as reader, (evidence / (name + ".log")).open("wb") as log:
            cmd = [binary, "--status-fd", str(w), *args]
            print("+", *cmd, flush=True)
            with process(cmd, pass_fds=(w,), stderr=log, env=env) as p:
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


def difference(a, b):
    return sum(abs(x-y) for x, y in zip(a, b, strict=True)) / len(a)


def output(name, action):
    reply = call(["swaymsg", "-r", "output", name, action], stdout=sp.PIPE).stdout
    assert all(result["success"] for result in json.loads(reply)), reply


def check_blend_math(root):
    # Constant shader outputs isolate the compositor from timing and PCM variation.
    # Use distinct, non-neutral palettes so swapping a texture or mode is observable.
    def swatch(name, color):
        preset = root / (name + ".milk")
        prefix = presets[0].read_text().split("comp_1=", 1)[0]
        preset.write_text(prefix + f"comp_1=`shader_body\ncomp_2=`{{\ncomp_3=`ret = float3{color};\ncomp_4=`}}\n")
        return preset

    a = swatch("swatch-a", (0.2, 0.4, 0.6))
    b = swatch("swatch-b", (0.8, 0.3, 0.1))
    # Expected at weight 0.5. Rounding into and out of textures may shift by 1.
    expected = {"mix": (128, 89, 89), "add": (153, 140, 166), "screen": (133, 125, 158),
                "multiply": (46, 66, 84), "difference": (102, 64, 140)}
    for mode in (*expected, "luma-key", "wipe"):
        path = evidence / f"swatch-{mode}.png"
        call([binary, "--preset", a, "--deck-b", b, "--blend-mode", mode,
              "--width", str(width), "--height", str(height), "--frames", "1", "--export-still-png", path])
        data = rgb(path)

        def pixel(x):
            index = (height // 2 * width + x) * 3
            return data[index:index+3]

        def matches(actual, target):
            return all(abs(x-y) <= 2 for x, y in zip(actual, target, strict=True))

        if mode == "wipe":
            assert matches(pixel(width // 4), (204, 77, 26)), (mode, list(pixel(width // 4)))
            assert matches(pixel(3 * width // 4), (51, 102, 153)), (mode, list(pixel(3 * width // 4)))
        else:
            # B's luma is about 0.39; smoothstep(0.2, 0.8) yields ~0.24.
            target = expected.get(mode, (69, 99, 138))
            assert matches(pixel(width // 2), target), (mode, list(pixel(width // 2)), target)
        print(mode, "RGB probes:", list(pixel(width // 4)), list(pixel(3 * width // 4)), flush=True)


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


def check_runtime_faults():
    shim = os.environ.get("PAPER_DROP_TEST_SHIM")
    if not shim:
        print("Optional EGL/Wayland fault injection not requested (PAPER_DROP_TEST_SHIM unset)", flush=True)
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


def exercise(root):
    check_helpers(root, evidence, client)
    check_runtime_faults()
    check_blend_math(root)
    check_mashup_compatibility(root)
    for p in presets:
        render(p.stem + "-silent", "--preset", p, test_beat=False, min_variance=50, min_lit=2000)
    rendered = [render(p.stem + "-beat", "--preset", p, min_variance=50, min_lit=2000) for p in presets]
    dual = render("dual-screen-k4-h45", "--preset", presets[0], "--deck-b", presets[1],
                  "--blend-mode", "screen", "--blend-weight", "0.5", "--kaleidoscope", "4", "--hue-shift", "45")
    for name, plain in zip(("A", "B"), rendered[:2], strict=True):
        mae = difference(dual, plain)
        print(f"dual vs. deck {name} alone: RGB mean absolute difference={mae:.2f}", flush=True)
        assert mae > 3
    for mode in ("mix", "add", "multiply", "difference", "luma-key", "wipe"):
        render("dual-" + mode, "--preset", presets[0], "--deck-b", presets[1], "--blend-mode", mode)
    render("black-grade", "--preset", presets[0], "--brightness", "0", blank=True)
    render("mashup", "--mashup", ",".join(map(str, (presets[0], presets[1], presets[2], presets[5]))))
    for name in ("seeded-mashup-a", "seeded-mashup-b"):
        render(name, "--mashup-dir", "presets", "--mashup-seed", "42")
    first = [line for line in (evidence / "seeded-mashup-a.log").read_text().splitlines() if line.startswith("info: mashup:")]
    assert first and first == [line for line in (evidence / "seeded-mashup-b.log").read_text().splitlines() if line.startswith("info: mashup:")], first
    print("same mashup seed selected the same four sources", flush=True)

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
        deadline = time.monotonic() + 8
        log = evidence / "rotation.log"
        while "06-deep-nebula" not in log.read_text():
            assert time.monotonic() < deadline, log.read_text()
            time.sleep(0.05)
        actual = [line for line in log.read_text().splitlines() if line.startswith("info: deck A:")][:len(presets)]
        assert actual == [f"info: deck A: {p}" for p in presets], actual
        print("preset rotation visited all six in sorted order", flush=True)


signal.signal(signal.SIGTERM, interrupt)
with tempfile.TemporaryDirectory(prefix="pd-", dir=os.getenv("PAPER_DROP_TEST_TMPDIR")) as tmp:
    root = Path(tmp)
    for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "SWAYSOCK", "I3SOCK",
                "PIPEWIRE_REMOTE", "PIPEWIRE_RUNTIME_DIR", "PAPER_DROP_PRESETS_DIR"):
        os.environ.pop(key, None)
    os.environ.update(HOME=tmp, XDG_RUNTIME_DIR=tmp, XDG_CONFIG_HOME=tmp, XDG_DATA_HOME=tmp,
                      XDG_STATE_HOME=tmp, XDG_CACHE_HOME=tmp, WLR_BACKENDS="headless",
                      WLR_LIBINPUT_NO_DEVICES="1", WLR_HEADLESS_OUTPUTS="2", WLR_RENDERER="pixman",
                      GIO_USE_VFS="local",
                      LIBGL_ALWAYS_SOFTWARE="1")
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
            exercise(root)
print("Headless Sway verification passed", flush=True)
