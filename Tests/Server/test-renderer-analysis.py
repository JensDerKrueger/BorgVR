"""Exercise the headless renderer, including HTTP framing, without a model or credentials."""
import base64
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import threading


class Model(BaseHTTPRequestHandler):
    def do_POST(self):
        assert self.path == "/v1/chat/completions"
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert request["model"] == "test"
        message, = request["messages"]
        question, image = message["content"]
        assert question["text"].startswith("This image is a volume rendering.")
        header, data = image["image_url"]["url"].split(",")
        assert header == "data:image/png;base64"
        png = base64.b64decode(data, validate=True)
        assert png[:8] == b"\x89PNG\r\n\x1a\n"
        assert struct.unpack(">II", png[16:24]) == (512, 512)
        self.server.pictures.add(png)
        self.server.calls += 1
        self.send_response(200)
        self.end_headers()
        choice = {"message": {"content": "Test\nunknown_command"}, "finish_reason": "stop"}
        self.wfile.write(json.dumps({"choices": [choice]}).encode())


def test(binary, fixtures, work, server):
    adapter = Path(__file__).resolve().parents[2] / "BORGVRServerCPP/Renderer/analyze.py"
    color = fixtures / "0A000000-0000-4000-8000-000000000004.data"
    command = [sys.executable, adapter, "--binary", binary, "--model", "test",
               "--endpoint", f"http://127.0.0.1:{server.server_port}/v1", "--output", work]
    run = subprocess.run(command + [fixtures / "c60_32.data", color], check=True,
                         stdout=subprocess.PIPE, text=True)
    scalar, rgba = map(Path, run.stdout.splitlines())
    assert server.calls == 15 and len(server.pictures) >= 6
    for path, count in [(scalar, 12), (rgba, 3)]:
        rows = [json.loads(line) for line in path.read_text().splitlines()]
        assert len(rows) == count and all(row["dataset"] == path.parent.name for row in rows)
        assert all(row["description"] == "Test\nunknown_command" for row in rows)
        assert len({json.dumps(row["visualization"]) for row in rows}) == count
    failed = subprocess.run(command + ["--max-calls", "1", color], stderr=subprocess.PIPE)
    assert failed.returncode and b"budget exhausted" in failed.stderr
    assert set(work.rglob("*.jsonl")) == {scalar, rgba}
    (work / "view.json").write_text(json.dumps(rows[0]["visualization"]))
    script = work / "test.gsc"
    script.write_text(f'''setdir "{work.as_posix()}"
set fov getstate renderingOptions.screenFieldOfViewDegrees
opendataset "{color.as_posix()}"
loadstate view.json
set dims getstate dataset.dimensions
log "$dims"
waitloaded 10
waitframes 2
waitidle
showmissingbricks false
set missing getstate renderingOptions.missingBricksVisible
log "$missing"
reset
rendersize 5120 512
screenshot before.png true 480
neweditstate cut
erasevolume .032 .032 .032 .022
waitvolumeedits
reset
screenshot after.png true 480
selecteditstate original
screenshot restored.png true 480
''')
    batch = [binary, "-d", work, "--gsc", script]
    rendered = subprocess.run(batch, check=True, stdout=subprocess.PIPE, text=True)
    assert {"false", "[64,64,64]"}.issubset(rendered.stdout.splitlines())
    before = (work / "before.png").read_bytes()
    assert struct.unpack(">II", before[16:24]) == (480, 48)
    assert (work / "after.png").read_bytes() != before
    assert (work / "restored.png").read_bytes() == before
    script.write_text("prompt test\n")
    denied = subprocess.run(batch, capture_output=True)
    assert denied.returncode and b"explicit analysis adapter" in denied.stdout + denied.stderr
    print("Analysis, budget, state replay, resize and ASTC editing OK")


if __name__ == "__main__":
    with HTTPServer(("127.0.0.1", 0), Model) as server, tempfile.TemporaryDirectory() as work:
        server.calls = 0
        server.pictures = set()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            test(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), Path(work), server)
        finally:
            server.shutdown()
