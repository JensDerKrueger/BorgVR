"""Keep credentials out of Compose interpolation and process arguments."""

import ast
import hashlib
from importlib.util import find_spec
import os
from pathlib import Path
import sys
import tempfile

# Verified against the pinned Qwen4 CUDA image. Only the opt-in flag is shared
# across containers. Never load Python source from the persistent model cache.
QSA_FLAG = Path("/cache/borgvr/qwen4-35b-fp8-stable-qsa")
ORIGINAL = "797514a28795df414cf9d7266c6156d6e36485a149445abf1462ac0f115a69d6"
STABLE = "51f160f03a5b137d25accf05662641b5470f25886f8cb177efcb2f75f0c0bd09"
TOPK_BODY = '''
    # P25: stable rank (ties: earlier logical block), chronological traversal.
    k = token_topk // compress_ratio
    width = logits.shape[1]
    cols = torch.arange(width, device=logits.device, dtype=torch.int32)
    visible = visible_blocks.reshape(-1, 1)
    if width <= k:
        block_indices.fill_(-1)
        block_indices[:, :width].copy_(torch.where(cols < visible, cols, -1))
        return
    masked = logits.masked_fill(cols >= visible, float("-inf"))
    ids = torch.argsort(masked, dim=1, descending=True, stable=True)[:, :k]
    ids = torch.sort(ids.to(torch.int32), dim=1).values
    block_indices.copy_(torch.where(ids < visible, ids, -1))
'''


def stable_source(source):
    node = next(n for n in ast.parse(source).body
                if isinstance(n, ast.FunctionDef) and n.name == "_topk")
    lines = source.decode().splitlines()
    lines[node.body[0].lineno - 1:node.end_lineno] = TOPK_BODY.strip("\n").splitlines()
    patched = ("\n".join(lines) + "\n").encode()
    if hashlib.sha256(patched).hexdigest() != STABLE:
        raise RuntimeError("Unexpected stable QSA source; check the pinned vLLM image")
    return patched


def replace_source(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as staged:
        temp = Path(staged.name)
        try:
            staged.write(data)
            staged.flush()
            os.fchmod(staged.fileno(), 0o644)
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)


def configure_qsa(path, flag, action=None):
    original = path.with_suffix(".py.borgvr-original")
    enabled = flag.is_file()
    if action is None and not enabled and not original.exists():
        return
    source = path.read_bytes()
    digest = hashlib.sha256(source).hexdigest()
    active = digest == STABLE
    if action == "off":
        flag.unlink(missing_ok=True)
        enabled = False
    if action in ("on", "status", "off"):
        if action == "on":
            if digest not in (ORIGINAL, STABLE):
                raise RuntimeError("Unsupported QSA module; keep the pinned Qwen4 CUDA image")
            if not active:
                stable_source(source)
            flag.parent.mkdir(parents=True, exist_ok=True)
            flag.touch()
            enabled = True
        print(f"Qwen4 stable QSA: configured={enabled}, installed={active}, sha256={digest}")
        return
    if digest not in (ORIGINAL, STABLE):
        raise RuntimeError(f"Unverified QSA module {digest}; refusing to patch this vLLM version")
    if active and (not original.exists() or hashlib.sha256(original.read_bytes()).hexdigest() != ORIGINAL):
        raise RuntimeError("Missing or corrupt original QSA module; recreate the container")
    if enabled and not active:
        patched = stable_source(source)
        replace_source(original, source)
        replace_source(path, patched)
    elif not enabled and active:
        replace_source(path, original.read_bytes())
    if not enabled:
        original.unlink(missing_ok=True)
    print(f"Qwen4 stable QSA: enabled={enabled}, sha256={hashlib.sha256(path.read_bytes()).hexdigest()}", flush=True)


def qsa_path():
    root = Path(find_spec("vllm").origin).parent
    return root / "models/qwen4_exp/nvidia/ops/qsa_indexer.py"


QWEN4_PARSER = "borgvr_qwen4"


def fix_empty_calls(tag, tools):
    """Keep Qwen's single newline between the opening and closing function tags."""
    empty = set()
    for tool in tools:
        fn = getattr(tool, "function", None)
        schema = getattr(fn, "parameters", None)
        if (isinstance(schema, dict) and schema.get("type") == "object"
                and schema.get("properties") == {} and schema.get("additionalProperties") is False
                and not schema.get("required") and not schema.get("patternProperties")):
            empty.add(f"<tool_call>\n<function={fn.name}>\n")
    if not empty:
        return tag

    # XGrammar normally adds one LF to begin and another to end. Without
    # arguments this masks Qwen's preferred closing token during decoding.
    spec = tag.model_dump(mode="json")
    for entry in spec["format"]["tags"]:
        if entry["begin"] in empty and entry["end"] == "\n</function>\n</tool_call>":
            entry["begin"] = entry["begin"][:-1]
            entry["content"] = {"type": "const_string", "value": "\n"}
            entry["end"] = entry["end"][1:]
    return type(tag).model_validate(spec)


if __name__ == "__main__":
    from model_config import ModelConfig, QWEN4_MODEL

    config = ModelConfig.from_env(os.environ)
    supported = config.model == QWEN4_MODEL + "-FP8"
    if sys.argv[1:]:
        if not supported or len(sys.argv) != 3 or sys.argv[1] != "--stable-qsa" or sys.argv[2] not in ("on", "off", "status"):
            raise SystemExit("Qwen4 FP8 only: --stable-qsa on|off|status")
        configure_qsa(qsa_path(), QSA_FLAG, sys.argv[2])
        raise SystemExit(0)
    if supported:
        configure_qsa(qsa_path(), QSA_FLAG)
    os.environ["VLLM_API_KEY"] = Path("/run/secrets/vllm_token").read_text().strip()
    if config.nccl_p2p_disable:
        os.environ["NCCL_P2P_DISABLE"] = "1"
    if config.tensor_parallel_size > 1:
        import torch
        visible = torch.cuda.device_count()
        if visible < config.tensor_parallel_size:
            raise SystemExit(f"Tensor parallelism requires {config.tensor_parallel_size} GPUs, but only {visible} are visible. Check --gpu all and Docker GPU access.")
    args = config.arguments()
    if config.tool_parser == "qwen4":
        args[args.index("--tool-call-parser") + 1] = QWEN4_PARSER
        args.extend(["--tool-parser-plugin", str(Path(__file__).resolve())])
    os.execvp("vllm", args)

# vLLM imports this same read-only bind mount as its parser plugin.
elif "vllm" in sys.modules:
    from vllm.tool_parsers.abstract_tool_parser import ToolParserManager
    from vllm.tool_parsers.qwen4_engine_tool_parser import Qwen4EngineToolParser

    class BorgVRQwen4Parser(Qwen4EngineToolParser):
        def get_structural_tag(self, request, **kwargs):
            tag = super().get_structural_tag(request, **kwargs)
            if (tag is not None and request.tool_choice == "auto"
                    and request.parallel_tool_calls is False and not kwargs.get("reasoning")):
                return fix_empty_calls(tag, request.tools)
            return tag

    ToolParserManager.register_module(name=QWEN4_PARSER, module=BorgVRQwen4Parser)
