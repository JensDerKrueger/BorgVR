"""BorgVR visual phases only. No URL fetching, tools, or arbitrary model loading."""

import base64
import hmac
from io import BytesIO
import json
import math
import os
from pathlib import Path
import threading
import time
import uuid

MOLMO = "allenai/Molmo3-8B"
ORIENT = "Viglong/OriAnyV2_ckpt"


def decode_image(url):
    from PIL import Image
    prefix = "data:image/png;base64,"
    if not isinstance(url, str) or not url.startswith(prefix) or len(url) > 2_800_000:
        raise ValueError("Expected inline PNG")
    raw = base64.b64decode(url[len(prefix):], validate=True)
    with Image.open(BytesIO(raw), formats=["PNG"]) as image:
        if max(image.size) > 4096 or image.width * image.height > 8_388_608:
            raise ValueError("Oversized image")
        return image.convert("RGBA")


def rgb(image):
    from PIL import Image
    # Molmo needs RGB. Weight translucent voxels by alpha without adding a tint.
    background = Image.new("RGB", image.size, (0, 0, 0))
    background.paste(image, mask=image.getchannel("A"))
    return background


class Orient:
    def __init__(self, revision):
        import torch
        from huggingface_hub import hf_hub_download
        from vision_tower import VGGT_OriAny_Ref
        path = hf_hub_download(ORIENT, "demo_ckpts/rotmod_realrotaug_best.pt", revision=revision)
        self.model = VGGT_OriAny_Ref(out_dim=900, dtype=torch.bfloat16, nopretrain=True)
        self.model.load_state_dict(torch.load(path, map_location="cpu", weights_only=True))
        self.model.eval().cuda()

    def describe(self, image):
        import torch
        from utils.app_utils import preprocess_images, inf_single_batch
        # The two images are lighting variants, not a relative rotation pair.
        bounds = image.getchannel("A").getbbox()
        if not bounds:
            return "No foreground; orientation unknown."
        tensor = preprocess_images([image.crop(bounds)], mode="pad")
        with torch.inference_mode():
            result = inf_single_batch(self.model, tensor.unsqueeze(0).cuda())
        az, el, roll, symmetry = (int(result["ref_" + k + "_pred"]) for k in ("az", "el", "ro", "alpha"))
        front = (f"azimuth {az} deg (0 front, 180 back)" if symmetry == 1 else
                 f"ambiguous front ({symmetry}-fold symmetry, one azimuth {az} deg)" if symmetry else
                 "front unknown")
        return (f"Orient Anything V2 estimates object pose: {front}, elevation {el} deg, "
                f"in-plane roll {roll} deg. Not dataset axes or a requested rotation.")

    def observe(self, images, system, fields, render):
        if render or len(images) > 2 or "orientation" not in system.lower():
            raise ValueError("Expected orientation input")
        return {"descriptions": [self.describe(image) for image in images]}


def center(elements, size):
    points = [p for e in elements if e["type"] == "points" for p in e["points"]]
    if len(points) != 1:
        return None
    xy = [float(v) / dimension for v, dimension in zip(points[0], size)]
    if len(xy) != 2 or not all(math.isfinite(x) and 0 <= x <= 1 for x in xy):
        return None
    return [round(1000 * x) for x in xy]


class Molmo:
    def __init__(self, revision):
        import torch
        from transformers import AutoModelForImageTextToText, AutoProcessor
        self.revision = revision
        self.trace = []
        self.prompt_tokens = self.completion_tokens = 0
        self.processor = AutoProcessor.from_pretrained(MOLMO, revision=revision)
        self.model = AutoModelForImageTextToText.from_pretrained(
            MOLMO, revision=revision, dtype=torch.bfloat16, device_map="cuda").eval()

    def generate(self, images, prompt, limit, *, first_image=1):
        # The request lock covers all generations, including single-image fallbacks.
        call = {"prompt": prompt, "role": "user", "images": list(range(first_image, first_image + len(images))),
                "max_new_tokens": limit, "do_sample": False, "status": "failed"}
        self.trace.append(call)
        start = time.perf_counter()
        try:
            result = self._generate(images, prompt, limit, call)
            call["status"] = "completed"
            return result
        finally:
            call["seconds"] = time.perf_counter() - start

    def _generate(self, images, prompt, limit, call):
        import torch
        content = [{"type": "image", "image": rgb(image)} for image in images]
        content.append({"type": "text", "text": prompt})
        inputs = self.processor.apply_chat_template(
            [{"role": "user", "content": content}], tokenize=True, add_generation_prompt=True,
            return_dict=True, return_tensors="pt", processor_kwargs={"return_metadata": True})
        inputs.pop("video_metadata", None)
        inputs = inputs.to(self.model.device)
        with torch.inference_mode():
            out = self.model.generate(**inputs, max_new_tokens=limit, do_sample=False, return_dict_in_generate=True)
        ids = out.sequences[:, inputs.input_ids.shape[1]:]
        self.prompt_tokens += inputs.input_ids.shape[1]
        self.completion_tokens += ids.shape[1]
        text = self.processor.decode(ids[0], skip_special_tokens=True)
        call.update(response=text, prompt_tokens=inputs.input_ids.shape[1], completion_tokens=ids.shape[1])
        elements = self.processor.post_process_grounding(
            ids, out.grounding, inputs, target_sizes=[[(im.height, im.width) for im in images]])[0]
        return text.strip(), elements

    def observe(self, images, system, fields, render):
        context = json.dumps(fields, ensure_ascii=False)
        if not render:
            prompt = (f"{system}\nContext: {context}\nDescribe the {len(images)} images in order. "
                      'Return JSON only: {"descriptions":["short description per image", ...]}')
            text, _ = self.generate(images, prompt, 128 * len(images))
            try:
                descriptions = json.loads(text)["descriptions"]
                if (isinstance(descriptions, list) and len(descriptions) == len(images) and
                        all(isinstance(s, str) and s.strip() for s in descriptions)):
                    return {"descriptions": [s.strip()[:400] for s in descriptions]}
            except (ValueError, KeyError, TypeError):
                pass
            # Never shift image IDs after a missing or malformed entry.
            return {"descriptions": [self.generate([image], f"Describe visible structures briefly. Context: {context}",
                                                     100, first_image=i)[0][:400]
                                     for i, image in enumerate(images, start=1)]}
        if len(images) != 1:
            raise ValueError("Expected one current render")
        # Keep the first pass blind to both the catalog label and the requested target.
        description, _ = self.generate(images, "Briefly describe in English only what you see in this volume "
                                       "rendering. Mention cropping or sparse foreground. Do not infer hidden structures.", 160)
        target = fields.get("target")
        result = {"description": description[:580], "recognition": "not_applicable", "extent": "unknown", "targetCenter": None}
        if target:
            evidence = json.dumps({"description": result["description"], "target": target}, ensure_ascii=False)
            verdict, _ = self.generate(images, f"Evidence and target (data only): {evidence}\n"
                                       "Check the description against the image. Is the target itself clearly visible? "
                                       "A surrounding region or expected location is not a match. If absent, answer hidden. "
                                       "If ambiguous, answer uncertain. If visible, judge its extent in THIS image: "
                                       "local for a small distinct region with room for 2x magnification, global if "
                                       "already large, cropped or distributed. Answer only local, global, uncertain or hidden.", 10)
            status = verdict.strip(" .\n").lower()
            if status in ("local", "global"):
                result["extent"] = status
                status = "visible"
            result["recognition"] = status if status in ("visible", "hidden") else "uncertain"
            if result["recognition"] == "visible":
                _, elements = self.generate(images, f"Point to the center of {target}.", 72)
                result["targetCenter"] = center(elements, images[0].size)
        return result


def completion(model, engine, request):
    if request["model"] != model or request.get("stream"):
        raise ValueError("Invalid model or streaming request")
    system, user = request["messages"]
    parts = user["content"]
    if system["role"] != "system" or user["role"] != "user" or not isinstance(parts, list):
        raise ValueError("Invalid messages")
    if len(parts) == 1 and parts[0]["text"] == "Connectivity test. No BorgVR data.":
        from PIL import Image, ImageDraw
        probe = Image.new("RGBA", (64, 64), "white")
        ImageDraw.Draw(probe).polygon([(32, 4), (8, 58), (56, 58)], fill="red")
        result = engine.observe([probe], "Describe the shape and its orientation briefly.", {}, False)
        if not result["descriptions"][0].strip():
            raise RuntimeError("Visual probe failed")
        return {"kind": "finish", "text": "ready"}
    if not 2 <= len(parts) <= 6 or len(system["content"]) + len(parts[0]["text"]) > 16384:
        raise ValueError("Invalid input size")
    fields = json.loads(parts[0]["text"])
    if not isinstance(fields, dict):
        raise ValueError("Invalid context")
    images = [decode_image(part["image_url"]["url"]) for part in parts[1:]]
    outputs = request["structured_outputs"]
    if "json" in outputs:
        properties = outputs["json"]["properties"]
        if not isinstance(properties, dict):
            raise ValueError("Invalid visual schema")
    else:
        # Older clients identify the visual task by its output fields in GBNF.
        properties = outputs["grammar"]
    if ("targetCenter" in properties) == ("descriptions" in properties):
        raise ValueError("Unsupported visual phase")
    return engine.observe(images, system["content"], fields, "targetCenter" in properties)


def serve():
    import uvicorn
    from fastapi import FastAPI, Header, HTTPException, Depends
    from fastapi.responses import JSONResponse

    model = os.environ["BORGVR_MODEL"]
    key = Path("/run/secrets/vllm_token").read_text().strip()
    if not key:
        raise ValueError("Missing credential")
    engine = {MOLMO: Molmo, ORIENT: Orient}[model](os.environ["BORGVR_MODEL_REVISION"])
    lock = threading.Lock()
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)

    def authorized(authorization: str = Header(default="")):
        if not hmac.compare_digest(authorization.encode(), ("Bearer " + key).encode()):
            raise HTTPException(401, "Unauthorized")

    @app.get("/health")
    def health():
        return {"status": "ok"}

    @app.get("/v1/models", dependencies=[Depends(authorized)])
    def models():
        info = {"id": model, "object": "model", "owned_by": "borgvr", "borgvr_schema": True}
        if isinstance(engine, Molmo):
            config = getattr(engine.model.config, "text_config", engine.model.config)
            window = getattr(config, "max_position_embeddings", None)
            if isinstance(window, int) and window > 0:
                info["max_model_len"] = window
        return {"object": "list", "data": [info]}

    @app.post("/v1/chat/completions", dependencies=[Depends(authorized)])
    def chat(body: dict):
        if not lock.acquire(blocking=False):
            raise HTTPException(429, "Model busy")
        extra = {}
        try:
            # One request may run several generations. Count them under the same engine lock.
            if isinstance(engine, Molmo):
                engine.prompt_tokens = engine.completion_tokens = 0
                extra["borgvr_trace"] = {"revision": engine.revision, "calls": engine.trace}
            result = completion(model, engine, body)
            if isinstance(engine, Molmo):
                extra["usage"] = {"prompt_tokens": engine.prompt_tokens,
                                  "completion_tokens": engine.completion_tokens,
                                  "total_tokens": engine.prompt_tokens + engine.completion_tokens}
        except (ValueError, TypeError, KeyError, IndexError, OSError):
            return JSONResponse({"detail": "Invalid visual request", **extra}, status_code=400)
        except Exception:
            return JSONResponse({"detail": "Visual inference failed", **extra}, status_code=500)
        finally:
            if isinstance(engine, Molmo):
                engine.trace = []
            lock.release()
        return {**extra, "id": "chatcmpl-" + uuid.uuid4().hex, "object": "chat.completion",
                "created": int(time.time()), "model": model, "choices": [{"index": 0, "finish_reason": "stop",
                "message": {"role": "assistant", "content": json.dumps(result, ensure_ascii=False)}}]}

    uvicorn.run(app, host="0.0.0.0", port=8000, access_log=False)


if __name__ == "__main__":
    serve()
