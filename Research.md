# Research notebook and site workers

**Pilot.** A question is not a measurement, a rendering is not ground truth, and a
copy is not a second specimen. The shared Swift sources in [Research](Research)
run in the assistant library and the terminal companion. Neither a model server
nor a viewer session is required for a site measurement. No change to the
dataset server protocol, ai2 containers, or deployed C++ server is required.

## Try it in a viewer

1. Open a local, unmodified unsigned 8- or 16-bit scalar volume. Create two
   marker points or one measurement with two points. Select the points in 3D;
   a screen pixel is not a unique point on a transparent ray.
2. Open **Research notebook** from the assistant toolbar (book) or from
   **Dataset knowledge**. Select **Read and learn** for writes. The notebook
   works without making model requests. Optionally ask the assistant whether
   the regions are connected in other specimens. With the bundled graph this
   can supply a neutral *draft*, not an automatic execution. In a custom graph
   link a rule for `scalar.path6.v1` to the open workspace. The graph editor
   exposes it as a rule operation, not a remotely callable tool.
3. Enter an author and a neutral question. Confirm A and B, choose the side of
   the threshold and a padding in voxels. Record the question and use **Measure**.
   The point coordinates, selection identifiers and BorgVR dataset view are
   captured together. Refresh the selection if the scene changes. Restoring a
   view requires confirmation and only restores what the native view format
   supports. Annotations are not recreated. Archived point positions don't
   silently follow later movements of an annotation. Correct the question to
   capture a different mapping.
4. Record a separate interpretation. Link support or disagreement to an
   entry. Corrections and withdrawals supersede that record and invalidate
   dependent interpretations and results transitively. History remains visible
   on demand. A conflict is not resolved by counting votes.
5. Export the **question**. Review its label: it is plain text and may itself
   identify a project. No source path, example point, answer, prompt, screenshot,
   or view is included in this file. Import it on another volume, select
   corresponding points anew, record and measure. A viewer can export a
   **result** after reviewing the disclosure form. Provide a site alias and
   only a verified, shared specimen identifier; leave it blank if unknown.
   Import the JSON on the original question using **Import results**.
   Each site report is a complete snapshot for one question revision.
   Increase its report revision to replace it. Use a worker to report multiple
   volumes from one site together. A local withdrawal does not erase exported
   copies. Reports are not signed: verify the source independently.

### What the result means

`scalar.path6.v1` is a widest-path measurement on channel 0, level 0. Positions
are normalized XYZ in volume space. A component maps to
`min(n-1, floor(p*n))`. The two points are included, and must map to different
voxels. The domain is their bounding box plus the specified margin clipped to
the original volume. Only six face neighbors count. Input is normalized by
the integer storage range, **not** by the observed extrema, TF, or physical units.
The worker expands UInt8 codes to UInt16 by multiplication by 257. It excludes
brick overlap and never renders. The guardrails are 16,777,216 voxels, 8,192
bricks and a 128 MiB maximum decoded brick. No automatic downsampling.

For bright paths the critical value is the greatest minimum along any path;
for dark paths it is the smallest maximum. Threshold comparisons are inclusive.
All thresholds connected: supported. None connected: contradicted **inside this
box at these thresholds**. Mixed: inconclusive. The viewer sets one threshold;
JSON supports up to 32 sorted distinct values. A reused measurement requires
matching data, mapping, direction, box and procedure. No claim is made about
physical permeability, anatomical identity or a route outside the box.
Coincident endpoints, incompatible data, insufficient budget and technical
errors are not evidence of disconnection. Point uncertainty is metadata only.

### Storage and release

- Chat, working knowledge and research notebooks are separate. A notebook is
  a private encrypted, atomically replaced file per global dataset ID and saved
  edit state, with a separate keychain account. The file cap is 32 MiB. This
  is a single-writer client store, not a replicated database. The notebook
  has its own deletion action. A captured view can contain sensitive settings.
- Cache learning records the originating run, observed models, app build,
  fingerprint of the package and resolved scripts, and measured settings if
  available. Old notes are retained, not upgraded into verified evidence.
  `clearfacts`, `clearallfacts`, and `exportfacts` do not delete or export a
  notebook. Copy interesting cache observations into the notebook explicitly.
  Model-visible notebook text is opt-in. Revocation affects future context
  construction, not prior requests, transcripts, or already saved copies.
- No automatic sharing between sites. The optional folder transport assumes
  trusted operators, access-controlled storage, one writer per role, and atomic
  rename. Use protected storage and trusted mounts. A file is **not**
  authentication. Never use public writable shares or expose private working
  directories in a dataset catalog. No shared or imported script is executed.
  The terminal service does not provide a public network API or federated login.

## Headless

Build the macOS `TerminalServerApp` target. Run each role as its own process,
with a private directory containing its local JSON configuration. Use absolute
paths. Append `--watch` to poll every ten seconds; omit it for one cycle. Stop
with Ctrl-C. The same binary without `research` remains the normal data server.

### Inventory

Create `inventory.json` in the private inventory directory:

```json
{"directory":"/srv/volumes","budgetPerScan":8}
```

```
TerminalServerApp research inventory /srv/private/inventory --watch
```

Top-level .data files only. Publish immutable volumes atomically, each with a
unique ID. The private profiles.json caches header information by path, size
and modification time. candidates.json groups copies by ID. Optional keys
`reference` (dataset UUID) and `minimumSimilarity` (0 to 1) rank unsigned
scalar candidates by intersection of the normalized 64-bin marginal histograms
when available. Missing histograms are not negative results. Similar intensity
does not establish the same structure. Discovery does not authorize release,
registration or a new numerical test. No offscreen GPU or VLM is launched.

### Coordinate and measure

Configure one private directory per investigation for the coordinator and
one per site. Provision an existing, dedicated exchange directory per partner
that only that partner and coordinator can access. On each host use the local
mount path. In the example, replace the **entire** question and approved
objects with the same viewer-exported JSON. The sample case refers to the
repository's c60_32.data; its two example points are purely test coordinates.

`coordinator.json`:

```json
{
  "question": {
    "id":"205051F5-92F8-45EA-BBBF-4F5940259F69",
    "revision":1, "procedure":"scalar.path6.v1", "label":"Connection A to B?",
    "bright":true, "thresholds":[0.2,0.5], "padding":8, "subscription":true
  },
  "peers":{"north":"/srv/exchange/north"}
}
```

`site.json`, reviewed by the local data owner, never supplied by a peer:

```json
{
  "site":"north", "exchange":"/srv/exchange/north", "budget":10,
  "approved": {
    "id":"205051F5-92F8-45EA-BBBF-4F5940259F69",
    "revision":1, "procedure":"scalar.path6.v1", "label":"Connection A to B?",
    "bright":true, "thresholds":[0.2,0.5], "padding":8, "subscription":true
  },
  "cases":[{
    "file":"/srv/volumes/c60_32.data",
    "mapping":{
      "source":{"dataset":"90C26C6A-5A02-40EA-AA59-37E3E7022BF9","specimen":"example-1"},
      "points":{"a":[0.42,0.48,0.49],"b":[0.57,0.52,0.51],"annotationIDs":[]},
      "confirmedBy":"local operator","revision":1
    }
  }]
}
```

```
TerminalServerApp research coordinate /srv/private/coordinator
TerminalServerApp research site /srv/private/north
TerminalServerApp research coordinate /srv/private/coordinator
```

- Only matching, approved questions run. The site assigns points locally and
  releases dataset ID, optional specimen, acquisition and reconstruction
  identifiers, mapping revision, run UUID, execution status, critical value and
  verdict. Omit origin fields when unverified. No aggregate-only privacy mode.
  The site keeps the full run including local coordinates and errors privately.
- Each cycle updates `*-inbox.json` for the viewer and `*-summary.json` at
  the coordinator. Pending sites are not counted. Dataset copies cannot inflate
  specimen counts. Known distinct specimen IDs are required for counting;
  reruns or reconstructions of the same specimen remain grouped. Disagreements
  are displayed. No global proof of independence is inferred from identifiers.
- A one-shot report is frozen. A subscription can accept newly approved cases,
  missing files that arrive later, or a higher mapping revision. Budget
  counts runs, including failures, per question revision. For corrections
  change the mapping and increase its revision; for changed criteria issue a
  new question revision. No automatic retry of a failed run with identical
  inputs. Stop outstanding workers for old questions or cancel explicitly.
- Set `cancelled:true` in coordinator.json and run coordination again. A site
  checks during reading and traversal and on subsequent cycles. Set
  `withdraw:true` in site.json to publish a withdrawal. The coordinator must
  collect again. These are terminal states for that revision. Stop watchers
  before changing roles. Protect or delete the private logs separately.
- To reproduce the local two-site controls: `sh Tests/Runner/test-research.sh`.
  `sh Tests/run.sh --apple` includes the built-library notebook test.
