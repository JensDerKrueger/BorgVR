import Foundation

/// Semantics only. Authorization, wire schemas and handlers stay with their existing owners.
struct AssistantToolSpec: Sendable {
  enum Surface: Sendable { case application, menu, dataset, hostOnly, mcp, runtime, workflow }
  enum Binding: Sendable {
    case pixelFrame
    case choice(field: String, source: String)
    case unseenPreviews
  }
  enum Effect: String, Sendable {
    case read, select, create, update, delete, configure, wait, run, start, cancel, upsert, reset
    case replace, write, stop, replay, capture, temporary, infer, apply, propose
  }
  enum Output: String, Sendable {
    case entries, page, opening, state, ref, receipt, pending, status, job, file, histogram, curve
    case script, report, image, imageMap, positions, images, finding, assessment, candidates
  }
  enum Requirement: String, Sendable {
    case screen, images, transform, clipping, editor1D, editor2D, iso, modeSwitch, lighting
    case placement, drawing, objects, measurements, annotations, edits, reset

    func met(in f: VoiceAgentFeatures, vision: Bool, images: Bool) -> Bool {
      switch self {
      case .screen: !vision
      case .images: images
      case .transform: f.transform
      case .clipping: f.clipping
      case .editor1D: f.transfer1D
      case .editor2D: f.transfer2D
      case .iso: f.transferEditor && f.modes.contains(.iso)
      case .modeSwitch: f.modes.count > 1
      case .lighting: f.lightControls
      case .placement: f.placement
      case .drawing: f.drawing
      case .objects: f.objects
      case .measurements: f.measurements
      case .annotations: f.objects || f.measurements
      case .edits: f.volumeEditing
      case .reset: f.resets
      }
    }
  }

  let target: String
  let choice: String
  let surface: Surface
  let effects: Set<Effect>
  let output: Output
  let requirements: [Requirement]
  let binding: Binding?
  var summary: String { "\(target): \(choice)" }

  init(_ target: String, _ choice: String, _ surface: Surface, _ effects: Set<Effect>,
       _ output: Output, _ requirements: [Requirement] = [], binding: Binding? = nil) {
    self.target = target
    self.choice = choice
    self.surface = surface
    self.effects = effects
    self.output = output
    self.requirements = requirements
    self.binding = binding
  }

  // This is not an allow-list. A new or unclassified operation never grants access.
  static let registered: [String: Self] = [
    "search_datasets": .init("catalog", "Find datasets or inspect selected catalog entries",
      .application, [.read], .page),
    "open_dataset": .init("workspace.dataset", "Open a catalog dataset",
      .application, [.select], .opening),
    "get_application_state": .init("workspace", "Inspect current dataset and application state",
      .application, [.read], .state),
    "get_import_status": .init("job.import", "Inspect import or fusion progress",
      .application, [.read], .status),
    "cancel_import": .init("job.import", "Request cancellation of import or fusion",
      .application, [.cancel], .status),
    "get_command_history": .init("conversation", "Retrieve prior messages or confirmed operations",
      .application, [.read], .page),

    "import_volume": .init("catalog.volume", "Import a local volume into the catalog",
      .menu, [.start], .job),
    "fuse_volumes": .init("catalog.volume", "Register and combine two local volumes",
      .menu, [.start], .job),

    "close_dataset": .init("workspace.dataset", "Close the active dataset",
      .dataset, [.select], .state),
    "get_volume_edit_state": .init("dataset.edits", "Inspect versions, brush, rebuild and export status",
      .dataset, [.read], .state, [.edits]),
    "select_edit_state": .init("dataset.edits", "Activate an existing edit version or the original",
      .dataset, [.select], .state, [.edits]),
    "create_edit_state": .init("dataset.edits", "Create and select an empty or copied version",
      .dataset, [.create, .select], .ref, [.edits]),
    "rename_edit_state": .init("dataset.edits", "Rename an edit version",
      .dataset, [.update], .receipt, [.edits]),
    "delete_edit_state": .init("dataset.edits", "Delete a saved edit version",
      .dataset, [.delete], .receipt, [.edits]),
    "configure_volume_brush": .init("editor.brush", "Select channels for subsequent voxel edits",
      .dataset, [.configure], .state, [.edits]),
    "edit_volume": .init("dataset.editCopy", "Erase or restore voxels on the active copy",
      .dataset, [.update], .pending, [.edits]),
    "wait_volume_edits": .init("dataset.rebuild", "Wait for pending brick updates",
      .dataset, [.wait], .status, [.edits]),
    "export_edited_dataset": .init("file.volume", "Export a new volume including active edits",
      .dataset, [.start], .job, [.edits]),
    "cancel_volume_export": .init("job.export", "Request cancellation of a volume export",
      .dataset, [.cancel], .status, [.edits]),
    "set_render_mode": .init("view.mode", "Switch the active rendering method",
      .dataset, [.update], .receipt, [.modeSwitch]),
    "set_bounding_box": .init("view.bounds", "Show or hide dataset bounds",
      .dataset, [.update], .receipt),
    "set_screen_projection": .init("view.projection", "Change projection or field of view",
      .dataset, [.update], .receipt, [.screen]),
    "zoom_to_fit": .init("view.transform", "Center and fit the whole volume, preserving rotation",
      .dataset, [.update], .receipt, [.transform]),
    "set_transform": .init("view.transform", "Set absolute rotation, scale or translation",
      .dataset, [.update], .receipt, [.transform]),
    "rotate_view": .init("view.transform", "Rotate incrementally about an axis",
      .dataset, [.update], .receipt, [.transform]),
    "set_iso_value": .init("view.iso", "Set the isosurface threshold",
      .dataset, [.update], .receipt, [.iso]),
    "clip_relative": .init("view.clip", "Remove a fraction from the near or far side of the current view",
      .dataset, [.update], .receipt, [.images, .clipping], binding: .pixelFrame),
    "set_clipping": .init("view.clip", "Move dataset-axis clipping bounds",
      .dataset, [.update], .receipt, [.clipping]),
    "set_lighting": .init("view.light", "Adjust light direction and material illumination",
      .dataset, [.update], .receipt, [.lighting]),
    "set_annotation_visibility": .init("view.annotations", "Show or hide measurements and objects",
      .dataset, [.update], .receipt, [.annotations]),
    "list_objects": .init("dataset.objects", "List placed objects and markers",
      .dataset, [.read], .entries, [.objects]),
    "upsert_sphere_marker": .init("dataset.objects.sphere", "Create a sphere marker or update one by ID",
      .dataset, [.upsert], .ref, [.placement]),
    "upsert_stroke_marker": .init("dataset.objects.stroke", "Create or update a stroke",
      .dataset, [.upsert], .ref, [.drawing]),
    "remove_object": .init("dataset.objects", "Remove one object",
      .dataset, [.delete], .receipt, [.objects]),
    "list_measurements": .init("dataset.measurements", "List existing measurements",
      .dataset, [.read], .entries, [.measurements]),
    "upsert_measurement": .init("dataset.measurements", "Create or update a measurement",
      .dataset, [.upsert], .ref, [.measurements]),
    "remove_measurement": .init("dataset.measurements", "Remove one measurement",
      .dataset, [.delete], .receipt, [.measurements]),
    "clear_annotations": .init("dataset.annotations", "Remove annotations in the selected scope",
      .dataset, [.delete], .receipt, [.annotations]),
    "reset_state": .init("view.group", "Restore defaults for a selected state group",
      .dataset, [.reset], .receipt, [.reset]),
    "wait_until_rendered": .init("renderer.frame", "Wait for a rendered frame",
      .dataset, [.wait], .status),
    "get_histogram_1d": .init("dataset.histogram1D", "Read intensity distribution",
      .dataset, [.read], .histogram, [.editor1D]),
    "get_histogram_2d": .init("dataset.histogram2D", "Read joint intensity and gradient distribution",
      .dataset, [.read], .histogram, [.editor2D]),
    "get_transfer_function_2d": .init("view.tf2D", "Inspect 2D primitives",
      .dataset, [.read], .curve, [.editor2D]),
    "set_transfer_function_2d": .init("view.tf2D", "Replace 2D primitives",
      .dataset, [.replace], .receipt, [.editor2D]),
    "get_transfer_function_mixer": .init("view.tf1D.mixer", "Read editable intensity bands",
      .dataset, [.read], .curve, [.editor1D]),
    "set_transfer_function_mixer": .init("view.tf1D.mixer", "Mix colored pulse, smooth or Gaussian intensity bands",
      .dataset, [.replace], .receipt, [.editor1D]),
    "get_transfer_function": .init("view.tf1D", "Read the current 1D RGBA curve",
      .dataset, [.read], .curve, [.editor1D]),
    "set_transfer_function_component": .init("view.tf1D.component", "Replace one R, G, B or opacity curve using control points",
      .dataset, [.replace], .receipt, [.editor1D]),
    "get_background": .init("app.background", "Inspect the global screen background",
      .dataset, [.read], .state, [.screen]),
    "set_background": .init("app.background", "Change the global screen background",
      .dataset, [.configure], .receipt, [.screen]),
    "save_visualization_state": .init("file.view", "Save the current presentation",
      .dataset, [.write], .file),
    "load_visualization_state": .init("view.presentation", "Restore a presentation without switching datasets",
      .dataset, [.replace], .receipt),
    "capture_screenshot": .init("renderer.frame", "Capture the settled volume image and available pick data",
      .dataset, [.capture], .image, [.images]),
    "rotate_around_point": .init("view.transform", "Roll around a visible pixel without changing zoom",
      .dataset, [.update], .receipt, [.images, .transform], binding: .pixelFrame),
    "focus_at": .init("view.transform", "Center and zoom at an image point",
      .dataset, [.update], .receipt, [.images, .transform], binding: .pixelFrame),
    "pick_screenshot_positions": .init("renderer.frame", "Locate 3D points from image coordinates",
      .dataset, [.read], .positions, [.images], binding: .pixelFrame),

    "set_transfer_function": .init("view.tf1D", "Replace the full RGBA table",
      .hostOnly, [.replace], .receipt, [.editor1D]),

    "inspect.orientation": .init("renderer.pose", "Compare one pose across allowed lighting variants",
      .runtime, [.capture, .temporary], .images),
    "inspect.render": .init("attempt.image", "Recognize visible content or orientation",
      .runtime, [.infer], .finding),
    "inspect.goal": .init("attempt.evidence", "Assess the visual goal against current evidence",
      .runtime, [.infer], .assessment),
    "inspect.previews": .init("attempt.previews", "Attach unseen candidate images",
      .runtime, [.read], .images, binding: .unseenPreviews),
    "apply_preview": .init("view.presentation", "Apply the selected candidate and its mode",
      .runtime, [.apply], .receipt, binding: .choice(field: "id", source: "attempt.previews")),
    "apply_colored_preview": .init("view.tf1D", "Rebuild RGBA from candidate opacity and target color",
      .runtime, [.apply], .receipt, binding: .choice(field: "id", source: "attempt.tintable")),
    "apply_saved_transfer_function": .init("view.tf1D", "Restore a saved 1D curve and compatible mode",
      .runtime, [.apply], .receipt, binding: .choice(field: "subject", source: "dataset.recipes")),

    "list_datasets": .init("catalog", "List datasets",
      .mcp, [.read], .entries),
    "discard_volume_edits": .init("dataset.editCopy", "Discard volume edits",
      .mcp, [.delete], .receipt),
    "prepare_volume_edits": .init("dataset.rebuild", "Prioritize rebuilding and persisting edits",
      .mcp, [.run], .status),
    "set_brick_visualization": .init("view.bricks", "Control brick debug overlays",
      .mcp, [.configure], .receipt),
    "set_render_optimizations": .init("renderer.sampling", "Tune sampling and skipping",
      .mcp, [.configure], .receipt),
    "list_mesh_assets": .init("library.mesh", "List available meshes",
      .mcp, [.read], .entries),
    "upsert_mesh_instance": .init("dataset.objects.mesh", "Place or update a mesh instance",
      .mcp, [.upsert], .ref),
    "clear_objects": .init("dataset.objects", "Remove all objects",
      .mcp, [.delete], .receipt),
    "clear_measurements": .init("dataset.measurements", "Remove all measurements",
      .mcp, [.delete], .receipt),
    "export_isosurface": .init("file.mesh", "Write an isosurface mesh",
      .mcp, [.create], .file),
    "get_window_state": .init("window", "Read window geometry and display state",
      .mcp, [.read], .state),
    "resize_window": .init("window", "Resize the application window",
      .mcp, [.update], .receipt),
    "set_fullscreen": .init("window", "Enter or leave full screen",
      .mcp, [.update], .receipt),
    "load_transfer_function": .init("view.tf1D", "Load a 1D curve from disk",
      .mcp, [.replace], .receipt),
    "save_transfer_function": .init("file.tf1D", "Write a 1D curve to disk",
      .mcp, [.write], .file),
    "save_settings": .init("file.settings", "Export application settings",
      .mcp, [.write], .file),
    "start_command_recording": .init("app.recording", "Begin recording commands",
      .mcp, [.start], .status),
    "stop_command_recording": .init("app.recording", "Finish recording and return the script",
      .mcp, [.stop], .script),
    "replay_command_recording": .init("workspace", "Replay recorded operations",
      .mcp, [.replay], .report),
    "load_settings": .init("app.settings", "Load application settings",
      .mcp, [.replace], .receipt),
    "reset_settings": .init("app.settings", "Restore application defaults",
      .mcp, [.reset], .receipt),
    "capture_extended_screenshot": .init("renderer.frame", "Capture the settled image with its XYZ map",
      .mcp, [.capture], .imageMap),
  ]
}
