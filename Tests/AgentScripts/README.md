# Visible Human regression scripts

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

Use `setmodel knowledge "profile name"` or `setmodel knowledge fallback` to
choose the model that rewrites the document. `set knowledge getfacts` waits
for pending revisions and reads the whole text. `setfacts $knowledge` replaces
only the text, not the stored rendering parameters. `exportfacts "facts.json"` includes
both the document and the saved views with RGBA control points. Use `waitfacts` before `saveconversation` to
include the asynchronous update in the request log.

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
