"""Test the TLS endpoint with synthetic images and structured output."""

import argparse
import base64
import http.client
import json
import socket
import ssl
import struct
import zlib

from configure import ROOT, read_configuration


def solid_png(rgb):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    size = 64
    header = struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0)
    rows = (b"\x00" + bytes(rgb) * size) * size
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def test(root=ROOT, *, five_images=False, values=None, profile=None):
    values = values or read_configuration(root)
    bind = values["BORGVR_BIND_ADDRESS"]
    address = "127.0.0.1" if bind == "0.0.0.0" else bind
    port = int(values["BORGVR_PORT"])
    context = ssl.create_default_context(cafile=str(root / "runtime/tls/server.crt"))
    token = (root / "runtime/secrets/vllm_token").read_text().strip()

    class LocalConnection(http.client.HTTPSConnection):
        def connect(self):
            self.sock = context.wrap_socket(socket.create_connection((address, port), self.timeout),
                                            server_hostname="localhost")

    def request(path, payload=None, *, authenticated=True, expected=200):
        connection = LocalConnection("localhost", port, timeout=185)
        headers = {"Content-Type": "application/json"}
        if authenticated:
            headers["Authorization"] = "Bearer " + token
        try:
            connection.request("GET" if payload is None else "POST", path,
                               json.dumps(payload) if payload is not None else None, headers)
            response = connection.getresponse()
            if response.status != expected:
                raise ValueError(f"{path}: unexpected HTTP status {response.status} (expected {expected})")
            if expected == 200:
                return json.loads(response.read(1024 * 1024))
        finally:
            connection.close()

    request("/v1/models", authenticated=False, expected=401)
    request("/invocations", {}, authenticated=False, expected=404)
    models = request("/v1/models")
    model = models["data"][0]["id"]
    if profile and model != values["BORGVR_MODEL"]:
        raise ValueError(f"Unexpected model on port {port}")
    if profile in ("molmo3-8b", "orient-anything-v2"):
        image = "data:image/png;base64," + base64.b64encode(solid_png((255, 0, 0))).decode("ascii")
        # Exercise the actual model, not just the app's text-only connection probe.
        content = [{"type": "text", "text": "{}"}, {"type": "image_url", "image_url": {"url": image}}]
        body = {"model": model, "messages": [
            {"role": "system", "content": "Describe the current orientation." if profile == "orient-anything-v2"
             else "Describe the image briefly."},
            {"role": "user", "content": content}],
            "structured_outputs": {"json": {
                "type": "object", "additionalProperties": False, "required": ["descriptions"],
                "properties": {"descriptions": {"type": "array", "minItems": 1, "maxItems": 1,
                                                "items": {"type": "string"}}}}}}
        message = request("/v1/chat/completions", body)["choices"][0]["message"]
        descriptions = json.loads(message["content"])["descriptions"]
        if not isinstance(descriptions, list) or len(descriptions) != 1 or not descriptions[0].strip():
            raise ValueError("Missing visual description")
        print(f"{model}: TLS, authentication and visual inference OK.")
        return
    colors = {
        "green": (0, 255, 0), "red": (255, 0, 0), "white": (255, 255, 255),
        "blue": (0, 0, 255), "yellow": (255, 255, 0),
    }
    if five_images:
        expected = {"colors": list(colors)}
        properties = {"colors": {"type": "array", "minItems": 5, "maxItems": 5,
                                 "items": {"type": "string", "enum": sorted(colors)}}}
        prompt = "Identify the dominant color of each image. Return the colors in the order the images appear."
    else:
        expected = {"color": "red"}
        properties = {"color": {"type": "string", "enum": ["red", "green", "blue"]}}
        prompt = "Identify the dominant color of the image."
    content = [{"type": "text", "text": "Which colors are shown?" if five_images else "Which color is shown?"}]
    for rgb in colors.values() if five_images else (colors["red"],):
        image = "data:image/png;base64," + base64.b64encode(solid_png(rgb)).decode("ascii")
        content.append({"type": "image_url", "image_url": {"url": image}})
    body = {
        "model": model, "temperature": 0, "max_tokens": 512,
        "messages": [{"role": "system", "content": prompt}, {"role": "user", "content": content}],
        "response_format": {"type": "json_schema", "json_schema": {"name": "color_test", "schema": {
            "type": "object", "required": list(properties), "additionalProperties": False, "properties": properties,
        }}},
    }
    if values.get("BORGVR_VISION_ENABLED") == "false":
        body["messages"] = [{"role": "user", "content": "Return JSON with color set to red."}]
    result = request("/v1/chat/completions", body)["choices"][0]
    if result.get("finish_reason") == "length" or json.loads(result["message"]["content"]) != expected:
        raise ValueError("Model did not return the expected ordered colors for the synthetic images"
                         if five_images else "Model did not return the expected structured result for the synthetic image")
    vision = "text" if values.get("BORGVR_VISION_ENABLED") == "false" else ("five-image vision" if five_images else "vision")
    print(f"{model}: TLS, authentication, endpoint restrictions, {vision} and structured JSON OK.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--five-images", action="store_true", help="Check all five images in one completion.")
    try:
        test(five_images=parser.parse_args().five_images)
    except (OSError, ValueError, IndexError, KeyError, TypeError, http.client.HTTPException) as error:
        # Do not print upstream bodies, credentials or request data.
        detail = str(error) if isinstance(error, ValueError) and str(error).startswith(("/", "Model did not")) else type(error).__name__
        raise SystemExit(f"Model check failed: {detail}") from None
