"""Synchronous local BorgVR renderer session. Uses only Python's standard library."""
import base64
import json
from pathlib import Path
import subprocess


class RendererError(RuntimeError):
    """A failed GSC submission. Earlier successful commands are not rolled back."""


class RendererSession:
    """One local process and one lazy Vulkan device. Use as a context manager.

    An optional on_prompt(dataset_id, question, png_base64, visualization)
    callback returns text. It must not issue nested calls on the same session.
    """

    def __init__(self, binary, directory="."):
        self._process = subprocess.Popen(
            [Path(binary).resolve(strict=True), "-d", ".", "--gsc-session"],
            cwd=directory, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self._busy = False

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def close(self):
        process = self._process
        if process.stdin.closed:
            return
        try:
            process.stdin.close()  # EOF ends the session
            process.wait(timeout=10)
        except (BrokenPipeError, subprocess.TimeoutExpired):
            process.kill()
            process.wait()
        finally:
            process.stdout.close()

    def execute(self, source, on_prompt=None):
        """Run complete GSC instructions and return the log as text."""
        return self._request(b"RUN " + base64.b64encode(source.encode()), on_prompt)

    def run_file(self, path, on_prompt=None):
        """Run a local script. Relative paths refer to the session directory."""
        return self._request(b"FILE " + base64.b64encode(str(path).encode()), on_prompt)

    def catalog(self):
        """Only public identifiers and descriptions, never filesystem paths."""
        def decode(value):
            return base64.b64decode(value, validate=True).decode("utf-8")
        return {decode(key): decode(text) for key, text in
                (row.split(":", 1) for row in self._request(b"CATALOG", None).splitlines())}

    def reset(self, *, keep_device=False):
        """Drop all state, optionally keeping the selected Vulkan device warm."""
        self._request(b"CLEAR" if keep_device else b"RESET", None)

    def _send(self, line):
        self._process.stdin.write(line + b"\n")
        self._process.stdin.flush()

    def _request(self, request, on_prompt):
        if self._busy or self._process.stdin.closed:
            raise RuntimeError("renderer session is busy or closed")
        self._busy = True
        try:
            return self._exchange(request, on_prompt)
        except RendererError:
            raise  # ERROR is a complete reply; the next submission is safe
        except BaseException:
            self.close()
            raise
        finally:
            self._busy = False

    def _exchange(self, request, on_prompt):
        self._send(request)
        output = bytearray()
        failure = None
        for line in self._process.stdout:
            tag, _, data = line.rstrip(b"\r\n").partition(b" ")
            if tag == b"LOG":
                output.extend(base64.b64decode(data, validate=True))
            elif tag == b"DONE":
                return output.decode(errors="replace")
            elif tag == b"ERROR":
                message = base64.b64decode(data, validate=True).decode(errors="replace")
                if failure is not None:
                    raise RendererError(str(failure)) from failure
                raise RendererError(message)
            elif tag == b"BVR1":
                ident, question, png, state = data.split()
                try:
                    if on_prompt is None:
                        raise ValueError("GSC prompt requires an on_prompt callback")
                    text = on_prompt(base64.b64decode(ident).decode(),
                                     base64.b64decode(question).decode(), png.decode("ascii"),
                                     json.loads(base64.b64decode(state)))
                    reply = b"OK " + base64.b64encode(text.encode())
                except Exception as error:
                    # The child is waiting for an answer. Cancel and consume its ERROR.
                    failure = error
                    reply = b"CANCEL"
                self._send(reply)
            else:
                raise RuntimeError("unexpected renderer session message")
        raise RuntimeError("renderer process exited without a result")
