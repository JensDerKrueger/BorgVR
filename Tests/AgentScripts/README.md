# Agent comparisons

Choose **AI Assistant → Model assignments → Agent mode** in settings (or the chat
model dialog). Run the same files once with **Decision graph** and
with **Baseline** and with **Native function calling** (default), in separate batches.
The native variant uses the same baseline loop with API tools and linked
tool results. It requires a model endpoint with automatic tool calling.
Native runs now include available GSC functions (including sweeps); record
the tool catalog when comparing against older runs without these functions.
Keep the general model, viewport,
feature flags, dataset copies and time limits constant. Enable image sharing
on the **general** profile for visual baseline runs. For a single-model graph
control, assign both specialist roles to the general profile. The baseline
does not use specialist profiles, dataset knowledge, expert scripts or a
separate verifier. Compare these as systems, not as an isolated graph effect.

For a single-model comparison, run `setagent guided` (native with inline
tool guidance, GSC workflows and local command-effect measurements; no
specialist profile or separate result review).
To measure the added capabilities, run `setagent assisted` (native plus optional expert
lookup, perception, orientation and GSC workflows) and `setagent verified` (the same
with independent result review). Use the same specialist assignments in these two
runs. Only the general model reviews; enable its image sharing for that comparison.

The desktop runner snapshots the selection per file. Optional `setagent baseline`, `setagent native`,
`setagent guided`, `setagent assisted`, `setagent planned` (assistance plus one advisory plan per request),
`setagent verified` or `setagent graph` overrides it for that script only. A change starts fresh
conversation context. `set mode agentmode` reads the current selection.
The CSV agent column and ZIP agent_mode entry identify the actual mode.
Each run can send images to the configured endpoint and leaves the view changed.
Use non-sensitive data, start with no annotations, outside collaboration.
Each script saves the global background, initializes both colors to RGB
(0.05, 0.05, 0.08) and selects solid mode. It restores the saved background
on normal completion. The default transparent PNGs alone cannot detect
background changes; check the exported model state as well.

Compare two run directories without modifying the inputs:

```
python3 Tests/AgentScripts/review.py /path/to/graph --compare /path/to/baseline --output /tmp/comparison.html
```

The report pairs scripts and test names using the current script sources.
Keep scripts identical between runs. It flags different start PNG bytes;
inspect the actual images (small pixel differences are possible). Only groups
with output in at least one folder appear. If a batch fails before producing a
file in either folder, check the batch log. Later turns inherit earlier results:
report them as sequences, not independent samples. The baseline sees the
current state and permitted image, not the dialogue of completed requests.
It retains the question and reply when the model explicitly asks for clarification.
Score ambiguous follow-ups separately from self-contained prompts. Review visual outcomes and
unnecessary changes separately from technical checks and elapsed time.

## Additional cases

The full suite has 17 scripts, 49 turns and 13 distinct datasets. The twelve
new scripts each contain three turns and use a fixed dataset UUID
(see line 2). C60 uses the bundled 64³ data. The other
files need the matching catalog entries. Original data are not included here.

| File | Primary review criteria in order |
|---|---|
| [kiwi](kiwi.gsc) | Radial seed pattern visible; describe without edits; clear all clip bounds. |
| [orange](orange.gsc) | Recognize radial segments in the section without edits; center and magnify the core; restore overview with the section intact. |
| [tomato](tomato.gsc) | Expose chambers; zoom into one of them from the follow-up; restore the whole exterior. |
| [engine](engine.gsc) | Parallel projection and box; exact upper Z half-cut; perspective without box, same cut. |
| [bonsai](bonsai.gsc) | Pot below crown; magnify trunk at soil; fit the entire tree keeping rotation. |
| [piggybank](piggybank.gsc) | Reveal coins inside the shell; describe their position at the bottom without edits; show intact shell. |
| [pollen](pollen.gsc) | Describe the projections on the surface; magnify one at the rim; fit the grain. |
| [c60](c60.gsc) | Negative control: no visible screw, no edit; exact ISO 0.70; repeat without unnecessary change. |

Use the C60, engine and no-edit tasks as controls. The other goals do not
prescribe a particular TF, tool sequence or camera pose. A passing status is
not a visual verdict. Inspect the receipts for unexpected transient changes.

### Medical volumes

| File | Primary review criteria in order |
|---|---|
| [kidneys](kidneys.gsc) | Count the kidneys visible on either side of the central vessel without edits; zoom into the one on the viewer's left; show both again without rotation. |
| [vessels](vessels.gsc) | Magnify any clear branch point; describe the visible branching without edits; fit the vascular tree without rotation. |
| [chapel-hill](chapel-hill.gsc) | Expose bone on a second head CT; face both eye sockets toward the viewer; magnify the image-right socket. |
| [whole-body](whole-body.gsc) | Enlarge both knees together; zoom further into the image-left knee; fit the scan without rotation. |

These are visualization tasks, not diagnostic questions. Left and right refer
to the image immediately before each prompt, not patient laterality. The kidney
volume contains two kidneys despite its singular description. Check visibility
in the actual starting render; don't penalize a truthful report of occlusion.
Review the initial PNGs before scoring: the presets were chosen from voxel
projections and sections, not validated on a particular GPU or viewport.
Only run on data approved for the configured model endpoint and export location.
Keep results by dataset as well as by prompt so the five Visible Human scripts
do not dominate. Keep at least one volume per domain out of prompt tuning.

## Original Visible Human scripts

These are retained unchanged for historic comparison. The section prompts
explicitly request a sweep, which is not a native baseline tool. Score these
separately. The sequence's TF-change check for teeth can fail even when the
teeth are clearly visible in the bone view. Accept either visual solution.

Select the five GSC files together in Run Script or drop them into the macOS
render window together. The runner executes them serially in the supplied order,
records failures and continues; Stop cancels the entire batch. Each script starts
with fresh interpreter variables and test results. A batch passes only if every
script passes. The log shows the order and shared run ID. Enable the
assistant, select the desired profiles and allow image sharing for the models
that need it. The catalog must contain the Visible Human head CT with ID
`368AF4AC-CD8F-46B5-8C94-1D771EA3FE25`. Start outside a shared session.

These are live tests: they open the dataset, reset the visualization, send real
requests and leave the last visualization in place. Each file starts a separate
conversation. Prompts within a file share context. The scripts mute speech,
not the final text. Each prompt has a five-minute limit.

All five scripts use `setfactcache off` to exclude persistent dataset knowledge without
deleting anything. To compare a warm run, use `setfactcache readonly` with an
already populated dataset. `setfactcache on` allows writes to the same encrypted
store as chat. This override lasts only for the current script. `clearcontext`
does not clear facts.

Learning is committed before the prompt finishes. Use `waitprompt` after `aprompt`.
The former `waitfacts` and `setmodel knowledge` commands are retired. `getfacts`
reads notes, preview series and recent findings. `setfacts` replaces only the notes.
`exportfacts "facts.json"` includes the working cache and saved views with RGBA
control points, never a private research notebook. `clearallfacts` clears the
agent's cache, not notebooks. Use `setfactcache off` for a cold test.

Each script waits for the new opening's first frame, sets a fixed pose and
rendering mode, then waits for paging and captures `<case>-start.png` before
the first prompt. Use the same render window dimensions when comparing runs.
The scripts use a 45-degree perspective view without a bounding box and restore
these three display settings on normal completion.

| Script | Starting view | Checks | Inspect in the screenshots |
| --- | --- | --- | --- |
| [Sequence](visible-human-sequence.gsc) | Frontal head and chest, unlit bone TF | Completion, lighting, TF changes and repeat stability | Skin, bones, teeth, skin, skin |
| [ISO](visible-human-iso.gsc) | Same framing, ISO 0.38 | Mode retention and ISO threshold order | Skin and bone surfaces |
| [Clipping](visible-human-clipping.gsc) | Frontal skull close-up, ISO 0.38, no cut | Async request, clipping tool use, all six reset bounds | Whether the opening faces the viewer |
| [Orientation](visible-human-orientation.gsc) | Upright 45-degree oblique view, lit skin TF | Combined task and subsequent rotation | Frontal and top views |
| [Section](visible-human-section.gsc) | Frontal cut at Y minimum 0.5, lit TF | Lighting choice and preserved clip value | Contrast on the plane versus lung surface detail |

The scripts write to `AgentTests/$runID` beside a local dataset or under the
configured data directory for a built-in dataset. The macOS runner supplies a
new UTC timestamp and random suffix per invocation, shared by all files in that
batch. Use each script once per batch. CSV contains one row per expectation; ZIP
contains the request logs and images, numbered by turn. These files are not
encrypted. The section script also exports the two transfer functions.

A failed expectation is recorded without stopping the following cases. For
this dataset, front faces local -Y and the crown faces -Z. The orientation test
allows 15 degrees of error and ignores roll. If the clipping test remains
frontal, it checks that the near side was cut and the far side retained.

Generate a local before/after report with Python 3.9 or newer:

```
python3 Tests/AgentScripts/review.py "$HOME/BorgVRData/AgentTests/DEINE-LAUF-ID"
```

Open `review.html` beside the PNGs. Use a separate directory per run. Counts
and times are per prompt, not per assertion. The report uses the checks recorded
at run time, so earlier CSVs do not retroactively test the new angles. A completed
turn and passing checks do **not** establish that the right anatomy is visible.
Inspect the paired images and review the ZIP before accepting a visual change.

To override the configured models, insert e.g. `setmodel general "Qwen"` and
`setmodel recognition fallback` after `clearcontext`, using your own profile
names. See the [GSC reference](../../html/gsc.html#assistant-tests).
