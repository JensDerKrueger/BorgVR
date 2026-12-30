"""Run trusted local GSC experiments against a native function-calling endpoint."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
from pathlib import Path
import uuid

from Renderer.analyze import transport
from Renderer.session import RendererSession
from .host import Host
from .native import Library
from .viewer import Viewer, line


COMMANDS = """opendataset reset resetlighting resetclip resettf setparallelprojection setfieldofview
showboundingbox setrotationquaternion setscale settranslation addrotationx addrotationy addrotationz
rendermode background setbackgroundstate clip isovalueNormalized smoothstep settransferfunctioncomponent settransferfunctionmixer
rendersize resize waitloaded waitframes screenshot savetf zoom_to_fit focus_at rotate_around_point
getfacts setfacts clearfacts clearallfacts exportfacts setspeech setagent setmodel setprompttimeout setfactcache clearcontext setdir log test expect
savetestresults saveconversation prompt aprompt waitprompt"""
VALUES = """getfacts getstate viewangle getbackground gettransferfunction gettransferfunctionmixer prompt waitprompt
promptstatus promptduration promptcalls promptsteps promptused"""


class Batch:
    def __init__(self, host, output, worker, profile=None, datasets=Path(".")):
        self.host, self.output, self.worker, self.profile = host, output, worker, profile
        self.datasets = datasets.resolve()
        self.viewer = host.viewer
        self.pending = None
        self.results = []
        self.test = ""
        self.folder = output
        self.viewer.output = output

    def run(self, source, run_id):
        self.viewer.execute("setdir", self.output.as_posix())
        self.host.library.script(line("set", "runID", run_id) + "\n" + source, COMMANDS, VALUES, self.dispatch)
        if self.pending:
            self.dispatch("waitprompt", [])
        return all(row[2] for row in self.results)

    def dispatch(self, name, args):
        if self.pending and name != "waitprompt":
            raise ValueError("use waitprompt before accessing the same renderer")
        if name == "prompt":
            result = self.host.prompt(" ".join(args))
            print(result, self.host.metrics, flush=True)
            return result
        if name == "aprompt":
            self.pending = self.worker.submit(self.host.prompt, " ".join(args))
        elif name == "waitprompt":
            if not self.pending:
                raise ValueError("no pending prompt")
            answer = self.pending.result(timeout=float(args[0]) if args else None)
            self.pending = None
            return answer
        elif name == "promptused":
            return "true" if args[0] in self.host.used else "false"
        elif name.startswith("prompt"):
            return str(self.host.metrics[name[6:]])
        elif name == "clearcontext":
            self.host.clear()
        elif name == "setprompttimeout":
            seconds = int(args[0])
            if seconds <= 0:
                raise ValueError("expected positive timeout")
            self.host.timeout = seconds
        elif name == "setmodel":
            allowed = (self.host.model, self.profile) if args[0] == "general" else ("fallback",)
            if args[1] not in allowed:
                raise ValueError("model not bound to this run; specify --profile for a local alias")
        elif name == "setfactcache":
            self.host.knowledge.configure(*args)
        elif name in ("getfacts","setfacts","exportfacts","clearfacts","clearallfacts"):
            return self.host.knowledge.dispatch(self.viewer.snapshot(), name, args, self.folder)
        elif name in ("setagent","setspeech"):
            expected = {"setagent":"native","setspeech":"false"}[name]
            if args != [expected]:
                raise ValueError(f"only {name} {expected} is supported")
        elif name == "setdir":
            self.folder = self.output / args[0]
            self.viewer.output = self.folder
            self.folder.mkdir(parents=True, exist_ok=True)
            self.viewer.execute("setdir", self.folder.as_posix())
        elif name == "saveconversation":
            self.host.save(self.folder / args[0])
        elif name == "test":
            self.test = args[0]
        elif name == "expect":
            # Use GSC's own numeric and string comparison.
            matched = []
            self.host.library.script(line("if", *args) + "\npassed\nendif", "passed", "",
                                     lambda *_: matched.append(True))
            self.results.append((self.test, args[1], bool(matched)))
        elif name == "savetestresults":
            with (self.folder / args[0]).open("x", encoding="utf-8", newline="") as stream:
                writer = csv.writer(stream)
                writer.writerow(("test", "operator", "passed"))
                writer.writerows(self.results)
        elif name in VALUES.split():
            return self.viewer.value(name, *args)
        elif name == "log":
            print(*args, flush=True)
        else:
            if name == "opendataset":
                self.host.clear()
                path = self.datasets / args[0]
                if path.is_file():
                    args = [path.resolve().as_posix()]
            self.viewer.execute(name, *args)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=Path("build/borgvr_server"))
    parser.add_argument("--library", type=Path)
    parser.add_argument("--datasets", type=Path, required=True, help="directory for local catalog lookup")
    parser.add_argument("--output", type=Path, required=True)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--endpoint", help="Chat Completions base URL ending in /v1")
    target.add_argument("--local-container", help="Linux: local vLLM Docker container on port 8000")
    parser.add_argument("--describe-previews", action="store_true", help="describe GSC candidates individually and select from text")
    parser.add_argument("--analysis", type=Path, help="trusted analyze.py JSONL archive (one dataset, read-only)")
    parser.add_argument("--knowledge", type=Path, help="opt in to local dataset knowledge (private directory)")
    parser.add_argument("--allow-edits", action="store_true", help="enable session copy editing and export")
    parser.add_argument("--allow-clear", action="store_true", help="authorize bulk session annotation and inactive copy deletion")
    parser.add_argument("--model", required=True)
    parser.add_argument("--profile", help="script alias bound to --model")
    parser.add_argument("--token-file", type=Path)
    parser.add_argument("--ca")
    parser.add_argument("--timeout", type=int, default=180)
    parser.add_argument("--max-calls", type=int, default=32)
    parser.add_argument("scripts", nargs="+", type=Path)
    args = parser.parse_args()
    if args.timeout <= 0 or args.max_calls <= 0:
        parser.error("limits must be positive")
    library, send = Library(args.library), transport(args)
    failed = False
    with RendererSession(args.binary, args.datasets) as session, ThreadPoolExecutor(1) as worker:
        for index, script in enumerate(args.scripts):
            if index:
                session.reset(keep_device=True)
            viewer = Viewer(session, allow_edits=args.allow_edits, allow_clear=args.allow_clear)
            host = Host(library, viewer, send, args.model, args.timeout, args.max_calls, args.knowledge, args.analysis, args.describe_previews)
            run_id = script.stem + "-" + uuid.uuid4().hex[:8]
            folder = args.output.resolve() / run_id
            folder.mkdir(parents=True)
            print(folder, flush=True)
            batch = Batch(host, folder, worker, args.profile, args.datasets)
            try:
                if not batch.run(script.read_text(encoding="utf-8-sig"), run_id):
                    failed = True
                    print("GSC expectation failed", flush=True)
            except Exception as exc:
                if batch.pending:
                    # Wait for the worker before archiving or resetting its renderer.
                    batch.pending.exception()
                host.save(folder / "failure.zip")
                print(f"{script}: {exc}", flush=True)
                failed = True
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
