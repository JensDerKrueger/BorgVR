# BorgVR assistant core

The interactive assistant is an opt-in Swift module shared by macOS, iOS and visionOS. It coordinates requested work against the live application. Expert assets use the shared GSC interpreter. No Python agent, WebSocket session or MCP listener is required. It does not observe or learn in the background.

## Build configuration

All three viewers link `BorgVRAssistant` in Debug and Release via `AssistantAppIntegration.xcconfig`.

The library compiles [Sources](Sources) and the [knowledge editor](../KnowledgeEditor). It owns the decision loop, provider clients, conversation archive, speech and UI. It cannot import a viewer target. The viewers compile the two adapters in [AppSupport/Voice](../AppSupport/Voice): `BorgVRVoiceAgentBridge.swift` and `BorgVRVoicePreview.swift`. They implement the application and image interfaces. The app supplies its existing Keychain store through `AssistantSecretStore`. The neutral `BorgVRRenderTiming` module lets the caller and renderer observe the same task-local measurements without importing one another. The viewers bundle the localization and knowledge files from [Resources](Resources).

The build phase runs `Scripts/build-info-strings.sh` to generate the input plist from each viewer's Info.plist and the German localization from `AppSupport/de.lproj/InfoPlist.strings`.

The knowledge editor can still be tested independently with `swift test --package-path Tests --filter KnowledgeEditorTests`.

## Shared native core

[Native](Sources/Native) is portable C++17 compiled into the assistant library.
Swift imports a Clang module with opaque handles, not C++ classes. The
[headless host](../BORGVRServerCPP/Agent/README.md) loads the same source
as a shared library. Hosts perform I/O and own scheduling; the core does
not call a model or a renderer. For each native turn, offer the current
functions, submit a decoded reply, then dispatch the returned action.
A tool (including an unavailable one) requires one receipt before the next
decision. A question suspends the conversation; a normal reply ends it.
Do not pass provider credentials through this interface.

NativeSession builds a temporary snapshot for the Swift budgeted request:
pruning a retry must not consume a pending call or mutate the live trace.
The shared builder handles Chat and Responses, pairs tool results, keeps
the last eight events and attaches current evidence. Swift retains the UI,
authorization, asynchronous cancellation, evidence revisions, budget retries,
archive and live tool implementations. The verified variant retains its
own final-review cycle. Only native function calling is supported on the server.

## Agent modes

The selected engine belongs to the model selection, not the knowledge package.
Native function calling (`native`) is the default when no engine was saved.
Both baselines enter the same tool loop. Only the general
profile receives the current user request, any clarification within this task,
the app snapshot, up to eight recent events, native tool definitions and, when
that profile permits, the current rendered image. A change invalidates the
image; reads can reuse it. Earlier conversation is available through the
normal history tool. There is no separate recognition profile, planning or
verification. Unlike the JSON baseline, native calling also discovers declared GSC
functions, using the general model for their preview calls. Full TF table writes remain local in all modes.
All modes use the same schema validation, tool dispatch, permissions, time
limit and communication export. An answer is the model's claim, not a verdict.

The two baselines share this loop. `baseline` embeds the operation catalog in
the system prompt and requests a JSON decision. `native` declares functions
through the provider's tools API, requests one call at a time, and pairs each
call with its result by call ID (Chat Completions assistant/tool messages or
Responses function_call/function_call_output). A plain text response finishes
the task; `ask_user` pauses for clarification. Automatic screenshots are
observations, not invented model calls. The endpoint must support automatic
tool selection with the appropriate parser. There is no silent fallback to JSON.

The baseline loop records typed dialogue lines and events in
`AssistantModelConversation`. Each event holds either an observation or a
call paired with its receipt; the original argument string is distinct from
the validated execution arguments. Trimming operates on complete events.
The diagnostic JSON projection is for token estimates, logs and the JSON
baseline. Native messages are built directly from the typed snapshot.

`AssistantModelAdapter` separates the transport API from the model profile.
Chat Completions sends tool outputs as text and current images as user-role
content, without recording them as new user requests. Responses retains
opaque continuation items. For vLLM model IDs whose last path component
starts with Qwen (case-insensitive), the Qwen profile disables thinking via
the chat template. Other models use the server's template defaults. The
server owns tokenization and tool parsing. The adapter returns native calls,
clarifications and replies as `AssistantDecision`; only the agent can execute
them. Identical calls are distinct history entries, not deduplicated.

### Guided tools

`guided` uses the native loop and only the general profile. It loads the
knowledge package for available GSC workflows and appends applicable
tool-specific advice to the corresponding model-facing descriptions. No
separate help tools, specialist profiles or final model review
are used. Workflows may call the general model for preview interpretation
and selection when image sharing is enabled.

For supported direct commands, `effect_check` compares the parameters sent
to the tool with the measured state after execution, including unchanged
results. It lists checked fields and mismatches, plus measured model scale
ratios and rotation magnitude for transformations. The perspective zoom
at a picked depth is not the model scale ratio. No check means no evidence,
not success. These checks do not interpret a natural-language request, prove
that a structure is visible, or automatically replay any operation.

### View-relative commands

Keep the model's intent separate from the command sent to the renderer.
For example, `clip_relative(side, fraction)` is an assistant adapter for
`set_clipping`, not another renderer command. The current screenshot binds
the dominant viewer-facing dataset axis. `viewer` moves the near boundary
inward; `opposite` moves the far one. The fraction removed is strictly between
zero and one, relative to the **remaining** interval. This is an axis-aligned
cut, not an arbitrary camera plane. Without a current direction the adapter
rejects the request. Absolute bounds remain available via `set_clipping`.

The dialogue retains the model call, while history and effect checks use the
resolved absolute bounds. GSC `promptused` recognizes both the requested
and the dispatched operation. Execution checks do not prove that the model
chose the correct side or amount.

### Native assistance and independent review

`assisted` keeps native function calling and adds optional tools.
`workflow_help()` returns general strategy. `tool_help(tool)` returns
guidance for one named tool; its enum lists only tools with applicable rules.
Both are local lookups, with no additional model call. The system prompt
mentions only available help functions. Each result includes complete rules
with their source IDs, substituting native names for workflows and specialist
tools. For long results pass `nextOffset` as `offset` to continue.
`inspect_image(target)` asks the image profile to locate a target;
`inspect_orientation()` sends the current rendering to the orientation profile.
Each role falls back to general and respects its own image permission.
Available scripted functions use the name declared in the GSC header.
Their proposed preview writes use the same validated, permission-checked
command path as manual changes.

`planned` adds a single text-only planning request to `assisted`. Multiple
suggested goals accompany the original instruction in one native tool loop.
The plan is advisory, never a separate task or authorization. A single goal
or an invalid plan leaves the request unchanged. The transcript and specialist
requests retain the user's words, not generated goals.

`verified` adds a separate `result_review` at a proposed finish when a current
render and general-profile image permission are available. The general model
receives the request (including clarifications), before/after images of the same
opening, current state and up to six compact applied changes, but no draft answer,
tool catalog or actor reasoning. It judges the rendered result, not the truth
of prose answers. Only a clear mismatch can reopen the task, once. A second
mismatch leads to a text-only report. Uncertainty, a missing image, or review
failure cannot by themselves trigger another edit. Neither mode is the default.

## Parallel tool catalog

`AssistantToolCatalog.Source` captures the bridge definitions and feature flags once per
decision. Its `existing` catalog is still the sole input to planning, model requests and
dispatch. The parallel resolver uses `AssistantToolSpec` to select tools from the same
source. It shares the host's schema adapters and consumes the current evidence providers'
definitions without capturing images, querying facts or executing scripts a second time.
The experimental target-first `Offer.choice` is never included in the live prompt.

For a new native operation, describe its target, effects, output and requirements in
`AssistantToolSpec.registered`. Registration does not grant authorization.
The declared GSC functions derive their dependencies from the compiled scripts.
The communication log compares the native and model-facing catalogs against
the parallel resolver. This diagnostic never executes a command.

## Persistent dataset knowledge

`off` excludes dataset knowledge. `readonly` includes notes, available saved
views, historical observations and shareable notebook evidence in the current
context. This information may be transmitted to the configured model.
`on` additionally offers `remember_view(subject)`. A subject identifies a
setting, not a confirmed interpretation. Only the host reads actual parameters.
`apply_saved_transfer_function(subject)` restores a saved 1D curve and mode,
without changing clipping or pose. It is offered only for compatible scalar
data and enabled capabilities. Native RGBA compression uses at most 128 stops;
omit curves that cannot be represented within one byte per channel.

Apple clients use the existing encrypted store scoped by dataset and persistent
edit ID. The server requires explicit local storage or a trusted analysis file.
See the [server host](../BORGVRServerCPP/Agent/README.md) for privacy and scope.


## Knowledge packages

The example is [`assistant-knowledge.json`](Resources/assistant-knowledge.json). An edited JSON file can be imported in **Settings > AI Assistant > Assistant options > Import knowledge package**. It replaces the bundled package for the next task, is validated before use, and can be reset without a rebuild. An in-progress task uses its original package.

The GSC tab lists bundled `.gsc` resources and custom scripts. Add files to `BorgVRAssistant/Resources` to ship more scripts. The package's optional top-level `scripts` dictionary maps filenames to UTF-8 source strings. An entry shadows the bundled file for all uses of that name. Reset removes the entry. When duplicating a function, give it a unique name before saving.

### GSC functions

All native modes discover functions from those sources.
Only expert scripts with an explicit header are published, never arbitrary scripts
on disk. In `native`, only the source overrides are decoded from the package.
The function header supplies its description, arguments and render modes.

```text
@function multiply
@description "Multiply two inputs and report the product."
@param factor integer "Input value" min=1 max=10
@param scale number "Multiplier" default=6
set product $factor * $scale
emit field answer $product
```

Declare one function per file before any executable line. Names match
`[a-z][a-z0-9_]{0,63}`; builtin and duplicate names are rejected. Parameters
(up to 16) are scalar `integer`, `number`, `boolean` or `string`, required unless
given a default. Only numeric parameters take inclusive `min`/`max`. Arguments
are validated and bound as variables, never evaluated as source. Boolean values
become 1 or 0. The host reserves `model` and `can_*`. An optional line such as
`@modes transfer_function transfer_function_lighting` restricts the active mode;
it cannot enable unavailable tools or override image permissions. Headers never
execute or change source line numbers. Ordinary GSC files need no header.

Rules have a unique ID, text and an operations array. At least one named
operation must be available unless the array is empty. Use `help: "workflow"`
for general advice or the exact tool name as the help topic. A tool topic
also requires that tool to be available. The assisted modes can offer a local
notebook draft for the connectivity rule. It has no execution authority.


- An imaging script gets `$channel` and `$model` (structured vision available). Each invocation starts fresh.
- Before storing a temporary setting, `set choice recall "<instructions>"` may select a historical setting by line number. On success it returns `original` or `colored` and binds only that setting to a local handle for the usual apply commands. No images are presented. On a miss, disabled access, incompatible settings, or a retry, it returns `none`; the script should then acquire live evidence. Do not call `selected` or `refine` on a historical setting: they require live frame metadata.
- Use `storetf` and `restoretf` for transfer functions or `storeiso` and `restoreiso` for isovalues, never both in one script. In ISO mode, `isovalue <value>` sets the normalized threshold (0...1). An ISO script requires no TF access.
- Use ordinary GSC imaging commands and `emit preview <frame> [<key> <value> ...]` to collect up to 32 candidates in order. Each frame retains its captured settings independently of the emitted metadata. After restoration, `publish "<note>"` encodes the candidates and releases raw frames. Only TF previews support tinting.
- Between `storetf` and `restoretf`, a script can switch `rendermode <mode>` between captures. Check availability with `$can_<mode>`, e.g. `$can_transfer_function_lighting`. Use the canonical mode names from `set_render_mode`. `restoretf` restores the original mode. Applying a preview reuses the mode active at capture.
- `set choice select_images "<instructions>"` compares the current series in one request to the general model if `$can_select_images` is true. Each ID and its captured settings immediately precede the corresponding PNG; the task comes last. This does not generate or store captions.
- `describe <batch-size> "<instructions>"` describes published images in independent batches without dataset metadata or earlier descriptions. `set choice select "<instructions>"` evaluates the current task against descriptions only, returning `original`, `colored`, `none` (no selection, `allow_fallback` true) or `stop` (no selection, no fallback). Use only one selector per series. Both return the same values. Swift validates the response format, IDs and color range.
- After a successful selection, `set value selected <key>` reads an emitted preview field or its `id`. Before applying it, `refine` starts another store/capture/restore/publish cycle. Only the new series enters the next comparison. The selected tint is preserved and a null choice keeps the previous preview. Earlier descriptions and IDs remain available for follow-up decisions. The 32-preview limit spans all series.
- `apply_preview` or `apply_colored_preview` submits the selected preview to the regular command dispatcher after the script finishes successfully. Without an explicit apply command the script makes no lasting change. `emit note "<text>"` reports a finding to the agent.

`AssistantScriptRuntime.swift` validates scripts, determines their tool requirements and executes them with bounded host commands. It returns observations, images, findings and an optional proposed action to the agent, without mutating conversation history. `AssistantPreviewTools.swift` manages current-task preview availability, IDs and conversion into native commands. `BorgVRAssistantCore.swift` dispatches operations, records their results and checks the user's goal. Change selection policy, model instructions and acquisition parameters in the GSC asset, not in the dispatcher.

Each model request estimates the size of instructions, tool descriptions, input and images. An advertised context window guides optional trimming and caps the requested reply at one quarter of that window. An unknown window stays unknown; there is no invented model limit. Estimates alone never block a request or subtract tokens from the reply allowance. Under pressure the client omits older observations and optional history before shortening the latest pageable list at a row boundary. Continue with the same arguments and `offset` set to `nextOffset`.

Only a server context rejection permits one smaller inference, never another tool execution. Retry from the submitted context, trimming optional content relative to that request. Use explicitly labelled server counts for the remaining reply space if still constrained. If no count is available and the input cannot shrink, halve the reply allowance. Do not resend an identical request. An explicitly reported window applies to subsequent calls on that model client, not to other models.

Communication log and text/ZIP exports report provider input/output usage per call and totals for calls with both counts. Missing counts are not added to totals. Molmo reports the sum across internal generations for one request; the non-generative orientation adapter provides no token counts.

The viewer shows the last 256 events of each retained turn. Export includes the entire turn, including older events and retries. The live log evicts whole older turns under memory pressure; a script keeps its own snapshots until its context is cleared. Each exported turn has a human-readable `communication.txt` and one `exchanges/NNN.json` per model request, using the same event number. Its `request` is a sorted preview with one-based `image:N` references to the `images` list (paths relative to the turn folder). Responses from the instrumented Molmo adapter include `response.borgvr_trace.calls` in execution order; their image numbers refer to the same list. A cancelled request without a response cannot include server-side generations. No transport headers or arbitrary HTTP error bodies are exported. ZIPs contain unencrypted user data, model outputs and images.
