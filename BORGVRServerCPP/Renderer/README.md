# Headless Vulkan server renderer

Optional C++17 module. With the default build the server has no renderer
sources, graphics dependency or GSC shell command. The local console and
Python binding share the synchronous C++ `server_renderer::RendererSession`
implementation. Each session creates a device only on the first graphics
operation. The one-shot `runGSC(path, log)` wrapper still uses a fresh session.
There is no network endpoint for executing scripts.

For a local native function-calling run, see the [optional agent host](../Agent/README.md).
It drives this session without a Swift installation. The existing session callback
and analysis CLI remain single-image description interfaces.

## Build from BORGVRServerCPP

Linux requires Vulkan headers, the loader and an installed driver with
Vulkan 1.1 compute support. On Ubuntu the headers and linker library are
in libvulkan-dev. No display server, surface, swapchain or window toolkit
is needed.

```
make SERVER_RENDERER=1
make SERVER_RENDERER=1 test-renderer
```

On macOS these same commands work without an SDK. GSC runs, but Vulkan
commands report a runtime error and the test checks that error instead
of dispatching to a GPU. To render, opt in to a local static MoltenVK
build, for example Homebrew on Apple Silicon:

```
make SERVER_RENDERER=1 MOLTENVK_ROOT=/opt/homebrew/opt/molten-vk all test-renderer
xcodebuild -project BorgVRServer.xcodeproj -scheme BorgVRServer SERVER_RENDERER=1 SERVER_MOLTENVK=1 build
```

Xcode defaults MOLTENVK_ROOT to the above path. Override for a different
prefix. The static library must match the target architecture.

On Windows, install the Vulkan SDK and restart Visual Studio so it picks
up `VULKAN_SDK`. Open `BorgVRServer.sln` and select `Debug Renderer` or
`Release Renderer`. Plain `Debug` and `Release` do not require Vulkan.
Native x64 and ARM64 builds use `Lib`. For cross-compilation, install the
SDK libraries for the target: `Lib-X64` on ARM64 or `Lib-ARM64` on x64.
The equivalent Developer Command Prompt invocation for an x64 build is:

```
msbuild BorgVRServer.sln /p:Configuration="Release Renderer" /p:Platform=x64
```

## Render a volume

From BORGVRServerCPP start an enabled server (`./build/borgvr_server -d ..`)
and enter `gsc Renderer/volume.gsc` at its console. The script opens the
bundled Visible Human head and writes head-bones.png and head-surface.png.
Paths are relative to the server's working directory, not the script.
Existing PNGs are overwritten.

For unattended runs use `./build/borgvr_server -d .. --gsc Renderer/volume.gsc`.
This reads the local catalog and exits without listening. Errors produce
a nonzero exit status. Only run trusted scripts: they can read and write files.

```
opendataset ../c60_32.data
rendermode iso
isovalueNormalized 0.44
rendersize 512 512
screenshot c60.png true
```

## Persistent sessions

The running server console keeps one renderer. Submit a script with
`gsc <file>` or a single instruction with `gsc -e <command>`. For example:

```text
gsc Renderer/volume.gsc
gsc -e addrotationy 90
gsc -e screenshot side.png
gsc --reset
```

In Python, from BORGVRServerCPP:

```python
from Renderer.session import RendererSession

with RendererSession("./build/borgvr_server", directory="..") as renderer:
    renderer.execute('opendataset "head_32.data"\nrendersize 512 512')
    print(renderer.execute("screenshot first.png"))
    renderer.execute("addrotationy 90")
    print(renderer.execute("screenshot side.png"))
    renderer.reset(keep_device=True)
    renderer.run_file("BORGVRServerCPP/Renderer/headless.gsc")
```

Each Python session owns one separate `--gsc-session` subprocess. It scans
its directory once, never listens on a port, and exits when the context
manager closes stdin. The server console instead uses the live server catalog.
Calls are sequential. The dataset, cached bricks, view, edits, variables,
referenced captures and `setdir` survive between submissions. Send whole
if/repeat blocks together. A failed submission reports its line number;
earlier changes are not rolled back. Opening another dataset replaces the
volume, not the entire session. Avoid reopening it to reuse cached bricks.

- `gsc -e reset` / `renderer.execute("reset")`: reset the view only.
- `renderer.reset(keep_device=True)`: discard dataset and GSC state, retain
  the Vulkan device. Select a different device only after a full reset.
- `gsc --reset` / `renderer.reset()`: start fresh and release the GPU resources.

Both Python submission methods accept an optional
`on_prompt(dataset_id, question, png_base64, visualization)` callback returning
text. Without one, a GSC `prompt` fails without sending any data. Callbacks
must not submit further work to the same session.

## Paging and output

- `opendataset` takes a path or catalog UUID. Opening reads metadata;
  `waitloaded [n]`, `waitidle [n]` and `waitframes n` are synchronization
  points only: no background frames are produced. Each capture completes
  paging before returning. The file stays mapped and only requested
  bricks are decoded into the 3D atlas, including their overlap.
- `brickcache 256` sets the voxel atlas budget in MiB (1..4096, default 256)
  for subsequent opens without evicting the current volume's bricks.
  Capacity is rounded down to whole slots.
  Staging (one or two banks of up to 32 MiB or one brick each), edit
  scratch, page tables, request bits, image and per-ray state are additional.
  FIFO residency persists across frames. Up to four workers decode CPU batches;
  excess requests can be prefetched in the second bank during GPU execution.
  When the atlas supports storage writes, a compute shader scatters each
  batch into consecutive atlas slots, wrapping at the end of the cache.
  Discrete GPUs use one linear transfer into an extra device-local buffer
  (one batch, up to 32 MiB or one brick); integrated GPUs read staging
  directly. Unsupported devices, formats or dispatch sizes use standard
  buffer-to-image copies. Both paths use the same filtered 3D texture.
  For unedited volumes the renderer can unpack independent LZ4 blocks on the
  GPU just before the scatter pass. This includes single-block Apple streams.
  It decides per batch (including prefetch), counting only compressed pages.
  Current conservative cutoffs: at least 8 KiB per decoded brick, and at least
  128 compressed bricks / 2 MiB decoded on discrete GPUs or 192 / 4 MiB on
  shared-memory GPUs. Both count and size must qualify. Raw pages can travel
  in the same packet. Dependent streams, ASTC, RGB expansion and packets
  without space savings use CPU decoding. Eligible volumes reserve up to
  one additional batch on discrete GPUs or two on shared-memory devices.
  `gpu_lz4_bricks` counts GPU decodes; `uploaded_bytes` remains the decoded size.
  Render pipelines are specialized lazily by mode, channel count and adaptive
  sampling. Repeated picks reuse volume-only positions until the view changes.
  On discrete GPUs the working page table, subbrick masks, ray cursors,
  accumulators and result image stay in device-local memory. Each pass
  sends changed page-table ranges and reads request bits, classification
  bits and completion/LOD statistics, not the per-pixel ray state.
  Integrated GPUs keep the shared, directly mapped path.
- `bricklod auto` selects the level at each brick entry, using the
  projected pixel footprint and a screen-space error of 0.25. Perspective
  uses the distance to the camera; orthographic projection uses a constant
  distance of 2.4 divided by model scale. The log shows the range visited.
  `bricklod 0` forces the finest level even under memory
  pressure. Unlike interactive Metal previews, output waits for the
  chosen level. Each missing brick suspends the affected rays, preserving
  sample position and any accumulated linear color and opacity. Check the
  console for passes, empty pages, uploads, evictions and transferred bytes.
- `setlodblending true|false` (default true) blends adjacent automatic levels
  over 0.3 LOD steps. Fixed LOD, brick diagnostics and views entirely below
  the first transition use the single-level shader. Requires two atlas slots.
- `setsubbrickskipping true|false` (default true) tests min/max ranges
  with a one-voxel interpolation halo. Bricks with overlap, side >16 and
  at least four interior voxels per axis use a 4x4x4 grid. The GPU classifies
  new slots and refreshes resident masks when the active ranges change. The
  integer DDA advances all tied axes at once, without an iteration cap or
  epsilon steps. Adaptive spans end at cell boundaries on mixed pages.
  ISO requires every independent channel
  to reach the isovalue; TFs use the union of active scalar ranges.
- `setoversampling 2` (0.1..16), `setsamplejitter false|hash|blue` (legacy `true` selects hash) and
  `setscreenspaceerror 0.25` (positive) set fixed offline sampling parameters.
  Blue noise is the default. Jitter uses a deterministic phase per ray, not a frame counter.
- `rendersize width height` accepts 1..8192 per side (default 512 square),
  subject to Vulkan buffer limits. `resize width height pixels content`
  is the equivalent shared with Mac GSC. `screenshot file.png [true|false] [width]`
  saves a straight-alpha PNG; false composites over the background.
  The optional maximum width only shrinks images. A premultiplied area
  filter preserves aspect ratio after rendering at the original LOD.
- `background solid r g b` or `background gradient r g b r g b` sets
  the opaque background. Default black. RGB components are in 0..1.

## Imaging

```
set first capture 512
isovalueNormalized 0.5
set second capture 512 true $first
set change difference $first $second
log "Visible change: $change"
savecapture $second "preview.png"
extendedscreenshot "result.borgvrcapture" true
```

- `capture width [alpha] [reference]` renders at the current resolution and
  area-filters on the GPU to at most the requested width (1..1024). Default
  true keeps alpha; false flattens onto the configured background. Captures
  downsample directly from the GPU image unless CPU measurement labels
  must be composited first. They store premultiplied sRGB bytes, not PNGs.
  Passing the previous handle
  folds comparison into the downsampling dispatch. At most 32 captures can
  be live; overwriting or unsetting their last variable releases them at
  the next capture.
- `difference` counts pixels differing by at least 16 in any RGBA byte,
  divided by the union with alpha >=16 (at least 1% of the image, minimum
  one pixel). Different dimensions return zero as in the Mac client.
  `savecapture` writes a straight-alpha PNG. `progress current total` logs
  script progress.
- `extendedscreenshot filename [alpha]` writes BVRPOS1: a PNG plus one
  normalized XYZ triple per pixel, NaN for misses. ISO uses the first hit;
  compositing uses the strongest contribution, including across page misses.
  With overlays the server renders positions separately so annotations never
  replace a volume hit. In brick diagnostics there is no volume hit: all positions
  are NaN, avoiding a second pass that would populate the atlas.
  `Tests/Server/imaging-comparison.gsc` exercises both
  projections, captures, comparison and XYZ output against the Mac client.

## Scene commands

Run `gsc Renderer/scene.gsc` for a complete example. A session has its own
scene. Opening a new dataset clears edits, annotations and TFs.

- `reset` restores the Swift initial rotation, scale, translation, clipping,
  TFs, lighting and ISO setting, without dropping edits or annotations.
- `setdir path` creates a session-local base for subsequent relative asset and output paths.
  Absolute paths still work; the process working directory does not change.
- `set mode getstate renderMode` reads a state field. Supported fields include
  `rendererReady`, `dataset.id`, `dataset.description`, `dataset.dimensions`,
  `dataset.physicalExtentMeters`, `transferFunctionCount`, `normalizedIsoValue`,
  `transform`, `clipMinimum`, `clipMaximum`, annotation counts and visibility,
  lighting, background and rendering options. Arrays accept zero-based suffixes
  like `transform.rotation.3`. This is not a snapshot of the app UI.
- Optional conversion: set `BORGVR_CONVERTER` to the absolute path of the
  project's TerminalConverterApp executable. There is no shell expansion.
  `exportdataset input.data output.nrrd lod` reads a stored LoD, not live edits.
  `importfile source output.data "description"` supports NRRD/NHDR, QVIS,
  PVM, IV3Dm, Zarr, UVF and VFF; `importdirectory` reads a DICOM directory.
  Use `setimportbricksize`, `setimportoverlap` and `setbordermode` before
  importing (defaults: 32, 2, 0; border 0 zero, 1 clamp, 2 repeat).
  Requires the converter with `--border-mode`. Destinations must not exist.

- Unsigned 8/16-bit channels (1..4), UInt32 scalar or RGB(A). Color
  datasets bypass the TF. Raw and LZ4-compressed bricks are supported.
- `rendermode tf|lighting|iso|tf2d|lighting2d` or `setmethod 0..4`
  in that order. TF is the script default. `isovalueNormalized 0.3` is relative
  to the maximum; `isovalue` uses the full format range.
- `smoothstep 0 0.24 0.10 [grayscale|rainbow]` uses channel, start and width.
  `settransferfunctionjson 0 '[[0,0,0,0],[255,255,255,255]]'` sets RGBA8
  samples. `settransferfunctioncomponent 0 3 '[[0,0],[0.5,1],[1,1]]'`
  replaces only alpha with linear interpolation of stops (R/G/B/A=0..3).
- `settransferfunctionmixer 0 '{"bands":[{"shape":"gaussian","center":0.4,"width":0.08,"color":[1,0,0],"opacity":0.75}]}'`
  replaces all editable bands. Read them with `set recipe gettransferfunctionmixer 0`.
  Empty bands restore the base; `gettransferfunction 0 true` returns the base rather
  than the current mix. See [the common mixer contract](../../README.md) for all
  parameters. Keep both files written by `savetf` for editable exchange with BorgVR.
- `settransferfunction2d 0 '[{"shape":"ellipse","center":[0.45,0.2],"size":[0.3,0.4]}]'`
  uses normalized scalar/gradient magnitude. Rectangle, ellipse, polygon
  and arc support color, gradients, curves, opacity, softness and cutouts.
  `resettf` restores the server defaults.
- `setlightdirection x y z`, `setambientlight r g b`, `setdiffuselight r g b`,
  `setspecularlight r g b`, `resetlighting`, `setalphaepsilon n`,
  `setopacityadaptivesampling true|false`.
  Alpha epsilon is a brick visibility threshold, not a per-sample cutoff.
  ISO requires every channel to reach the isovalue; in TF modes any channel
  can contribute. TF2D also uses the file's per-brick gradient bounds
  when available and not invalidated by edits.
- `setrotationquaternion x y z w`, `resetrotation`, `addrotationx degrees`
  (also y/z), `settranslation x y`, `setscale factor` or `zoom factor`.
  Scale is absolute (default 1); the unscaled longest side is one world
  unit. Pan is in world units. The camera is at +Z, distance 2.4.
  `setparallelprojection true` selects orthographic instead of perspective.
  `setfieldofview degrees` sets the vertical FOV (10..120, default 45).
  Both frame a height of 2 * 2.4 * tan(FOV/2) at the origin.
  `set a viewangle x y z` measures the angle in degrees between a nonzero
  local direction and the viewer (+Z) after model rotation, independent
  of zoom, pan and projection.
- `set p pick x y` returns the normalized volume position as `[x,y,z]`
  or `none`. Append `x`, `y` or `z` for one component. Screen coordinates
  are normalized from the top left. Picking renders a new position buffer.
  `focus_at x y [factor]` centers the chosen pixel and zooms by 1..8
  (default 2). On a miss only the depth is borrowed from within 10% of
  the shorter screen side. `rotate_around_point x y degrees` requires
  a direct hit and rotates clockwise around it. `zoom_to_fit` centers
  the full projected volume box without changing its orientation.
- `clip xmin xmax ymin ymax zmin zmax` and `resetclip` use normalized bounds.
  `showboundingbox true` draws the full, unclipped XYZ-colored box at its actual depth.
- `showbricks true` replaces normal raycasting with a read-only traversal of the
  current atlas. Red indicates resident pages, green empty regions and blue
  missing pages (including those using a coarser fallback). Each crossed unit
  contributes 0.1 opacity. Empty subtrees are counted as one unit; mixed
  resident bricks use the subbrick mask when enabled. `showresidentbricks`,
  `showemptybricks` and `showmissingbricks` toggle the contributions independently.
  Capture a normal frame first to inspect a populated cache. A diagnostic
  screenshot alone does not fetch any bricks.
- `addspheremarker name x y z radius r g b`, `adddirectionalmarker` with
  three extra origin coordinates, `addstrokemarker name radius r g b x y z ...`.
  Also `setspheremarker`, `setstrokemarker`, `removemarker`, `clearmarkers`,
  `hideobjects true|false`. Positions are normalized.
- `setmeshinstance instanceUUID assetUUID name tx ty tz qx qy qz qw sx sy sz visible`
  creates or replaces one instance after opening a volume. The translation
  is in meters relative to the volume center. The rotation is a quaternion;
  scale factors must be positive. Multiple instances can share one asset.
  `removeobject nameOrUUID`, `clearobjects` and `hideobjects true|false`
  apply to both markers and meshes. Volume picking ignores both.

  Put Swift BVRMESH1 v2 `.mesh` files in the server dataset directory.
  The catalog resolves the embedded UUID, not the filename. As a fallback,
  the renderer checks for `<UPPERCASE-UUID>.mesh` beside the volume and script.
  Meshes, markers and measurements require a Vulkan graphics + compute queue. A depth-tested pass
  supplies the nearest opaque surface to the volume raycaster. The shader
  combines base and vertex colors with an optional sRGB texture, using
  linear filtering, repeat addressing and eye-relative diffuse shading.
  Embedded textures may be non-interlaced 8-bit PNG or baseline grayscale
  or YCbCr JPEG (one scan, sampling factors up to 2). The decoder limits
  each dimension to 16384 and the pixel count to 64 Mi pixels.
- `setmeasurement id length|area|volume name pointId x y z ...` measures
  polyline length, projected convex area or convex volume in physical
  units. Coordinates are normalized. The console reports SI values;
  the image uses built-in numeric glyphs in mm, square mm and cubic mm.
  `removemeasurement id`, `clearmeasurements`, `hidemeasurements true|false`.
- `erasevolume x y z radius`, `restorevolume x y z radius`, `editvolume erase|restore x y z radius ...`
  use **meters from the minimum corner**, not normalized positions.
  `setvolumeeditchannels all` or a list of zero-based channels selects
  components. Edits are applied to brick copies including their borders.
  `clearvolumeedits` resets the active copy. Named snapshots use
  `neweditstate name`, `duplicateeditstate name`, `selecteditstate name|original`,
  `renameeditstate old new`, `deleteeditstate name`, `logeditstates`.
  The source file is never modified. The brush updates a sparse CPU mask.
  A compute shader applies it to affected level-zero pages before upload;
  coarser levels use child interiors and integer averaging. Oversized masks
  and 16-bit RGB use the CPU materializer. Resident pages outside the old
  and new mask are preserved.
- `set active hasvolumeedits` and `set busy volumeeditsbusy` return booleans.
  Edits are synchronous from the script's point of view.
- `saveeditstate root [name]` writes a **new UUID directory** under root
  with Swift's binary `edit-state.plist` and `mask.checkpoint` (v3).
  Use the directory printed in the log in `loadeditstate root/UUID [alias]`.
  Loading checks dataset UUID, dimensions, spacing and channels and replays
  complete records from an optional Swift `brush.journal`. This is explicit
  snapshot exchange, not a shared live journal or automatic session restore.
- `exportediteddataset new.data [name description]` exports the active
  version with a new UUID, provenance, all levels and updated ranges and
  scalar histograms. `exportisosurface new.obj [value]` extracts the
  active level-zero scalar field (minimum across independent channels)
  using MC33 with smooth normals in centered meter coordinates. The value
  is relative to the full component range, defaulting to the current ISO
  parameter. Use `setnormalizeisosurfaceexport true` before `exportisosurface` to
  map the longest source-volume axis to [-1, 1], keeping the aspect ratio,
  origin and normals. Set it to `false` (default) for meters. Neither export
  replaces an existing file.
- BorgVR sliced LDR ASTC 4x4 and 8x8 RGB(A) bricks stay compressed on
  devices with filtered 3D ASTC support (1 or 0.25 bytes per voxel).
  Otherwise the CPU decodes the Swift encoder's subset into RGBA8 on demand.
  Editing rebuilds the atlas as RGBA8 without lossy recompression; returning
  to the original restores native ASTC where available. Size the cache for
  at least one decoded brick when editing. Paging log: `astc_block=0|4|8`.

### Queries

Use `set name command ...` to capture a result.

- `gethistogram1d channel [bins]` and `gethistogram2d channel [bins]`
  return Swift-compatible counts as JSON. Bins must divide 256 (default).
  The first query after an edit can scan the entire base level; counts
  are cached until the next edit. Color volumes have no scalar histograms.
- `set bin pipette channel x y` returns the 2D TF coordinate
  `[value,gradient]` at a volume hit or `none` on a miss. Coordinates
  are normalized from the top left, as for `pick`. Annotations are ignored.
  `set bin samplehistogram channel x y z` samples a normalized volume
  position directly. Append `value` or `gradient` to either query for a
  single component. Both use the edited level-zero voxel and its neighbors,
  returning histogram bin indices divided by 255, not raw scalar values.
  Channels start at zero. Direct RGB(A) data has no such coordinates.
- `gettransferfunction channel` / `settransferfunction channel base64`
  exchange RGBA bytes. For 2D use `gettransferfunction2d channel` and
  `settransferfunction2d channel json`.
- `getbackground` / `setbackgroundstate json` exchange the background
  document. `setbackground r g b a` selects a solid background.

### Swift file exchange

`loadsettings "preset"` and `savesettings "preset"` use the Swift settings
buttons' `.borgvrsettings` JSON format (v1). No dataset is required. Paths
follow `setdir`, and the extension is optional. Saving replaces the file.

```text
loadsettings "desktop"
setlodblending true
savesettings "server"
opendataset "head_32.data"
screenshot "head.png"
```

The renderer applies the supported fields together, leaving omitted fields
unchanged. Shared preferences include projection, background, bounding box,
sampling, jitter, alpha epsilon, LOD, subbrick skipping and ISO export
normalization. Vulkan uses the configured sampling factor statically. The
atlas budget applies on the next open (up to 4096 MiB). Budgets below the
Swift minimum of 128 MiB, render size, fixed brick LOD, diagnostic and
overlay visibility use Vulkan-only keys ignored by Swift.

Vulkan ignores unrelated app settings and credentials and never writes
them back. Use a separate output file to preserve the original app backup.
The optional second argument to `savesettings` may be `false`, never `true`.

Open the dataset before the following commands. Paths without an extension use
`.json`, `.tf1d`, `.marker` or `.measurement`, respectively.

- `savestate view.json` / `loadstate view.json` (also
  `savevisualizationstate` / `loadvisualizationstate`) exchange Swift
  `borgvr.visualization` v1 files. These include the base64 `BVRSTATE`
  camera, clipping, render mode, ISO and lighting, plus projection,
  background and per-channel TFs. The dataset UUID must match. A visionOS
  spatial pose survives a round trip; the server uses the screen pose.
  `setviewstate base64` applies just the embedded binary state.
- `savetf [channel] map.tf1d` / `loadtf [channel] map.tf1d` use Swift
  BTF1 v2 (legacy count-prefixed samples also load). Use `.tf2d` for
  editable 2D primitives (v1 or v2 with curves). Channel defaults to 0.
  Aliases: `savetffile` and `settffile`.
- `savemarkers points.marker` / `loadmarkers points.marker [replace]`
  exchange BVRMARKR v4 spheres, directional markers, strokes and mesh
  instances. Replace defaults to true. A dataset mismatch warns. Mesh
  geometry stays in the catalog: all referenced assets must be available
  when loading. A failed import leaves the existing objects unchanged.
- `savemeasurements lengths.measurement` / `loadmeasurements lengths.measurement [replace]`
  use Swift BVRMEASR v1, including measurement and point UUIDs. Use UUIDs in
  `setmeasurement` for stable IDs across applications. The server generates
  UUIDs for local shorthand IDs. Loading replaces by default; `false` appends
  and remaps collisions. A dataset mismatch warns. Physical quantities
  are recalculated using the active dataset's extent.

As in Swift, visualization files do not include markers, measurements
or volume edits.

### Differences from the interactive renderer

This is not a full Swift GSC interpreter. No rendering of interactive
tool widgets or progressive missing-brick preview.
The GPU rasterizes spheres, strokes, measurement hulls, edges and point
handles and the bounding box together with scene meshes. The box uses
twelve solid bars, unlit local XYZ colors and the same depth buffer as the
other geometry. Both renderers use a fixed 128x128 blue-noise screen-door
mask (R8) in screen space: 34.375% coverage for areas and 23.4375% for volume hulls. Front
and back faces share the mask. Only covered pixels write opaque color and
depth; the remaining pixels leave both untouched. Numeric labels are drawn
on top by the server, but are not part of Metal screenshots. Disable just
these labels with `showmeasurementlabels false` for direct comparisons.
Matching Metal pixel for pixel is not guaranteed.

To regenerate both masks (Metal's `BlueNoise128.raw` and Vulkan's
`BlueNoise128.inc`) from the same bytes, run from the repository root:

```sh
c++ -O3 -std=c++17 Tools/GenerateBlueNoise.cpp -o /tmp/generate-noise
/tmp/generate-noise
```

## Optional image analysis

The server does not contact a model by default. To send renderings to
an explicitly selected vision endpoint, run from BORGVRServerCPP:

```
python3 Renderer/analyze.py --binary build/borgvr_server --output /tmp/observations --endpoint https://your-host:8766/v1 --model MODEL --token-file /path/to/token ../c60_32.data
```

Use `--ca` for a private CA. Only loopback addresses can use plain HTTP.
The Python standard-library client uses one persistent process for all inputs.
It clears the session between datasets while retaining the Vulkan device,
then opens the file and executes `analysis.gsc` or `--script path`. The
one-shot `--gsc-agent <file>` protocol is also still available. Only the
question and current transparent PNG are submitted to chat completions.
The default script probes three axes, optionally with three additional
lit TF ramps per axis. The default `--max-calls` is 12 per dataset.
`prompt "question"` logs the description; `set reply prompt "question"`
returns it as a string. Replies are not executed. This is observation only,
not the interactive Swift agent. No dataset watcher runs in the server.

The adapter publishes complete runs as a new `UUID/run-id.jsonl` file with
question, description, model, model time and visualization state. Extract
the `visualization` object as JSON for `loadstate file.json` on that dataset.
It does not include edits or annotations. Treat descriptions as unverified.

## Renderer comparison

From the repository root, build a dedicated Metal test app and use new,
empty destination paths. The test target opens a window and runs GSC
automatically. Never use a normal production build for this test.

```
xcodebuild -project BorgVR.xcodeproj -scheme macOSApp -configuration Debug -destination 'platform=macOS' -derivedDataPath /tmp/bvr-reference CODE_SIGNING_ALLOWED=NO ENABLE_APP_SANDBOX=NO PRODUCT_BUNDLE_IDENTIFIER=de.uni-due.BorgVR.RenderReference 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) BORGVR_RENDER_TEST' build
python3 Tests/Server/renderer-parity.py prepare /tmp/bvr-data
python3 Tests/Server/renderer-parity.py metal /tmp/bvr-metal --fixtures /tmp/bvr-data --binary /tmp/bvr-reference/Build/Products/Debug/BorgVR.app/Contents/MacOS/BorgVR
python3 Tests/Server/renderer-parity.py vulkan /tmp/bvr-vk --fixtures /tmp/bvr-data --binary BORGVRServerCPP/build/borgvr_server
python3 Tests/Server/renderer-parity.py compare /tmp/bvr-vk --reference /tmp/bvr-metal
python3 Tests/Server/test-renderer-analysis.py BORGVRServerCPP/build/borgvr_server /tmp/bvr-data
```

The Vulkan step can run on Linux with the same fixtures; copy the PNGs
and measurement file back for comparison on the Mac. The three CSVs cover
37 images with blue-noise sampling, including both projections of the bounding
box. Per image require matching dimensions, nonempty foreground,
mask intersection over union >= 0.97 (alpha >= 128) and mean absolute
premultiplied sRGB channel error <= 5/255 over the mask union. Measurement
files must match byte for byte. The analysis test uses a loopback mock,
not a real inference service.


## Camera comparison

Run `Tests/Server/camera-comparison.gsc` from the repository root in the
Mac client and the server with the bundled head in their catalogs. Use
separate output directories, since both write the same PNG names.
For the Mac reference use fixed 2x oversampling, blue-noise jitter, screen-space
error 0.25, default lighting and a window that permits the requested pixel
sizes. Check the actual PNG dimensions before comparing. The script changes
the window and rendering settings. It logs the local Y angle (about 142.602
degrees) and captures six perspective/orthographic pairs including an
off-center view, a LOD transition, a transfer function and portrait framing.

## Diagnostics

Run `python3 ../Tests/Server/test-renderer-session.py build/borgvr_server ../head_32.data`
to check both the local shell and the Python binding, including image equality,
brick reuse, prompt callbacks and resets.

Enter `gsc Renderer/headless.gsc` in the running server (paths relative
to the working directory; quotes optional). The script runs an offscreen
compute shader twice and verifies every RGBA8 pixel and all atomic slots.

This initial GSC subset supports comments (#), quoted tokens, log, set,
unset, variable substitution ($name and ${name}), arithmetic (+ - * /,
space-separated operators), if/else/endif, repeat N [as index]/endrepeat
and break. Unsupported commands are rejected with line numbers.
Scripts are limited to 4 MiB and one million executed instructions.

- `vkdevice 1`: optionally select a Vulkan enumeration index before the
  first GPU operation. Indices need not match CUDA or persist across
  driver changes. By default prefer discrete GPUs and skip CPU devices.
- `vkinfo`: log device index, name and Vulkan version.
- `set name vkinfo device`: retrieve device name (also: index, version).
- `vktest`: dispatch and check the diagnostic shader.

The shader is embedded; no runtime shader compiler is needed. After
editing a shader regenerate the SPIR-V initializer from BORGVRServerCPP:

```
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/probe.comp -o Renderer/probe.spv.inc
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/preview.comp -o Renderer/preview.spv.inc
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/brush.comp -o Renderer/brush.spv.inc
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/upload.comp -o Renderer/upload.spv.inc
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/lz4.comp -o Renderer/lz4.spv.inc
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/subbrick.comp -o Renderer/subbrick.spv.inc
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/raycast.comp -o Renderer/raycast.spv.inc
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/mesh.vert -o Renderer/mesh.vert.spv.inc
glslc -O --target-env=vulkan1.1 -mfmt=c Renderer/mesh.frag -o Renderer/mesh.frag.spv.inc
```
