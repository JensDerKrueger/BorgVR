# Visible Human regression scripts

Run one file at a time by dropping it into the macOS render window. Enable the
assistant, select the desired profiles and allow image sharing for the models
that need it. The catalog must contain the Visible Human head CT with ID
`368AF4AC-CD8F-46B5-8C94-1D771EA3FE25`. Start outside a shared session.

These are live tests: they open the dataset, reset the visualization, send real
requests and leave the last visualization in place. Each file starts a separate
conversation. Prompts within a file share context. The scripts mute speech,
not the final text. Each prompt has a five-minute limit.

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

The scripts overwrite matching files in `AgentTests` beside a local dataset or
under the configured data directory for a built-in dataset. Move previous
results before comparing models. CSV contains one row per expectation; ZIP
contains the request logs and images, numbered by turn. These files are not
encrypted. The section script also exports the two transfer functions.

A failed expectation is recorded without stopping the following cases. A
completed turn or changed transform does **not** establish that the model
identified the correct anatomy. Compare the PNGs and review the ZIP before
accepting a visual change.

To override the configured models, insert e.g. `setmodel general "Qwen"` and
`setmodel recognition fallback` after `clearcontext`, using your own profile
names. See the [GSC reference](../../html/gsc.html#assistant-tests).
