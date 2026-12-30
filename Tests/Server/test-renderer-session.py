"""Use a real Vulkan device to test the Python binding and the native server shell."""
import base64
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "BORGVRServerCPP/Renderer"))
from session import RendererError, RendererSession


def rejected(command, message):
    try:
        command()
    except RendererError as error:
        assert message in str(error), error
    else:
        raise AssertionError("expected error: " + message)


def uploads(log):
    return [int(n) for n in re.findall(r"uploads=(\d+)", log)]


def test(binary, dataset, work):
    path = json.dumps(dataset.as_posix().replace("$", "$$"), ensure_ascii=False)
    initial = f'''brickcache 64
opendataset {path}
rendersize 512 512
setdir output
addrotationy 35
set label "Grüße"
set pose getstate transform.rotation
smoothstep 0 0.21 0.12
screenshot first.png
'''
    (work / "start here.gsc").write_text(initial, encoding="utf-8")
    (work / "next.gsc").write_text('''set current getstate transform.rotation
if $current == $pose
  log "$label"
endif
screenshot second.png
''', encoding="utf-8")
    folder = work / "output"
    start = time.monotonic()
    with RendererSession(binary, work) as session:
        cold = session.run_file("start here.gsc")
        first = time.monotonic()
        warm = session.run_file("next.gsc")
        second = time.monotonic()
        assert "Grüße" in warm and uploads(cold)[0] > 0 and uploads(warm) == [0], (cold, warm)
        reference = (folder / "first.png").read_bytes()
        assert reference == (folder / "second.png").read_bytes()
        print(session.execute("vkinfo").strip(), "Python: start+open+PNG %.1f ms, warm PNG %.1f ms" %
              ((first-start)*1000, (second-first)*1000), "uploads", uploads(cold + warm))
        session.execute("set before capture 256")
        session.execute("clip 0.5 1 0 1 0 1")
        diff = session.execute("set after capture 256 true $before\nset d difference $before $after\nlog $d")
        assert float(diff) > 0
        session.execute("savecapture $before earlier.png\nresetclip")
        assert (folder / "earlier.png").is_file()
        rejected(lambda: session.execute("repeat 2 as label\nsetscale -1\nendrepeat"), "line 2")
        rejected(lambda: session.execute("opendataset absent.data"), "line 1")
        rejected(lambda: session.execute("clip 0.5 0 0 1 1 1"), "inverted")
        assert session.execute("log $label") == "Grüße\n"
        rejected(lambda: session.execute("prompt disabled"), "on_prompt")
        rejected(lambda: session.execute("vkdevice 0"), "before first")

        def callback(ident, question, picture, view):
            assert ident and question == "Test" and view
            assert base64.b64decode(picture).startswith(b"\x89PNG")
            return "DONE\nERROR\nreset"

        session.execute("set reply prompt Test", on_prompt=callback)
        assert session.execute("log $reply") == "DONE\nERROR\nreset\n"
        assert uploads(session.execute("brickcache 32\nscreenshot recovered.png")) == [0]
        assert reference == (folder / "recovered.png").read_bytes()
        assert uploads(session.run_file("start here.gsc")) == uploads(cold)
        session.reset(keep_device=True)
        rejected(lambda: session.execute("vkdevice 0"), "before first")
        rejected(lambda: session.execute("screenshot missing.png"), "open dataset")
        rejected(lambda: session.execute("log $label"), "undefined variable")
        assert uploads(session.run_file("start here.gsc")) == uploads(cold)
        session.reset()
        session.execute("vkdevice 0")
        assert session.execute("set ready getstate rendererReady\nlog $ready") == "false\n"

    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    commands = '''gsc "start here.gsc"
gsc -e set label continued
gsc next.gsc
gsc --reset
gsc -e set ready getstate rendererReady
gsc -e log "after reset: $ready"
q
'''
    result = subprocess.run([binary, "-d", ".", "-p", str(port)], input=commands, cwd=work,
                            env=dict(os.environ, BORGVR_SERVER_PASSWORD=secrets.token_hex(16)),
                            capture_output=True, text=True, timeout=90, check=True)
    assert "continued" in result.stdout and "after reset: false" in result.stdout, result
    assert uploads(result.stdout) == uploads(cold + warm), result
    assert (folder / "second.png").read_bytes() == reference
    print("Shell: uploads", uploads(result.stdout), "session tests passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as work:
        test(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(work))
