"""Run one to three independent CUDA endpoints. The list replaces the entire active layout."""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import check_model
import configure
from model_config import CUDA_IMAGE, QWEN4_CUDA_IMAGE, QWEN4_MODELS, PROFILES, ModelConfig, profile_values

ROOT = Path(__file__).resolve().parent
RUNTIME = ROOT / "runtime"
STATE = RUNTIME / "models.json"
DOCKER = ["docker", "--host", "unix:///var/run/docker.sock"]
SPECIALISTS = {
    "molmo3-8b": ("allenai/Molmo3-8B", "41612eb8cacef77d4e635c7c4b934c659fd9e41b"),
    "orient-anything-v2": ("Viglong/OriAnyV2_ckpt", "34fe2ecbdb987a0fb98437af00600f22a0fdfb99"),
}
TEXT = "qwen3-4b-instruct"
AI2 = [[TEXT, "8766", "0"], ["molmo3-8b", "8767", "1"], ["orient-anything-v2", "8768", "1"]]
AI2_QWEN4 = [["qwen4-35b-nvfp4-text", *AI2[0][1:]], *AI2[1:]]
NAMES = [name for name in PROFILES if name != "custom"] + [TEXT, *SPECIALISTS]
SPECIALIST_IMAGE = "borgvr-vision:1"


def layout(rows):
    if not isinstance(rows, list) or not 1 <= len(rows) <= 3:
        raise ValueError("Specify one to three --serve MODEL PORT GPUS entries")
    ports = set()
    for name, port, devices in rows:
        if name not in NAMES:
            raise ValueError(f"Unknown profile {name}; use --list")
        if not re.fullmatch(r"[1-9][0-9]{3,4}", port) or not 1024 <= int(port) <= 65535 or port in ports:
            raise ValueError("Ports must be distinct and between 1024 and 65535")
        ports.add(port)
        gpu = devices.split(",")
        if (len(gpu) != len(set(gpu)) or len(gpu) > 8 or
                not all(re.fullmatch(r"0|[1-9][0-9]{0,2}", g) for g in gpu)):
            raise ValueError("Use distinct GPU indices such as 0 or 0,1")
        if name in SPECIALISTS and len(gpu) != 1:
            raise ValueError(f"{name} needs exactly one GPU")
    return rows


def environment(base, row):
    name, port, devices = row
    values = profile_values("qwen35-4b" if name in SPECIALISTS or name == TEXT else name)
    if name == TEXT:
        values.update(BORGVR_MODEL="Qwen/Qwen3-4B-Instruct-2507",
                      BORGVR_MODEL_REVISION="cdbee75f17c01a7cc42f958dc650907174af0554",
                      BORGVR_DTYPE="bfloat16", BORGVR_CONTEXT_LENGTH="32768",
                      BORGVR_VISION_ENABLED="false", BORGVR_TOOL_PARSER="hermes",
                      BORGVR_REASONING_PARSER="none", BORGVR_THINKING_MODE="default")
    image = QWEN4_CUDA_IMAGE if values["BORGVR_MODEL"] in QWEN4_MODELS else CUDA_IMAGE
    if name in SPECIALISTS:
        image = SPECIALIST_IMAGE
        values["BORGVR_MODEL"], values["BORGVR_MODEL_REVISION"] = SPECIALISTS[name]
    values.update(BORGVR_PORT=port, BORGVR_VLLM_IMAGE=image,
                  BORGVR_TENSOR_PARALLEL_SIZE=str(len(devices.split(","))))
    merged = {**base, **values}
    ModelConfig.from_env(merged)
    return merged


def compose(base, row, *args):
    name, port, devices = row
    values = environment(base, row)
    service = {"group_add": [values["BORGVR_GID"]], "deploy": {"resources": {"reservations": {
        "devices": [{"driver": "nvidia", "device_ids": devices.split(","), "capabilities": ["gpu"]}]
    }}}}
    if name in SPECIALISTS:
        service["entrypoint"] = ["python3", "/opt/borgvr/vision_server.py"]
        service["volumes"] = ["./vision_server.py:/opt/borgvr/vision_server.py:ro"]
    # A separate network per port keeps nginx's 'vllm' DNS name unambiguous.
    override = {"services": {"vllm": service}, "volumes": {
        "model-cache": {"name": "borgvr-ai_model-cache", "external": True}}}
    return subprocess.run([*DOCKER, "compose", "-p", "borgvr-ai-m" + port, "--project-directory", str(ROOT),
                           "--env-file", str(ROOT / ".env"), "-f", str(ROOT / "compose.yaml"), "-f", "-", *args],
                          input=json.dumps(override), text=True, env={**os.environ, **values}, check=True)


def prepare(base, rows, pull=False):
    available = set(subprocess.check_output(["nvidia-smi", "--query-gpu=index", "--format=csv,noheader"],
                                            text=True).split())
    for row in rows:
        if not set(row[2].split(",")) <= available:
            raise ValueError(f"GPU unavailable: {row[2]}")
        compose(base, row, "config", "--quiet")
    if pull:
        if any(row[0] in SPECIALISTS for row in rows):
            # No build context: never send .env, TLS keys or runtime secrets to the builder.
            with (ROOT / "vision.Dockerfile").open() as recipe:
                subprocess.run([*DOCKER, "build", "-t", SPECIALIST_IMAGE, "-"], stdin=recipe, check=True)
        compose(base, rows[0], "pull", "model-gateway")
        for row in rows:
            if row[0] not in SPECIALISTS:
                compose(base, row, "pull", "vllm")
        subprocess.run([*DOCKER, "volume", "create", "borgvr-ai_model-cache"], check=True)


def manage(base, rows, command):
    for row in rows:
        print(f"{row[0]} :{row[1]} GPU {row[2]}", flush=True)
        if command in ("stop", "restart"):
            compose(base, row, "stop")
        if command in ("start", "restart"):
            compose(base, row, "up", "-d", "--pull", "never", "--wait", "--wait-timeout", "3600")
        elif command == "down":
            compose(base, row, "down")
        elif command == "logs":
            compose(base, row, "logs", "--tail", "100")
        elif command == "status":
            compose(base, row, "ps")
        elif command == "test":
            check_model.test(values=environment(base, row), profile=row[0])


def save(rows):
    if not rows:
        STATE.unlink(missing_ok=True)
        return
    with tempfile.NamedTemporaryFile(mode="w", dir=RUNTIME, delete=False) as staged:
        json.dump(rows, staged)
        staged.flush()
        os.fsync(staged.fileno())
    os.replace(staged.name, STATE)


def single(command):
    subprocess.run(["bash", str(ROOT / "setup.sh"), command], check=True)


def switch(base, old, new):
    outgoing = [row for row in old if row not in new]
    incoming = [row for row in new if row not in old]
    if not outgoing and not incoming:
        print("Layout unchanged.")
        return
    if incoming:
        prepare(base, incoming, pull=True)
    activated = False
    try:
        if old:
            manage(base, outgoing, "down")
        else:
            single("stop")
        save(new)
        activated = True
        if new:
            manage(base, incoming, "start")
            manage(base, incoming, "test")
        else:
            single("start")
            single("test")
    except (Exception, KeyboardInterrupt):
        print("Switch failed; restoring previous layout.", file=sys.stderr)
        if activated:
            if new:
                manage(base, incoming, "down")
            else:
                single("stop")
            save(old)
        if old:
            manage(base, outgoing, "start")
        else:
            single("start")
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--serve", nargs=3, action="append", metavar=("MODEL", "PORT", "GPUS"))
    action.add_argument("--ai2", action="store_true", help="Qwen3 on GPU 0; Molmo3 and Orient Anything V2 on GPU 1")
    action.add_argument("--ai2-qwen4", action="store_true", help="Replace ai2's Qwen3 with text-only Qwen4 NVFP4 on GPU 0")
    action.add_argument("--single", action="store_true", help="Restore the original .env installation")
    action.add_argument("--list", action="store_true")
    action.add_argument("--manage", choices="status logs start stop restart test update doctor".split(), help=argparse.SUPPRESS)
    parser.add_argument("--dry-run", action="store_true", help="Validate and print the layout offline")
    args = parser.parse_args()
    if args.list:
        for name in NAMES:
            print(name, environment({}, [name, "8766", "0"])["BORGVR_MODEL"])
        return
    requested = AI2 if args.ai2 else AI2_QWEN4 if args.ai2_qwen4 else args.serve
    rows = layout(requested) if requested else []
    if args.dry_run:
        for row in rows:
            values = environment({}, row)
            print(f"{values['BORGVR_MODEL']} :{row[1]} GPU {row[2]} TP={values['BORGVR_TENSOR_PARALLEL_SIZE']}")
        if not rows:
            print("Single endpoint from .env")
        return
    if sys.platform != "linux" or os.geteuid() != 0:
        parser.error("Use sudo on the CUDA host")
    if RUNTIME.is_symlink() or not RUNTIME.is_dir() or STATE.is_symlink():
        raise ValueError("Expected existing BorgVR runtime directory without symlinks")
    with os.fdopen(os.open(RUNTIME / "model-switch.lock", os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600), "wb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        base = configure.read_configuration(ROOT)
        if base.get("BORGVR_BACKEND") != "cuda" or (RUNTIME / "agent-development.json").exists():
            raise ValueError("Requires a configured CUDA endpoint without legacy development mode")
        old = layout(json.loads(STATE.read_text())) if STATE.exists() else []
        if args.manage:
            if not old:
                raise ValueError("No active layout")
            if args.manage in ("doctor", "update", "start", "restart"):
                prepare(base, old, pull=args.manage == "update")
            if args.manage == "update":
                manage(base, old, "restart")
                manage(base, old, "test")
            else:
                manage(base, old, args.manage)
        elif old or rows:
            switch(base, old, rows)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError) as error:
        raise SystemExit(str(error)) from None
