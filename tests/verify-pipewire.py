# SPDX-License-Identifier: GPL-3.0-only
"""Verify routing with synthetic nodes in private PipeWire/WirePlumber daemons."""
import contextlib
import json
import os
from pathlib import Path
import signal
import subprocess as sp
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()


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


def interrupt(*_):
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, interrupt)
with tempfile.TemporaryDirectory(prefix="pd-pw-", dir=os.getenv("PAPER_DROP_TEST_TMPDIR")) as tmp:
    runtime = Path(tmp)
    for key in ("PIPEWIRE_CONFIG_DIR", "WIREPLUMBER_CONFIG_DIR", "PIPEWIRE_REMOTE", "PIPEWIRE_RUNTIME_DIR", "PULSE_SERVER"):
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
print("Private PipeWire verification passed", flush=True)
