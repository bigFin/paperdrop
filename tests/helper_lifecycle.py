# SPDX-License-Identifier: GPL-3.0-only
"""Exercise helper ownership with direct, non-forking test executables."""
import ctypes
import json
import os
from pathlib import Path
import signal
import sys
import time


def wait_for(check, timeout=8):
    end = time.monotonic() + timeout
    while True:
        value = check()
        if value:
            return value
        assert time.monotonic() < end, check
        time.sleep(0.02)


def children(pid):
    return Path(f"/proc/{pid}/task/{pid}/children").read_text().split()


def state(pid):
    try:
        return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]
    except FileNotFoundError:
        return None


def check_helpers(root, evidence, client):
    # Reap orphaned test children ourselves, even on hosts whose PID 1 does not.
    libc = ctypes.CDLL(None, use_errno=True)
    assert libc.prctl(36, 1, 0, 0, 0) == 0  # PR_SET_CHILD_SUBREAPER
    helpers = root / "helpers"
    helpers.mkdir()
    body = f"#!{sys.executable}\n" + '''import json, os, pathlib, signal, time
name = pathlib.Path(__file__).name
marker = pathlib.Path(os.environ['PD_HELPER_MARKER'] + '.' + name)
marker.write_text(json.dumps([os.getpid(), list(signal.pthread_sigmask(signal.SIG_BLOCK, []))]))
if name == 'wpctl' and os.environ['PD_HELPER_MODE'] != 'stall':
    print('  * node.name = "fixture.sink"\\n  * media.class = "Audio/Sink"\\n  * object.serial = "81"')
else:
    if os.environ['PD_HELPER_MODE'] in ('stall', 'eof'):
        os.close(1)
    time.sleep(30)
'''
    for name in ("wpctl", "pw-record"):
        path = helpers / name
        path.write_text(body)
        path.chmod(0o755)

    def environment(name, mode):
        return dict(os.environ, PATH=str(helpers), PD_HELPER_MODE=mode,
                    PD_HELPER_MARKER=str(root / (name + ".json")))

    def marker(env, name="wpctl"):
        path = Path(env["PD_HELPER_MARKER"] + "." + name)
        value = wait_for(lambda: json.loads(path.read_text()) if path.exists() and path.stat().st_size else None)
        pid, mask = value
        assert signal.SIGINT not in mask and signal.SIGTERM not in mask, mask
        return pid

    def cleanup_orphan(pid):
        if state(pid) not in (None, "Z"):
            os.kill(pid, signal.SIGKILL)
        try:
            os.waitpid(pid, 0)
        except ChildProcessError:
            pass

    # Repeated sampling while the renderer remains alive rules out a persistent zombie.
    with client("missing-wpctl", "--audio", "--output", "NO-SUCH-OUTPUT", env=dict(os.environ, PATH="")) as (app, expect):
        expect(b"WAITING_FOR_OUTPUT")
        for _ in range(20):
            assert app.poll() is None and children(app.pid) == []
            time.sleep(0.02)
        assert "WpctlNotFound" in (evidence / "missing-wpctl.log").read_text()
        print("missing wpctl: zero children/zombies in 20 /proc samples", flush=True)

    env = environment("timeout", "stall")
    before = time.monotonic()
    with client("stalled-wpctl-timeout", "--audio", "--output", "NO-SUCH-OUTPUT", env=env) as (app, expect):
        pid = marker(env)
        expect(b"WAITING_FOR_OUTPUT")
        duration = time.monotonic() - before
        assert 1.8 <= duration < 5 and state(pid) is None and not children(app.pid), duration
        assert "WpctlTimeout" in (evidence / "stalled-wpctl-timeout.log").read_text()
        print(f"stalled wpctl: timed out and reaped in {duration:.3f}s", flush=True)

    env = environment("interrupt", "stall")
    with client("stalled-wpctl-sigterm", "--audio", env=env) as (app, _):
        pid = marker(env)
        before = time.monotonic()
        app.terminate()
        assert app.wait(timeout=1) == 0 and state(pid) is None
        print(f"SIGTERM during wpctl: renderer exited and helper reaped in {time.monotonic()-before:.3f}s", flush=True)

    for name, mode in (("wpctl", "stall"), ("pw-record", "hold")):
        env = environment(name, mode)
        with client(name + "-pdeathsig", "--audio", "--output", "NO-SUCH-OUTPUT", env=env) as (app, expect):
            if name == "pw-record":
                expect(b"WAITING_FOR_OUTPUT")
            pid = marker(env, name)
            try:
                assert state(pid) not in (None, "Z") and str(pid) in children(app.pid)
                app.kill()
                assert app.wait(timeout=3) == -signal.SIGKILL
                wait_for(lambda: state(pid) in (None, "Z"), timeout=1)
                reaped, status = os.waitpid(pid, 0)
                assert reaped == pid and os.waitstatus_to_exitcode(status) == -signal.SIGKILL
                print(f"renderer SIGKILL: {name} received SIGKILL via parent death; adopted and reaped", flush=True)
            finally:
                cleanup_orphan(pid)

    for mode in ("hold", "eof"):
        env = environment("idle-" + mode, mode)
        # Give each helper its own marker; even a fast EOF cannot overwrite it.
        env["PD_HELPER_MARKER"] = str(root / ("idle-" + mode + ".json"))
        with client("recorder-" + mode, "--audio", "--output", "NO-SUCH-OUTPUT", env=env) as (app, expect):
            expect(b"WAITING_FOR_OUTPUT")
            pid = marker(env, "pw-record")
            if mode == "hold":
                assert str(pid) in children(app.pid)
                os.kill(pid, signal.SIGTERM)  # Also verifies the recorder signal mask.
            wait_for(lambda: state(pid) is None and not children(app.pid), timeout=2)
            assert app.poll() is None
            print(f"idle/no-output recorder {mode}: reaped; renderer stayed alive", flush=True)
