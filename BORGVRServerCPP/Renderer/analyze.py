"""Opt-in, local batch analysis for the BorgVR Vulkan renderer. Standard library only."""
import argparse
import json
import os
from pathlib import Path
import ssl
import tempfile
import time
import urllib.parse
import urllib.request
import uuid

if __package__:
    from .session import RendererSession
else:
    from session import RendererSession


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None  # never forward images or credentials to a different URL


def client(args):
    url = urllib.parse.urlsplit(args.endpoint)
    if not url.hostname or url.username or url.password or url.query or url.fragment:
        raise ValueError("expected an API base URL without credentials or query")
    if url.scheme != "https" and not (url.scheme == "http" and url.hostname in ("127.0.0.1", "::1")):
        raise ValueError("use HTTPS or a literal loopback HTTP address")
    context = ssl.create_default_context(cafile=args.ca)
    opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=context), NoRedirect())
    headers = {"Content-Type": "application/json"}
    if args.token_file:
        headers["Authorization"] = "Bearer " + args.token_file.read_text().strip()

    def ask(question, png):
        body = {"model": args.model, "temperature": 0, "max_tokens": 512,
                "messages": [{"role": "user", "content": [
                    {"type": "text", "text": question},
                    {"type": "image_url", "image_url": {"url": "data:image/png;base64," + png}}]}]}
        request = urllib.request.Request(args.endpoint.rstrip("/") + "/chat/completions",
                                         json.dumps(body).encode(), headers)
        with opener.open(request, timeout=args.timeout) as response:
            choice = json.loads(response.read(2**20))["choices"][0]
        text = choice["message"]["content"]
        if choice.get("finish_reason") != "stop" or not isinstance(text, str) or not text.strip():
            raise RuntimeError("model did not return a complete description")
        return text.strip()

    return ask


def analyze(args, source, ask, session):
    path = source.resolve(strict=True).as_posix()
    if "\n" in path or "\r" in path:
        raise ValueError("invalid input path")
    operand = json.dumps(path.replace("$", "$$"), ensure_ascii=False)
    records = []

    def observe(ident, question, picture, view):
        if len(records) >= args.max_calls:
            raise RuntimeError("request budget exhausted")
        dataset = str(uuid.UUID(ident)).upper()
        if records and dataset != records[0]["dataset"]:
            raise RuntimeError("one dataset per analysis required")
        start = time.monotonic()
        text = ask(question, picture)
        elapsed = time.monotonic() - start
        records.append({"dataset": dataset, "model": args.model, "question": question,
                        "description": text, "seconds": elapsed, "visualization": view})
        return text

    session.execute("opendataset " + operand)
    session.run_file(args.script.resolve(strict=True), on_prompt=observe)
    if not records:
        raise RuntimeError("analysis produced no observations")

    # Publish only complete runs. Preserve earlier evidence; no images or credentials on disk.
    folder = args.output / records[0]["dataset"]
    folder.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", dir=folder, encoding="utf-8", delete=False) as out:
        for item in records:
            out.write(json.dumps(item, ensure_ascii=False, separators=(",", ":")) + "\n")
    result = folder / (str(uuid.uuid4()) + ".jsonl")
    os.replace(out.name, result)
    print(result, flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--binary", required=True, type=Path)
    p.add_argument("--script", type=Path, default=Path(__file__).with_name("analysis.gsc"))
    p.add_argument("--output", required=True, type=Path)
    p.add_argument("--endpoint", required=True, help="OpenAI-compatible HTTPS base URL ending in /v1")
    p.add_argument("--model", required=True)
    p.add_argument("--ca", type=Path)
    p.add_argument("--token-file", type=Path)
    p.add_argument("--max-calls", type=int, default=12, help="per input")
    p.add_argument("--timeout", type=int, default=120)
    p.add_argument("datasets", type=Path, nargs="+")
    args = p.parse_args()
    ask = client(args)
    with tempfile.TemporaryDirectory() as work, RendererSession(args.binary, work) as session:
        for index, source in enumerate(args.datasets):
            if index:
                session.reset(keep_device=True)
            analyze(args, source, ask, session)


if __name__ == "__main__":
    main()
