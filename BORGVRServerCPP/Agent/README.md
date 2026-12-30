# Native agent host

From BORGVRServerCPP, the default `make` still builds only the data server.
`make agent` builds the optional library without Vulkan, Swift or Python
headers. `SERVER_AGENT=1` adds it to the build, not to the server process.
No network listener, agent credentials or model client are added to the server.

For actual experiments build both the library and the Vulkan renderer:

```
make SERVER_RENDERER=1 SERVER_AGENT=1
```

On macOS add `MOLTENVK_ROOT=/opt/homebrew/opt/molten-vk` as described in
[Renderer](../Renderer/README.md). On Windows build the Renderer configuration
in Visual Studio and compile the optional library from a matching Developer
Command Prompt (use the same CPU architecture as Python):

```
cl /std:c++17 /EHsc /O2 /LD /I..\BorgVRAssistant\Sources\Native /IRenderer ..\BorgVRAssistant\Sources\Native\BVRNative.cpp Renderer\GSCInterpreter.cpp Agent\ScriptBridge.cpp /Fe:libborgvr_agent.dll
```

Specify `--library libborgvr_agent.dll --binary path/to/borgvr_server.exe`
with that build. On other platforms these default to the make outputs in build/.
Use Python 3.9+ with its standard library only. Keep the two GSC assets in
`../BorgVRAssistant/Resources` available. Run from BORGVRServerCPP:

```
python3 -m Agent --datasets .. --output /tmp/bvr-runs --endpoint https://your-host:8766/v1 --model MODEL --token-file /path/to/token ../Tests/AgentScripts/visible-human-sequence.gsc
```

The dataset directory is the renderer's local catalog. Use `--ca` for a
private CA. On the Linux Docker host, instead of `--endpoint` use e.g.
`--local-container borgvr-ai-m8766-vllm-1` to contact vLLM directly on
port 8000, not through the gateway. This requires local Docker CLI access.
The address is resolved via the local Docker socket, not an arbitrary HTTP
URL. Use only a trusted local network: the container hop is unencrypted.
Authentication still applies. Never put tokens in scripts.

Supply multiple trusted GSC files to reuse the device and process, with
a fresh scene and conversation between files. Each gets a new directory.
The host accepts local GSC files, not user-supplied scripts from a model.
Do not run untrusted files: scripts can read and write local files.
Use `--profile ALIAS` for scripts naming the configured model. Only
`setagent native`, general model with fallback and speech off are supported. The default timeout is 180 s per prompt (overridable
in the script), with 32 model calls including preview selections
(`--max-calls`). A running renderer command is not preempted.
`aprompt` uses one worker; join with `waitprompt` before using the same session.

`saveconversation` writes run/history.json, run/exchanges/NNN.json and
the original request bodies in run/requests/NNN.json. These include image
data, prompts and renderer state, but no HTTP headers. Treat them as private.
A failed expectation is recorded without stopping the script and yields a
nonzero batch exit code. A completed prompt is not a quality judgment.

## Dataset knowledge and session permissions

By default the host has no persistent knowledge. Pass `--knowledge DIR` to
enable plaintext, per-dataset local JSON with atomic replacement and owner-only
files. Use a private directory, one writer at a time. This is not the Apple
Keychain-backed store. Never share archives or results containing sensitive
data with an unauthorized provider. Enabled knowledge can enter model requests.
`setfactcache off|readonly|on`, `setfacts`, `set note getfacts`, `clearfacts`,
`clearallfacts` and `exportfacts` operate independently of `clearcontext`.
Clear commands only affect this directory's base archives, not preanalysis.
No base knowledge is offered for transient edited copies. The agent can
`remember_view` under a short subject and `apply_saved_transfer_function`
from a compatible view. Keep up to 16 settings, never raw pictures.
The optional `--describe-previews` uses the GSC text-selection branch and
can save complete batches of descriptions with their parameters, without
images. A later `recall` can select an earlier setting on the first attempt
per function/channel. Otherwise selection uses fresh images by default.
`--analysis FILE.jsonl` reads one trusted analyze.py run (up to 32 entries).
Matching descriptions and IDs are visible; `restore_analyzed_view` applies
the original settings locally. Without a knowledge directory this is read-only.

The 1D mixer is exposed to the model as `get_transfer_function_mixer` and
`set_transfer_function_mixer` on scalar volumes. Read before editing: a call
replaces all bands in that channel. Batch scripts use the same
[gettransferfunctionmixer and settransferfunctionmixer](../Renderer/README.md)
commands as the renderer. These commands do not change the render mode.

The local catalog exposes descriptions and IDs only. Opening or closing a
dataset replaces its session scene. Histogram, pick, marker, measurement,
annotation visibility and state file operations are available on open data.
Model-created files use generated names within the run; only a saved ID
can be reloaded. `--allow-edits` enables disposable edit copies and export
to a new .data file. `--allow-clear` separately authorizes bulk annotation
clearing and removal of inactive copies. Never grant these on untrusted tasks.

## Boundary and tests

The app and this host share [the C++ state machine and message builder](../../BorgVRAssistant/Sources/Native).
The host uses the existing C++ GSC interpreter, a synchronous renderer
subprocess and Chat Completions with native tools and structured preview
output. `tools.json`, capabilities.py and facts.py describe local tools.
Workflows read their declarations and search logic from the same GSC files as the app.
The host provides the image-selection and preview operations, not a second
implementation of the parameter search. This is not full app parity:
no Apple file picker/import and fusion jobs, asynchronous job cancellation,
specialist model profiles, per-user scripts or cloud Responses transport.

```
python3 ../Tests/Server/test-native-agent.py --no-renderer
python3 ../Tests/Server/test-native-agent.py ../head_32.data
```

The second command uses Vulkan with scripted model responses, including both
sweeps and an async prompt. Neither check requires tokens or network access.
