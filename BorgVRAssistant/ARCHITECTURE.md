# BorgVR assistant core

The interactive assistant is an opt-in Swift module shared by macOS, iOS and visionOS. It coordinates requested work against the live application. Expert assets use the shared GSC interpreter. No Python agent, WebSocket session or MCP listener is required. It does not observe or learn in the background.

## Build configuration

All three viewers link `BorgVRAssistant` in Debug and Release via `AssistantAppIntegration.xcconfig`.

The library compiles [Sources](Sources) and the [knowledge editor](../KnowledgeEditor). It owns the decision loop, provider clients, conversation archive, speech and UI. It cannot import a viewer target. The viewers compile the two adapters in [AppSupport/Voice](../AppSupport/Voice): `BorgVRVoiceAgentBridge.swift` and `BorgVRVoicePreview.swift`. They implement the application and image interfaces. The app supplies its existing Keychain store through `AssistantSecretStore`. The neutral `BorgVRRenderTiming` module lets the caller and renderer observe the same task-local measurements without importing one another. The viewers bundle the localization and knowledge files from [Resources](Resources).

The build phase runs `Scripts/build-info-strings.sh` to generate the input plist from each viewer's Info.plist and the German localization from `AppSupport/de.lproj/InfoPlist.strings`.

The knowledge editor can still be tested independently with `swift test --package-path Tests --filter KnowledgeEditorTests`.

## Baselines and graph

The selected engine belongs to the model selection, not the knowledge package.
Native function calling (`native`) is the default when no engine was saved.
The baseline enters a separate
decision loop before intake, without graph traversal. Only the general
profile receives the current user request, any clarification within this task,
the app snapshot, up to eight recent events, native tool definitions and, when
that profile permits, the current rendered image. A change invalidates the
image; reads can reuse it. Earlier conversation is available through the
normal history tool. There is no separate recognition profile, planning, verification
or learning. Unlike the JSON baseline, native calling also discovers declared GSC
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
tool-specific advice to the corresponding model-facing descriptions. No graph,
separate help tools, specialist profiles, persistent facts or final model review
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

`assisted` keeps native function calling and adds optional tools, not graph
traversal. `workflow_help()` returns general strategy. `tool_help(tool)` returns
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
command path as graph previews. No persistent dataset knowledge is read or learned.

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
`AssistantToolSpec.registered`. Registration does not grant authorization. For a workflow,
the optional `offer` object in its knowledge entry contains `target` and `choice` strings.
The compiled steps determine its dependencies. Do not register individual scripts in Swift.

The communication log records one `tool_offer_comparison` note for a run with comparisons.
Counts refer to catalogs, not model calls. `native` covers execution, `available` includes
dynamic offers before routing, `automatic` covers local steps, and `baseline` or `graph`
compares the model-facing definitions within the existing route. Differences are relative
to the existing catalog: + extra, - missing, definition changed, or a registration issue.
The comparison ignores ordering and does not record argument values. A match does not
validate shared adapters, the chosen route or the quality of a model decision.

## Authority and decision loop

The desktop GSC host injects [`GSCAssistantCommands`](../AppSupport/GSC/GSCAssistantCommands.swift) through the optional `ScriptAutomation` interface. Each test script owns an `AssistantScriptSession` with ephemeral history, profile selection, speech and diagnostics. Requests enter the same `VoiceAgentController.submit` as chat, including image-sharing policy and approval checks. Neither the shared command interpreter nor the renderer imports the assistant. Embedded expert workflows cannot register these host commands or start nested requests. See [Visible Human scripts](../Tests/AgentScripts).

- `BorgVRAssistantCore` uses three separate model request types. Intake receives the current user message, a fallback language, and optionally the last subject and an open question with its task. It separates information, answers and ordered tasks in English, preserving literal names and labels. It also returns the reply language. Internal findings, navigation and notes use English; questions, progress, final answers and speech use the reply language. The conversation retains it for ambiguous follow-ups. The state updater only sees the authoritative app snapshot, prior working notes and new evidence. Execution sees the active task, current state and notes, applicable tools and guidance, and any recent results or render evidence needed for the task. Only execution proposes operations; Swift runs them.
- `AssistantWorkspace` is the application interface. `VoiceAgentController` binds start, stop and local consent to that interface. `BorgVRVoiceAgentBridge` uses the in-process MCP router and existing command services, including file pickers and confirmations for consequential changes. Model arguments cannot grant consent.
- The workspace tracks the dataset opening and manual revisions. The assistant waits for ongoing user operations, batches their completed change domains, and updates the notes from the latest snapshot and changed fields. Stale decisions and note updates are discarded. A stopped task cannot start another command, and an uncertain mutation is never automatically replayed. Cancellation does not undo completed operations.
- A successful command receipt is not proof that the visual goal was met. The UI reports confirmed changes separately from the model's text. Intake resolves a reply to the specific question into a standalone English clarification for the current task. The optional encrypted conversation archive contains text, confirmed tool receipts and working notes, not image evidence. Previous chat messages are not included in ordinary model decisions. Provider changes invalidate the local conversation owner.
- `VoiceAgentModelClient` uses structured HTTP requests. vLLM uses `/v1/models` and `/v1/chat/completions`; OpenAI uses `/v1/responses` with `store: false`. OpenAI uses system TLS and a separate Keychain key and image consent. Microphone audio, passthrough and camera images are not provided to either model. The application's local speech recognition setting remains independent of the model provider.
- With a decision graph, the `navigation` phase chooses an endpoint before execution. Only that endpoint’s available tools are included in the decision catalog and permitted by the response schema and local dispatcher. Neither the full graph nor abbreviated entries for unrelated tools are transmitted. Packages without a graph use their available catalog directly. Intake, navigation and state updates receive no tools or images.
- Successful reads are working evidence, separate from change receipts. The core marks them with `observation_returned` and carries structured results within the event budget; oversized evidence is explicitly marked truncated. A reply correction applies to the current decision, not to later steps after progress. The model can answer once the evidence suffices or continue when it still needs a specific observation or change. Provider output constraints distinguish decisions from tool names, and restrict the latter to the catalog; local checks still enforce argument schemas and current availability.
- One saved profile is selected at a time. Each profile has its own Keychain credential and render consent. For vLLM, credentials and certificate trust are tied to the saved HTTPS origin. On demand, the modal editor intersects OpenAI's `/v1/models` for the draft's key with the documented model IDs for image input and Structured Outputs on the Responses API. Listing does not invoke any model. Testing an OpenAI draft uses a synthetic image and the same strict schema as normal operation. Neither action sends workspace data or saves the draft; only **OK** commits it. Switching the active profile stops the previous task and clears its conversation context.

## Persistent dataset knowledge

The local store is separate from the conversation, graph package and per-task scratchpad. The original uses the global dataset ID and a stable base scope. Saved edits have distinct persistent IDs. The temporary working ID is still used for live command checks, never as the identity of an unmodified original. Each encrypted archive holds the current English document and its three previous versions, including their view settings. The assistant settings and graph window offer off, read only or read and learn (default), editing, history and deletion. Deleting the conversation does not remove knowledge. Model logs and explicit exports may contain the document in plaintext.

- `readFacts` enables the document and a summary of saved views at a dataset fork or within a goal. The graph controls access; no keyword matching is needed. The assistant sees available subjects, not the saved RGBA points.
- At a scripted workflow node, `learnFacts` retains ordered descriptions with the actual capture settings, including refinements, after a successful script run. `readFacts` allows the script to request these observations on the first attempt per subgoal. These permissions are independent of the goal's prose policy. The dataset mode still takes precedence. The store keeps the latest series per workflow, script name and channel within the dataset/edit scope. Series have a separate 16 KiB text budget; oldest whole series are dropped first. No images or live handles are archived.
- Numbered text lines are shown in dataset knowledge and included in `getfacts` and `exportfacts`. The selection model receives only compatible lines of the requested series, not the whole archive. The backing values are kept separately from generated text so neither an LLM knowledge revision nor a line selection can rewrite measured settings. `setfacts` changes the prose, not observations. Deleting dataset knowledge clears both.
- `learnFacts` on the dataset-open node captures reusable user assertions. Goals learn from verified visual results; a named target requires positive current recognition. `factFields` selects view parameters. The latest settings for up to 16 subjects are stored separately from model prose. For a single-channel 1D TF, the archive stores normalized x positions with RGBA8 values. Piecewise linear reconstruction must stay within one intensity unit per component at the original resolution; curves needing more than 128 stops are omitted.
- `apply_saved_transfer_function` restores a named curve and its saved mode through the same command path as previews, without applying the saved transform or clipping. It requires a reading goal, compatible render mode and TF tools. Camera and clipping remain separate choices.
- The working cache holds up to 32 individual observations, linked to the generating run, observed model calls, app build, package and resolved GSC digest, and measured settings where available. There is no model-driven rewrite of the entire dataset document. The latest six abbreviated records are available at reading nodes, not treated as fresh visibility checks. Old prose remains a local note. Explicitly retained research records use a separate encrypted notebook and key, independent of cache rotation and script deletion.
- [Research protocols](../Research.md) are offered by the open workspace's rules. Intake can draft a neutral question, never authorize release. Only an explicit local action runs a measurement. A numbered shortcut for a fully specified nonvisual task can resolve a single-operation method without the intervening navigation decisions. It cannot grant capabilities. Existing tool, revision and receipt checks remain in force.
- The ingestion flag `frameTarget` permits reframing; it does not predict target size. For each new render, recognition distinguishes hidden, uncertain and visible. A visible target has image-relative extent `local`, `global` or `unknown`. Only with permission, a confident point and current screenshot does the graph receive `framing_extent`. The shipped local edge focuses once and takes another screenshot. An older image server without extent does not trigger automatic zoom.

The desktop GSC commands are documented in [the manual](../html/gsc.html). They are not available to model-authored operations or embedded expert assets. The separate terminal research process can monitor a private catalog or approved investigation without a viewer.

## Knowledge packages

The example is [`assistant-knowledge.json`](Resources/assistant-knowledge.json). An edited JSON file can be imported in **Settings > AI Assistant > Assistant options > Import knowledge package**. It replaces the bundled package for the next task, is validated before use, and can be reset without a rebuild. An in-progress task uses its original package.

The GSC tab lists bundled `.gsc` resources and custom scripts. Add files to `BorgVRAssistant/Resources` to ship more scripts. The package's optional top-level `scripts` dictionary maps filenames to UTF-8 source strings. An entry shadows the bundled file for all uses of that name. Reset removes the entry. When duplicating a function, give it a unique name before saving.

### GSC functions

All native modes discover functions from those sources, independently of graph links.
Only expert scripts with an explicit header are published, never arbitrary scripts
on disk. In `native`, only the source overrides are decoded from the package.
The graph can separately reference an asset via `{"kind":"script","script":"intensity-sweep.gsc"}`.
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

The `rules` section contains unique IDs, an `operations` list of language-neutral tool names (empty for general rules), and `text`. At execution, `expert_guidance` combines general and applicable workspace rules, the selected method and step links, and matching unlinked rules. An attached live render can add verification rules from the same method. Disabled operations alone cannot activate a rule. The 12 KiB rule-text budget applies per decision. Selecting or importing a rule never grants permission.

Set `"navigation": true` on a rule to advise a choice instead of execution. Link it via `ruleIDs` on the node making the choice: a workspace (or a root directly above goals), goal or decision method. It applies only at that fork, never to descendants, sequences or execution. Unlinked navigation rules are inactive in the graph. With a nonempty `operations` list, at least one operation must be reachable through the remaining options and available now. Keep advice for independently switchable features in separate rules.

The editor's **Assistant help** setting is independent of graph links and
navigation. Omit `help` for graph-only rules (including older packages),
set `"help": "workflow"` for general guidance, or use an operation ID as the
target. In the native manual this target must itself be available, in addition
to the rule's `operations` filter. For example, `"help": "set_iso_value"` with
`"operations": ["inspect.iso_surfaces"]` recommends a sweep only when the
setter and sweep are both available. Advice about the threshold itself can
still be offered independently. The graph's per-decision guidance budget
continues to apply separately from manual pagination.

Graph `workflows` have a unique `inspect.*` ID, a description (from the function or the workflow) and up to four steps: `screenshot` (bounded width) and at most one `script`. The expert interpreter has an instruction budget and no file, desktop or arbitrary network commands. Only the expert host provides these additional commands:

- A script can return a finding with `emit note "<text>"` alone. Text-only scripts need neither image permission nor renderer tools. They get no imaging commands. The editor uses regular operation progress for both kinds of scripts.
- `emit field <name> <value>` sets a report field, including after `publish`. `emit row <table> <key> <value> ...` appends a row with up to eight named values. Booleans and numbers are typed; a live frame handle resolves to its preview ID. Use `emit finding <name> <number>` to append a measurement for the state updater (up to eight series of 32 values). Only these measurements, not the full report or the transient IDs, go to the updater.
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

The current dataset's short catalog description and dimensions are part of the decision state, even before a tool call. They do not establish which structures are present. Single-render recognition receives the image and optional English target but no catalog metadata. The Molmo adapter first describes the image without the target, then checks the target against that description and the same image. Only a positive verdict triggers localization. For scripts using `describe`, batches receive only their images, instructions, start index and series size. The text selector receives the ordered descriptions after all batches finish. The text-only reply review receives observation availability and whether rendered images were shown, not the images themselves. It distinguishes unsupported content claims from announcements of unexecuted work. For one corrective decision, the latter requires a tool decision or a real clarification instead of a second finish draft. An unsupported content claim uses the same constraint only while an unused visual observation is available. Neither constraint bypasses authorization, local argument validation, or verification.

A validated tool decision can carry an optional short, plain-text next step for the user. The controller displays it while the request runs and discards it at completion or cancellation. It is neither a confirmed result nor part of the conversation history. Rejected drafts and invalid actions do not publish progress text.

The local response-length preference (concise, normal, or detailed) is included in the decision and final-reply context. It changes wording, not the number of updates, available tools, or connection identity. A running request keeps the preference it started with.

The traverser's private scratchpad holds the ordered plan from intake for the whole task. It also retains the last successful operation, arguments, status and structured result per referenced step for one subgoal. New subgoals, dataset changes and external edits clear the step memory, not the remaining plan. No model interface exposes the scratchpad. Execution receives only the active request, plus actual outcomes from completed tasks, not upcoming tasks or the original combined prompt. It returns `advance` to complete an intermediate outcome or mark it blocked; a blocked task stops the remainder. An information-only message updates the state without entering execution. Notes are updated at the start and on meaningful new evidence or app changes, not for frames or screenshot IDs alone. No fixed rule determines when a particular note expires.

Intake separates a correction about the current state from a following task. The graph passes it as `user_corrections_at_start` to routing, execution and independent assessment for this subgoal. It takes precedence over older interpretations. The historical prose is withheld for that step, without deleting it. Only reusable dataset facts are submitted as user findings for persistent learning.

The scratchpad keeps up to twelve unresolved visual trials per subgoal. A trial binds the checked render to its grouped changes, method and app snapshot (excluding the frame counter). A new assessment of the same image is not another visit. Changes that cannot be distinguished from snapshots clear the comparison history. After a repeat, the decision receives a compact summary of up to four trials for that method and can choose another route. No tool is blocked by these findings.

Model-facing pixel tools take normalized positions without screenshot handles. BorgVR binds the current position buffer after checking the evidence version. Native graph bindings and MCP still validate the screenshot ID. Marker placement uses the private pick receipt, never an old point from the model's history.

The optional `decisionGraph` uses stable node IDs and typed links: `root` → `noDataset` or `datasetOpen` → `goal` → `method` or `sequence` → steps. BorgVR selects the workspace from the current dataset opening. The graph viewer follows that state even between requests. Only reachable, available endpoints participate; unlinked tools are not a fallback. Include new tools in the appropriate nodes of custom packages.

- **Decision** (`method`): direct operations and each child (`observe`, `apply`, `verify`) are alternative endpoints. Shared steps retain their selected parent path.
- **Sequence** (`sequence`): no direct operations. Its `children` are ordered, not alternatives. Only the entry participates in navigation. All steps must be available. A successful operation (including an unchanged result) advances one step; a rejection stays at the same step. A step can also ask for clarification, navigate away or answer without a write. Finishing the sequence or changing the dataset returns control to the model for completion or fresh navigation.
- **Automatic operation** (`automatic`): in a sequence or as a transition target, never a method choice. Runs a native read, a workflow, or an allowed view transform through the normal dispatcher. `arguments` is a JSON object encoded as text (default `{}`); `argumentsFrom` copies arguments from a previous step if the tool matches, with fixed arguments taking precedence. The live tool schema and permissions are checked again. With `firstAvailable: true`, use the first available operation in list order instead of offering alternatives. In sequences, `ifAvailable: true` skips unavailable operations; a selection source must be a single mandatory native read.
- **Transitions**: a step's ordered `transitions` list names sibling targets. The first matching, available target wins over the default sequence continuation. Optional filters: `visualOnly`, `operation`, and `field` with `equals` (scalar text comparison, dotted path or `$status` for `observed`, `applied`, `unchanged`). The default source is the just-completed step; `source` selects an earlier step's receipt. Missing fields never match. Only a successful invocation follows edges. A script-proposed write takes precedence. Automatic edges run forward; within a decision method an edge can also return to a model-controlled step. Sequences cannot bypass a required selection read or remove the interactive change in a return loop.
- **Return edge**: a sequence may set `returnTo` to an earlier child ID. After its last successful step, control goes directly to that child, without navigation. The repeated section must contain an `apply` step, and the target cannot be a selection that would skip its input. Optional unavailable steps are skipped on entry and return. A change of dataset invalidates the path.
- **Selection**: an `apply` step immediately after an automatic read may bind its single operation via `"selection":"list.field"`. The model sees consecutive numbers for the string values of `field`, stable for this task across pages and detail reads. For a write the number must occur in a visible row of `list` from that read in the current sequence. An array argument named `fields` (e.g. `ids` for `id`) can use these numbers to request details or continue paging. BorgVR resolves the numbers before validating the native arguments. Without rows, the write is not offered. After a successful or rejected dispatch, bulky input rows are retired.

Decision prompts keep only the latest identical complete read, ignoring attempt IDs and subgoal labels. This preserves current sequence bindings without changing the execution log. Different arguments or results, incomplete reads, images and changes remain separate.

Each model request estimates the size of instructions, tool descriptions, input and images. An advertised context window guides optional trimming and caps the requested reply at one quarter of that window. An unknown window stays unknown; there is no invented model limit. Estimates alone never block a request or subtract tokens from the reply allowance. Under pressure the client omits older observations and optional history before shortening the latest pageable list at a row boundary. Continue with the same arguments and `offset` set to `nextOffset`.

Only a server context rejection permits one smaller inference, never another tool execution. Retry from the submitted context, trimming optional content relative to that request. Use explicitly labelled server counts for the remaining reply space if still constrained. If no count is available and the input cannot shrink, halve the reply allowance. Do not resend an identical request. An explicitly reported window applies to subsequent calls on that model client, not to other models.

Graph Viewer and text/ZIP exports report provider input/output usage per call and totals for calls with both counts. Missing counts are not added to totals. Molmo reports the sum across internal generations for one request; the non-generative orientation adapter provides no token counts.

The viewer shows the last 256 events of each retained turn. Export includes the entire turn, including older events and retries. The live log evicts whole older turns under memory pressure; a script keeps its own snapshots until its context is cleared. Each exported turn has a human-readable `communication.txt` and one `exchanges/NNN.json` per model request, using the same event number. Its `request` is a sorted preview with one-based `image:N` references to the `images` list (paths relative to the turn folder). Responses from the instrumented Molmo adapter include `response.borgvr_trace.calls` in execution order; their image numbers refer to the same list. A cancelled request without a response cannot include server-side generations. No transport headers or arbitrary HTTP error bodies are exported. ZIPs contain unencrypted user data, model outputs and images.

For exact replays use **only** the raw bytes in `requests/NNN.json`, including inline PNGs. The exchange's `request_body` records the relative path, byte count, SHA-256 digest, API path and whether the client submitted the request (false for local budget rejection). Verify the hash, then POST those bytes unchanged to a trusted model endpoint with separate credentials. Never reserialize the preview or the raw JSON: even the order of properties in a response schema can affect generation. Older ZIPs without `request_body` are not byte-replayable. Identical request bytes do not guarantee identical model outputs.

The bundled catalog route uses `catalog.search` (automatic) followed by `catalog.open` (selection `matches.id`). Intent matching and clarification instructions live in the asset. The bridge independently checks ID provenance and expiry.

The clipping sequence runs an optional automatic screenshot and an interactive change step, then returns to the screenshot. The current live render can satisfy the entry observation. A change invalidates that image; the next decision sees its replacement alongside the change receipt and the same adjustment tools. This also supplies the visual start image. No clipping-specific transition is implemented in Swift.

BorgVR follows unambiguous edges locally. At each fork it sends the task, any clarification or immediate next-step request, and locally numbered options. Visual tasks carry the intake hint `judge_from_render`. Each option has its description and a short list of capabilities derived from the remaining reachable children. An optional `capability` on a method or step (up to 240 UTF-8 bytes) supplies its wording in the parent summary; otherwise its description is used. Guided forks also receive `expert_guidance` as rule texts in package order and `current_render_mode` when available. Internal IDs and tool schemas stay local. Both adapters restrict the reply to `{"option":2}` with an offered one-based number. Only BorgVR maps that number to a local node, using the same ordered options it sent. The editor previews the configured options for a draft and shows the actual filtered options and active rules during navigation.

The bundled `visibility` fork recommends the ISO sweep for surfaces in ISO mode
and the 1D sweep for intensity separation before manual curve edits. Color and
opacity edits have separate guidance. The assistant does not offer 2D transfer
functions, their histogram, or their render modes, even if enabled in the UI.
An active 2D mode remains observable. Agent resets and visualization imports
must not replace 2D curves. Manual controls, standalone scripts and MCP
retain their normal capabilities.

Selectable observe, apply and verify leaves of a decision method can opt into `runOnSelection`. They remain navigation options, but BorgVR dispatches their configured operation locally instead of asking the model for another decision. Only automatic-safe operations and workflows with valid fixed arguments are eligible. Multiple operations require `firstAvailable`. Initial visual checks still run first; a satisfied request ends without executing the operation. Backward transitions cannot target automatic execution.

Workflow `modes` restricts availability to the listed active render modes. The bundled `tf.observe_bands` chooses the first available operation, ISO before 1D. A match applies the selected settings. An empty selection with fallback enabled routes from ISO to `tf.alternative` if available. The mode order, conditions and arguments are package data.

A selection cannot run a tool. The leaf can return `navigate` with a brief description of a needed step, without losing the active task or execution evidence. All available paths remain eligible, including the path just left. That description is discarded after selection. A scripted preview selection can go straight to its matching apply endpoint in the same method, subject to normal checks. After opening or closing a dataset the model can report completion without choosing a new method, or navigate in the new workspace.

The bundled orientation goal separates read-only questions and explicit rotations from visual alignment. A fully specified command takes precedence over a stated purpose. The relative axis-angle branch exposes only `rotate_view`; absolute transforms and point-based roll have a separate path. Visual alignment alternates pose observation, independent assessment and, when needed, a decision to ask, navigate or apply one correction. For an uncertain named view the adjustment step can show the XYZ-colored dataset bounds and zoom out temporarily if the box is cropped. The built-in `inspect.orientation` workflow captures the same pose with and without lighting through the normal screenshot command, or one image in isovalue mode. It captures the original mode last so that depth matches the restored view, sends both labeled images together and does not edit the transfer function. The orientation specialist describes each image. The bundled criteria accept one clear match for a named pose, require execution evidence for relative actions and require temporary guides and framing to be restored. External changes invalidate the observation; a partial comparison is never sent. The colors describe the local data axes, not anatomical direction. Transfer-function leaves link rules for interpreting a sweep, reading an existing curve, editing, and checking the live result. The model still has to interpret the request and evidence; the graph does not establish that a visual hypothesis is correct.

For scalar channels, the assistant can read the active edit state's 1D voxel histogram and follow `nextOffset` to read exact counts without truncating JSON.

The 1D sweep is not offered in either 2D transfer-function mode. The primary series moves a smoothstep ramp 6 percentage points wide through all four RGBA components of one scalar channel, advancing in 1% steps from 0% toward 100%. It stops after ten candidates or at the transparent endpoint (up to 101 primary captures). Only this series determines transitions.

When both 1D modes are available, each selected lit candidate, including the fallback if no transition qualifies, is paired with an unlit ramp at the same midpoint. Its width is 20 percentage points, reduced near zero to keep the lower endpoint nonnegative. This adds at most ten captures. Selection can choose either image, but a transition visible only with the wider ramp cannot create its own candidate. With only one mode available, the script keeps the primary series alone.

If the model selects a fresh unlit preview, a second series holds its lower threshold fixed and compares RGBA ramp widths of 0.20, 0.30, 0.40 and 0.50. The upper endpoint can lie beyond the sampled range. The rendering times and counts at each publication are cumulative, excluding model calls.

The script uses the usual commands to set each curve and wait for a new frame. Each TF change participates in regular persistence and recording. The sweep restores the original curve and rendering mode on completion, or on a capture error if the user has not changed the state. On Stop, it leaves the current settings in place.

The bridge requests renderer-owned previews at up to 512 pixels wide. The renderer downsamples the live frame, compares it to the supplied reference, and yields a preview only when that frame has no brick requests. The script chooses which opaque previews become PNG candidates. It can fall back to ordinary screenshots when raw previews are unavailable. GSC and MCP keep their normal screenshot path. Renderer timing is opt-in and has no dependency on the assistant. The start frame is the reference until the first candidate is selected, and each selected candidate becomes the next reference. Both sweeps select a candidate four steps after the difference crosses the cutoff if it stays above the cutoff, or sooner at the endpoint. The log records the reference, crossing, and selected steps and their measured difference. A change does not identify a material. Applying an inspected preview is a separate action that sets the captured isovalue or transfer function.

The bundled scripts first try recorded settings. For new frames they use `select_images` for both initial selection and refinement. If the general profile cannot receive images, the scripts use `describe` on the permitted image model and `select` on the resulting captions. A fitted or rotated retry always acquires new evidence. To change the analysis, edit the linked GSC; to change when the agent uses it, edit the workflow and rules in the knowledge package.

Applying a sweep preview, including a correction, takes a fresh screenshot through the ordinary capture command. The live image, not an earlier candidate, is the check of the applied result. When available, the decision can compare it against `preview_descriptions`. Every image supplied to the selector directly or by caption in the current series is eligible, not just the first choice. A report ID alone never authorizes a write. Replacing the series or changing the pose invalidates those handles.

For a named target without positive evidence, both assets ask for a null selection and use `emit field selection $choice`. If alternatives are permitted and still needed, the configured path tries fit, then a perpendicular view with a fresh inspection after each. The path ends after the final inspection. A general request may use the most informative preview. Visual preview writes lead to `preview.check`, then back to the interactive application step.

The bundled graph routes marking to annotations and distinguishes marker color from changing the volume's appearance. Magnifying or centering uses the current framing. Fitting the entire dataset is a separate method, not a preliminary zoom step.

Executed attempts carry `attempt_id` and an execution outcome. The app associates each live render with the confirmed changes since the previous capture or context boundary. An orientation pair shares one batch. The decision history presents these changes under the render event once, alongside the image finding. Failed operations, reads and unchanged commands do not count as changes. For state setters without an explicit change flag, an identical full app state readback (excluding frame counters) means unchanged. This comparison does not infer changes from partial receipts or count-only summaries. The model never chooses an attempt ID to evaluate. Recoverable errors go back to the model for bounded correction. Connection failures and uncertain mutation effects are not retried as prompt corrections.

The visibility and orientation goals run `inspect.render` with the observation model selected by the graph, then `inspect.goal` with the general model for visual requests. This automatic step uses its editable description as success criteria. The `goal_assessment` call sees those criteria, the active request, the current observation and a count of confirmed changes with up to six recent compact receipts (operation, bounded arguments and before/after differences where available). Only applied changes count. Repeated captures retain the evidence; a new subgoal, external edit or dataset change clears it. An existing state can satisfy a request without a write, but an explicit relative change needs evidence of its effect. A `met` result completes the subgoal without a new tool choice. Otherwise the graph may follow a conditional transition or resume execution with the finding. The verdict belongs to one render attempt and subgoal; it is not recomputed on navigation.

For graphs without that step, a decision with a live render returns a `goal_check` for the active request, separate from an operation receipt. A visible mismatch can accompany the next corrective command in the same response. If the model tries to close an unresolved goal without a reason it cannot proceed, BorgVR returns the finding to the execution loop once for that image. A genuine blocker is reported as an incomplete result, not a tool error or a completed subgoal. A new render is evaluated independently, and external changes invalidate the old live check. Debug builds show the structured finding on an `Assistant goal check:` line.

## Verification and scope

Debug builds show generated text or decision JSON (including partial output) on `Assistant model output:` lines, and dump the live snapshot and working notes on `Assistant app state:` and `Assistant conversation state:` lines in the Xcode console. Release builds do not emit these lines. These may include user information or dataset metadata. They do not dump raw images, credentials, or reasoning fields.

The unified log also records the start and duration of model calls, payload sizes, image count and transport error codes without recording any request or response content. The model-facing transfer function preview is capped at 192 uniformly spaced RGBA rows so it fits as structured evidence in the next decision. The native tool result and the renderer retain full resolution.

On a running GPU host `sudo ./setup.sh test` checks HTTPS, key enforcement, endpoint restrictions, vision and structured output using a synthetic image. This check does not establish how well a specific model recognizes anatomy or other structures.

Point 2 (target-directed visualization) is the first focus. Direct commands share the execution path. Learned personal routines and an exploratory collaborator are future work, not hidden modes in the current application.
