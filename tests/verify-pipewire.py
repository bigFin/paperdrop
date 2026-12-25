# SPDX-License-Identifier: GPL-3.0-only
"""Verify routing with synthetic nodes in private PipeWire/WirePlumber daemons."""
import contextlib
import json
import math
import os
from pathlib import Path
import select
import signal
import struct
import subprocess as sp
import sys
import tempfile
import threading
import time

binary = Path(sys.argv[1]).resolve()
evidence = Path(sys.argv[2]).resolve() if len(sys.argv) == 3 else None


def call(*argv):
    return sp.check_output(argv, text=True, timeout=6)


def wait_for(check):
    deadline = time.monotonic() + 8
    while True:
        value = check()
        if value:
            return value
        assert time.monotonic() < deadline, check
        time.sleep(0.075)


@contextlib.contextmanager
def process(*argv, **kwargs):
    p = sp.Popen(argv, **kwargs)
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


def graph():
    return json.loads(call("pw-dump", "-N"))


def properties(obj):
    return obj.get("info", {}).get("props", {})


def capture_links(pid):
    objects = graph()
    nodes = [o for o in objects if o["type"].endswith(":Node")]
    clients = [o["id"] for o in objects if o["type"].endswith(":Client")
               and str(properties(o).get("application.process.id")) == str(pid)]
    recordings = [o["id"] for o in nodes if properties(o).get("client.id") in clients
                  and properties(o).get("media.class") == "Stream/Input/Audio"]
    ports = {o["id"]: properties(o)["port.name"] for o in objects if o["type"].endswith(":Port")}
    links = [o["info"] for o in objects if o["type"].endswith(":Link")
             and o["info"]["input-node-id"] in recordings]
    return [(link["output-node-id"], ports[link["output-port-id"]], link["state"]) for link in links]


def node(name):
    return next((o["id"] for o in graph() if o["type"].endswith(":Node")
                 and properties(o).get("node.name") == name), None)


def create(name, kind):
    call("pw-cli", "create-node", "adapter", "{ factory.name = support.null-audio-sink"
         f" node.name = {name} media.class = {kind} audio.position = [ FL FR ] object.linger = true }}")
    return wait_for(lambda: node(name))


def ready():
    try:
        return "Settings" in call("wpctl", "status")
    except sp.CalledProcessError:
        return False


def captured_pid(parent):
    path = Path(f"/proc/{parent.pid}/task/{parent.pid}/children")
    for pid in (path.read_text().split() if path.exists() else []):
        cmdline = Path(f"/proc/{pid}/cmdline")
        try:
            if b"pw-record\0" in cmdline.read_bytes():
                return int(pid)
        except FileNotFoundError:
            pass


@contextlib.contextmanager
def server(runtime, name=None, media_class=None):
    config = runtime / "pipewire/pipewire.conf.d/90-paperdrop-race.conf"
    if name:
        config.parent.mkdir(parents=True, exist_ok=True)
        config.write_text('context.objects = [ { factory = adapter args = { '
                          'factory.name = support.null-audio-sink '
                          f'node.name = {name} media.class = {media_class} '
                          'audio.position = [ FL FR ] object.linger = true } } ]\n')
    else:
        config.unlink(missing_ok=True)
    with process("pipewire") as daemon:
        wait_for(lambda: (runtime / "pipewire-0").is_socket() and sp.run(
            ["pw-dump", "-N"], capture_output=True, timeout=2).returncode == 0)
        with process("wireplumber", "--profile=policy"):
            wait_for(ready)
            yield daemon


class MonitorLost(AssertionError):
    pass


class Links:
    def __init__(self, proc, phase, events):
        self.proc = proc
        self.phase = phase
        self.allowed = set()
        self.events = events
        self.errors = []
        self.consumer_error = None
        self.ready = threading.Event()
        self.stop_armed = threading.Event()
        self.stopped = False
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self.read, daemon=True)
        self.thread.start()

    def check(self, live=True):
        with self.lock:
            if self.consumer_error is not None:
                raise MonitorLost(f"{self.phase}: monitor consumer failed") from self.consumer_error
            assert not self.errors, self.errors
        if live and (not self.thread.is_alive() or self.proc.poll() is not None):
            raise MonitorLost(f"{self.phase}: monitor exited before intentional daemon shutdown (status {self.proc.poll()})")

    def wait_event(self, event):
        def observed():
            self.check()
            return event.is_set()
        wait_for(observed)

    def stop_daemon(self, daemon, *, crash=False):
        self.check()
        assert daemon.poll() is None, f"{self.phase}: daemon exited before fixture shutdown"
        # Arm intentional EOF on the monitor, but keep it reading the graph
        # until the daemon goes away. It acknowledges before we signal the daemon.
        self.proc.send_signal(signal.SIGUSR1)
        self.wait_event(self.stop_armed)
        if crash:
            daemon.kill()
        else:
            daemon.terminate()
        status = daemon.wait(timeout=5)
        expected = (-signal.SIGKILL,) if crash else (0, -signal.SIGTERM)
        assert status in expected, (self.phase, status)
        status = self.proc.wait(timeout=5)
        self.thread.join(timeout=5)
        self.check(live=False)
        assert status == 0 and not self.thread.is_alive(), (self.phase, status)
        self.stopped = True

    def allow(self, phase, *names):
        self.check()
        with self.lock:
            self.phase, self.allowed = phase, set(names)

    def read(self):
        try:
            self.consume(self.proc.stdout)
        except Exception as err:
            with self.lock:
                self.consumer_error = err

    def consume(self, lines):
        nodes = {}
        for line in lines:
            kind, *fields = line.rstrip("\n").split("\t")
            if kind == "ready":
                self.ready.set()
            elif kind == "stop-armed":
                self.stop_armed.set()
            elif kind == "node":
                nodes[fields[0]] = (fields[1], fields[2])
            elif kind == "remove":
                nodes.pop(fields[0], None)
            elif kind == "link":
                link_id, input_id, output_id = fields
                src, media = nodes.get(output_id, (None, None))
                dest = nodes.get(input_id, (None, None))[0]
                with self.lock:
                    event = {"phase": self.phase, "id": int(link_id), "source": src, "destination": dest,
                             "source_id": output_id, "destination_id": input_id, "media_class": media}
                    self.events.append(event)
                    # A missing endpoint is not evidence that a link was safe.
                    if src is None or dest is None or (dest == "paperdrop.audio-app" and
                            (src not in self.allowed or media != "Stream/Output/Audio")):
                        self.errors.append(event)
            else:
                raise ValueError(f"invalid monitor event: {line!r}")


def app_capture(runtime):
    os.environ.update(WLR_BACKENDS="headless", WLR_LIBINPUT_NO_DEVICES="1",
                      WLR_HEADLESS_OUTPUTS="2", WLR_RENDERER="pixman")
    config = runtime / "sway.conf"
    config.write_text("xwayland disable\noutput * mode 640x360\n")
    preset = runtime / "pcm-probe.milk"
    preset.write_text("MILKDROP_PRESET_VERSION=201\nPSVERSION=3\nPSVERSION_WARP=0\nPSVERSION_COMP=3\n"
                      "[preset00]\nfDecay=0.9\ncomp_1=`shader_body\ncomp_2=`{\n"
                      "comp_3=`ret = float3(0.2, 0.4, 0.6);\ncomp_4=`}\n")
    probe = runtime / "pcm-probe.so"
    proxy = runtime / "stream-proxy.so"
    monitor = runtime / "pw-monitor"
    includes = call("pkg-config", "--cflags", "projectM-4", "libpipewire-0.3").split()
    pw_libs = call("pkg-config", "--libs", "libpipewire-0.3").split()
    rpath = "-Wl,-rpath," + call("pkg-config", "--variable=libdir", "libpipewire-0.3").strip()
    sp.run(["cc", "-shared", "-fPIC", *includes, "-o", probe, "tests/pcm_probe.c", "tests/pipewire_race.c", "-ldl"], check=True)
    sp.run(["cc", "-shared", "-fPIC", "-DSTREAM_PROXY", *includes, "-o", proxy, "tests/pipewire_race.c",
            *pw_libs, rpath, "-ldl"], check=True)
    sp.run(["cc", *includes, "-o", monitor, "tests/pipewire_monitor.c", *pw_libs, rpath], check=True)
    noisy = runtime / "loud.pcm"
    quiet = runtime / "quiet.pcm"
    tone = b"".join(struct.pack("<hh", v, v) for i in range(48000)
                    for v in [int(20000 * math.sin(math.tau * 440 * i / 48000))])
    noisy.write_bytes(tone * 45)
    with quiet.open("wb") as f:
        f.truncate(len(tone) * 45)
    app_argv = ["--raw", "--rate", "48000", "--channels", "2", "--format", "s16"]
    log_root = evidence or runtime
    events = []

    @contextlib.contextmanager
    def watch(phase, daemon):
        with process(monitor, stdout=sp.PIPE, text=True) as proc:
            links = Links(proc, phase, events)
            links.wait_event(links.ready)
            try:
                yield links
            finally:
                if not links.stopped:
                    links.stop_daemon(daemon)

    def standins():
        sink = create("pd.app.sink", "Audio/Sink")
        mic = create("pd.app.mic", "Audio/Source")
        call("wpctl", "set-default", str(sink))
        call("wpctl", "set-default", str(mic))

    @contextlib.contextmanager
    def playback(label, file):
        props = f"{{ application.name = PD-App-{label} node.name = pd.app.{label} }}"
        with file.open("rb") as pcm, process("pw-play", "--target", "pd.app.sink", "-P", props,
                                             *app_argv, "-", stdin=pcm) as player:
            target = wait_for(lambda: next((o for o in graph() if o["type"].endswith(":Node")
                                            and properties(o).get("node.name") == f"pd.app.{label}"), None))
            assert player.poll() is None
            yield target["id"], properties(target)["object.serial"]

    def peaks(label):
        log = (log_root / f"pipewire-app-{label}.log").read_text()
        return [float(l.split()[-1]) for l in log.splitlines() if l.startswith("fixture pcm ")]

    @contextlib.contextmanager
    def renderer(label, app_name=None, **extra_env):
        r, w = os.pipe()
        with os.fdopen(r, "rb", buffering=0) as status, os.fdopen(w, "wb") as writer, \
                (log_root / f"pipewire-app-{label}.log").open("wb") as log:
            proc_env = dict(os.environ, LD_PRELOAD=str(probe), LP_NUM_THREADS="2", **extra_env)
            audio = ["--audio", "--audio-app", app_name] if app_name else []
            with process(binary, *audio, "--fps", "30", "--output", "HEADLESS-1",
                         "--preset", preset, "--status-fd", str(w), pass_fds=(w,), env=proc_env, stderr=log) as app:
                writer.close()
                deadline = time.monotonic() + 18
                while True:
                    assert select.select([status], [], [], max(0, deadline - time.monotonic()))[0], (label, app.poll(), "status timeout")
                    line = status.readline()
                    if line == b"READY\n":
                        break
                    assert line == b"WAITING_FOR_OUTPUT\n" and time.monotonic() < deadline, (label, line, app.poll())
                yield app
                assert app.poll() is None
                app.terminate()
                assert app.wait(timeout=8) == 0

    def assert_capture(app, target):
        links = wait_for(lambda: current if len(current := capture_links(app.pid)) == 2 and
                         all(link[2] == "active" for link in current) else None)
        assert all(link[0] == target for link in links) and not captured_pid(app), links
        return links

    def silent(label, after=0):
        # Ignore one probe window which can straddle the state change.
        values = wait_for(lambda: peaks(label)[after + 1:] if len(peaks(label)) >= after + 3 else None)
        assert max(values) == 0, (label, values)
        return max(values)

    def by_name(name):
        return next((o for o in graph() if o["type"].endswith(":Node") and properties(o).get("node.name") == name), None)

    def serial(name, media_class):
        ob = wait_for(lambda: by_name(name))
        props = properties(ob)
        assert props["media.class"] == media_class, props
        return int(props["object.serial"])

    with (log_root / "pipewire-sway.log").open("wb") as log, process("sway", "-c", config, stdout=log, stderr=log):
        wayland = wait_for(lambda: next((p for p in runtime.glob("wayland-*") if p.is_socket()), None))
        ipc = wait_for(lambda: next((p for p in runtime.glob("sway-ipc.*.sock") if p.is_socket()), None))
        os.environ.update(WAYLAND_DISPLAY=wayland.name, SWAYSOCK=str(ipc))
        wait_for(lambda: any(o["name"] == "HEADLESS-1" and o["active"]
                             for o in json.loads(call("swaymsg", "-r", "-t", "get_outputs"))))
        denied = runtime / "denied-dlopen"
        with renderer("silent", PD_PW_DENY_LIBRARY="1", PD_PW_DLOPEN_TRACE=str(denied)):
            assert not denied.exists()
        with renderer("library-missing", "PD-App-A", PD_PW_DENY_LIBRARY="1", PD_PW_DLOPEN_TRACE=str(denied)):
            assert silent("library-missing") == 0
            trace = denied.read_text().splitlines()
            assert len(trace) == 2 and trace[0] == "libpipewire-0.3.so.0" and trace[1].endswith("/../lib/libpipewire-0.3.so.0"), trace
            assert "library unavailable" in (log_root / "pipewire-app-library-missing.log").read_text()

        # Negative control: an unarmed daemon loss must make C exit nonzero
        # and fail the same watch context used for positive tests.
        try:
            with server(runtime) as daemon, watch("monitor-negative-disconnect", daemon) as links:
                daemon.kill()
                assert daemon.wait(timeout=5) == -signal.SIGKILL
                early_status = links.proc.wait(timeout=5)
                assert early_status > 0, early_status
        except MonitorLost as exc:
            assert "exited before intentional daemon shutdown" in str(exc), exc
        else:
            raise AssertionError("fixture accepted a disconnected monitor")
        # A malformed line must also fail on the main test thread.
        with process(sys.executable, "-c", "print('broken-fixture-event')", stdout=sp.PIPE, text=True) as proc:
            malformed = Links(proc, "monitor-negative-consumer", events)
            malformed.thread.join(timeout=5)
            try:
                malformed.check(live=False)
            except MonitorLost as exc:
                assert isinstance(exc.__cause__, ValueError), exc
            else:
                raise AssertionError("fixture swallowed monitor consumer exception")

        fallback_trace = runtime / "fallback-dlopen"
        with server(runtime) as daemon, watch("A-absent", daemon) as links:
            standins()
            with playback("B", quiet), renderer("A", "pd-APP-a", PD_PW_FORCE_FALLBACK="1",
                                                PD_PW_DLOPEN_TRACE=str(fallback_trace)) as a:
                silent("A")
                assert not capture_links(a.pid)
                links.allow("A-playing", "pd.app.A")
                with playback("A", noisy) as (node_a, serial_a):
                    a_links = assert_capture(a, node_a)
                    wait_for(lambda: max(peaks("A"), default=0) > 0.5)
                    fallback = fallback_trace.read_text().splitlines()
                    assert len(fallback) == 2 and fallback[0] == trace[0] and fallback[1] == trace[1], fallback
                wait_for(lambda: not by_name("paperdrop.audio-app"))
                links.allow("A-disconnected")
                disconnect = silent("A", len(peaks("A")))
                links.allow("A-reconnected", "pd.app.A")
                with playback("A", noisy) as (node_restarted, serial_restarted):
                    assert serial_restarted != serial_a
                    assert_capture(a, node_restarted)
                    i = len(peaks("A"))
                    wait_for(lambda: max(peaks("A")[i:], default=0) > 0.5)
            with playback("A", noisy), playback("B", quiet) as (node_b, _):
                links.allow("B-playing", "pd.app.B")
                with renderer("B", "PD-App-B") as b:
                    b_links = assert_capture(b, node_b)
                    b_peak = silent("B", len(peaks("B")))
                wait_for(lambda: not by_name("paperdrop.audio-app"))
                links.allow("nonexistent")
                with renderer("missing", "nonexistent") as missing:
                    absent = silent("missing")
                    assert not capture_links(missing.pid)

                routing_cases = {"node-mic": {"PIPEWIRE_NODE": str(serial("pd.app.mic", "Audio/Source"))},
                                 "node-sink": {"PIPEWIRE_NODE": str(serial("pd.app.sink", "Audio/Sink"))},
                                 "node-empty": {"PIPEWIRE_NODE": ""},
                                 "autoconnect": {"PIPEWIRE_AUTOCONNECT": "true"}}
                for decoy in ("mic", "sink"):
                    target = routing_cases["node-" + decoy]["PIPEWIRE_NODE"]
                    routing_cases["props-" + decoy] = {"PIPEWIRE_PROPS": f'{{ target.object = "{target}" node.dont-fallback = false }}'}
                override_peaks = {}
                for case, settings in routing_cases.items():
                    label = f"override-{case}"
                    links.allow(label)
                    lookup = runtime / f"{label}-dlopen"
                    with renderer(label, "PD-App-A", PD_PW_DLOPEN_TRACE=str(lookup), **settings) as blocked:
                        override_peaks[case] = silent(label)
                        assert not lookup.exists() and not capture_links(blocked.pid), case
                        needle = f"disabled by {next(iter(settings))} routing override"
                        assert (log_root / f"pipewire-app-{label}.log").read_text().count(needle) == 1

        # Start the renderer with no server, then kill its connection during active PCM.
        with renderer("active-crash", "PD-App-A") as a:
            unavailable = silent("active-crash")
            assert "retrying in silence" in (log_root / "pipewire-app-active-crash.log").read_text()
            with server(runtime) as daemon, watch("before-active-crash", daemon) as links:
                standins()
                links.allow("before-active-crash", "pd.app.A")
                with playback("A", noisy) as (target, _):
                    assert_capture(a, target)
                    wait_for(lambda: max(peaks("active-crash")) > 0.5)
                    links.stop_daemon(daemon, crash=True)
            after_crash = silent("active-crash", len(peaks("active-crash")))
            with server(runtime) as daemon, watch("after-active-crash-no-app", daemon) as links:
                standins()
                silent("active-crash", len(peaks("active-crash")))
                assert not capture_links(a.pid)
                links.allow("after-active-crash-recovery", "pd.app.A")
                with playback("A", noisy) as (target, _):
                    assert_capture(a, target)
                    i = len(peaks("active-crash"))
                    wait_for(lambda: max(peaks("active-crash")[i:], default=0) > 0.5)

        races = {}
        for label, media in (("mic", "Audio/Source"), ("sink", "Audio/Sink")):
            scenario = f"serial-reuse-{label}"
            entered, release = runtime / f"{scenario}-entered", runtime / f"{scenario}-release"
            with contextlib.ExitStack() as renderer_scope:
                try:
                    with server(runtime, "pd.app.A", "Stream/Output/Audio") as daemon, watch(f"{scenario}-paused", daemon):
                        original = serial("pd.app.A", "Stream/Output/Audio")
                        a = renderer_scope.enter_context(renderer(scenario, "pd.app.A", PD_PW_STREAM_PROXY=str(proxy),
                                                                  PD_PW_ENTERED=str(entered), PD_PW_RELEASE=str(release)))
                        wait_for(lambda: entered.exists() and entered.stat().st_size)
                        assert int(entered.read_text()) == original
                        assert not capture_links(a.pid)
                    with server(runtime, "pd.race.decoy", media) as daemon, watch(f"{scenario}-released", daemon) as links:
                        replacement = serial("pd.race.decoy", media)
                        assert replacement == original, (scenario, original, replacement)
                        # Subscribe on the replacement server before the old
                        # connection gets to send its stale target request.
                        release.touch()
                        silence = silent(scenario, len(peaks(scenario)))
                        assert not capture_links(a.pid)
                        create("pd.app.sink", "Audio/Sink")
                        links.allow(f"{scenario}-recovered", "pd.app.A")
                        with playback("A", noisy) as (target, recovered_serial):
                            assert recovered_serial != original
                            assert_capture(a, target)
                            i = len(peaks(scenario))
                            wait_for(lambda: max(peaks(scenario)[i:], default=0) > 0.5)
                        races[label] = {"original_serial": original, "replacement_serial": replacement,
                                        "replacement_class": media, "pcm_before_recovery": silence,
                                        "recovered_serial": recovered_serial}
                finally:
                    release.touch()

    app_links = [e for e in events if e["destination"] == "paperdrop.audio-app"]
    assert {e["phase"] for e in app_links} == {"A-playing", "A-reconnected", "B-playing", "before-active-crash",
                                               "after-active-crash-recovery", "serial-reuse-mic-recovered",
                                               "serial-reuse-sink-recovered"}, app_links
    receipt = {"loud_peak": max(peaks("A")), "silent_peak": b_peak, "missing_peak": absent,
               "disconnect_peak": disconnect, "unavailable_socket_peak": unavailable,
               "after_crash_peak": after_crash, "library_fallback": fallback[1], "a_links": a_links, "b_links": b_links,
               "race_tests": races, "routing_override_peaks": override_peaks,
               "monitor_negative_tests": {"unexpected_disconnect_status": early_status, "consumer_error_propagated": True},
               "link_events": len(events), "app_link_events": len(app_links), "wrong_links": 0}
    if evidence:
        (evidence / "pipewire-app-results.json").write_text(json.dumps(receipt, indent=2) + "\n")
        (evidence / "pipewire-link-events.json").write_text(json.dumps(events, indent=2) + "\n")
    print("Private PipeWire app capture:", json.dumps(receipt), flush=True)


def interrupt(*_):
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, interrupt)
if evidence:
    evidence.mkdir(parents=True, exist_ok=False)
with tempfile.TemporaryDirectory(prefix="pd-pw-", dir=os.getenv("PAPERDROP_TEST_TMPDIR")) as tmp:
    runtime = Path(tmp)
    for key in ("PIPEWIRE_CONFIG_DIR", "WIREPLUMBER_CONFIG_DIR", "PIPEWIRE_REMOTE", "PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER",
                "PIPEWIRE_NODE", "PIPEWIRE_PROPS", "PIPEWIRE_AUTOCONNECT",
                "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "DISPLAY", "SWAYSOCK", "I3SOCK"):
        os.environ.pop(key, None)
    os.environ.update(HOME=tmp, XDG_RUNTIME_DIR=tmp, XDG_CONFIG_HOME=tmp, XDG_CACHE_HOME=tmp,
                      XDG_DATA_HOME=tmp, XDG_STATE_HOME=tmp, GIO_USE_VFS="local", LIBGL_ALWAYS_SOFTWARE="1")
    with process("pipewire"):
        wait_for(lambda: (runtime / "pipewire-0").is_socket())
        # The policy profile omits hardware monitoring; no physical source is used.
        with process("wireplumber", "--profile=policy"):
            wait_for(ready)
            sink = create("pd.sink", "Audio/Sink")
            mic = create("pd.source", "Audio/Source/Virtual")
            call("wpctl", "set-default", str(sink))
            call("wpctl", "set-default", str(mic))
            print(call("wpctl", "inspect", "@DEFAULT_AUDIO_SINK@"), flush=True)
            print(call("wpctl", "inspect", "@DEFAULT_AUDIO_SOURCE@"), flush=True)
            for source, expected_node in (("desktop", sink), ("mic", mic)):
                png = runtime / f"{source}.png"
                with process(binary, "--audio", "--audio-source", source,
                             "--preset", "presets/01-everforest-pulse.milk",
                             "--export-still-png", png, "--width", "320", "--height", "180", "--frames", "240") as app:
                    pid = wait_for(lambda: captured_pid(app))
                    links = wait_for(lambda: [link for link in capture_links(pid) if link[2] == "active"])
                    print(source, links, flush=True)
                    assert len(links) == 2 and all(link[0] == expected_node for link in links), links
                    if source == "desktop":
                        assert all(link[1].startswith("monitor_") for link in links), links
                        call("pw-cli", "destroy", str(sink))
                        wait_for(lambda: not capture_links(pid))
                        time.sleep(0.6)  # Let WirePlumber handle link loss while the virtual mic still exists.
                        assert not capture_links(pid) and node("pd.source") == mic
                        print("desktop sink removal did not link the microphone", flush=True)
                    assert app.wait(timeout=10) == 0 and png.stat().st_size > 1000
    app_capture(runtime)
print("Private PipeWire verification passed", flush=True)
