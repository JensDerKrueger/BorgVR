# Model endpoint

The name of this deployment directory is retained so existing checkouts can use
their configuration and model cache. It no longer contains an agent runtime.

The Swift assistant in BorgVR calls a vLLM model through an authenticated HTTPS
endpoint. Compose runs the official vLLM image on the selected hardware and a
standard nginx proxy for transport only. The proxy exposes exactly the model
list and Chat Completions paths. The vLLM port is not published. BorgVR owns
all goals, tool execution, permissions, state revisions and cancellation.
OpenAI is an alternative endpoint called directly by the app and does not use
this deployment. See the [client architecture](../BorgVRAssistant/ARCHITECTURE.md).

In the optional CUDA [multi-model layout](MULTI.de.md), each published port has
its own gateway, private network and one model process. The client chooses the
port by role. There is no model router, cross-model traffic or shared session.
The general endpoint uses vLLM; the two specialist endpoints run separate
instances of `vision_server.py`. They report their actual model IDs and support
only the BorgVR image messages via the Chat Completions envelope. Molmo3 returns
ordered image descriptions or recognition with an optional normalized point
and image-relative extent (local, global or unknown). Extent is judged from
the current render, independently of the requested action or prior views.
Orient Anything V2 estimates pose; its description is formatted by the adapter.
The text-only connection check is a readiness probe, not a visual assessment.
