import BorgVRAssistant
import SwiftUI
import UIKit
import GameController

private let portNumberFormatter: NumberFormatter = {
  let formatter = NumberFormatter()
  formatter.numberStyle = .none
  formatter.usesGroupingSeparator = false
  formatter.minimum = 1
  formatter.maximum = 65535
  return formatter
}()

// MARK: - Server model for list

private enum ServerValidationStatus: Equatable {
  case unknown
  case validating
  case valid
  case invalid(String)
}

private struct ServerConfig: Identifiable, Equatable {
  var id: UUID = UUID()
  var address: String
  var port: String
  var password: String = ""
  var shareViaSharePlay = false
  var isEnabled = true
  var status: ServerValidationStatus = .unknown
}

private enum VisionSettingsPage: String, CaseIterable, Identifiable {
  case general
  case interface
  case rendering
  case performance
  case interaction
  case remoteDatasets
  case localServer
  case importSettings
  case sharePlay
  case mcp
  case voiceAgent

  var id: String { rawValue }

  var title: LocalizedStringKey {
    switch self {
      case .voiceAgent: LocalizedStringKey(voiceAgentText("AI Assistant"))
      case .general: "settings_tab_general"
      case .interface: "User Interface"
      case .rendering: "settings_tab_rendering"
      case .performance: "settings_tab_performance"
      case .interaction: "settings_tab_interaction"
      case .remoteDatasets: "settings_tab_remote"
      case .localServer: "settings_tab_local_server"
      case .importSettings: "settings_tab_import"
      case .sharePlay: "SharePlay"
      case .mcp: "MCP"
    }
  }

  var systemImage: String {
    switch self {
      case .voiceAgent: "mic"
      case .general: "gearshape"
      case .interface: "slider.horizontal.3"
      case .rendering: "paintpalette"
      case .performance: "gauge.with.dots.needle.50percent"
      case .interaction: "hand.draw"
      case .remoteDatasets: "network"
      case .localServer: "server.rack"
      case .importSettings: "square.and.arrow.down"
      case .sharePlay: "shareplay"
      case .mcp: "terminal"
    }
  }
}

struct SettingsView: View {
  @EnvironmentObject private var session: VisionBorgVRSession

  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  @EnvironmentObject var storedAppModel: StoredAppModel
  @EnvironmentObject private var updateChecker: AppStoreUpdateChecker
  @EnvironmentObject private var mcpController: BorgVRMCPServerController
  @EnvironmentObject private var voiceAgent: VoiceAgentController

  // Temporary state for input validation
  @State private var tempPixelError: String = ""
  @State private var pixelErrorMsg: String?
  @State private var spatialControllerRevision = 0

  @State private var tempTimeout: String = ""
  @State private var timeoutError: String?

  @State private var tempInitialBricks: String = ""
  @State private var bricksErrorMsg: String?

  @State private var tempHashSize: String = ""
  @State private var hashErrorMsg: String?

  @State private var tempMaxProbingAttempts: String = ""
  @State private var probingErrorMsg: String?

  @State private var tempAtlasSize: String = ""
  @State private var atlasErrorMsg: String?

  @State private var tempOversampling: String = ""
  @State private var oversamplingErrorMsg: String?

  @State private var tempBrickSize: String = ""
  @State private var brickSizeErrorMsg: String?

  @State private var tempBrickOverlap: String = ""
  @State private var brickOverlapErrorMsg: String?

  // List of servers for UI editing; persisted via StoredAppModel.servers
  @State private var servers: [ServerConfig] = []
  @State private var didLoadServersForEditing = false
  @State private var isValidatingServers = false
  @State private var showQuickMarkerInfo = false
  @State private var showClearOriginCacheConfirmation = false
  @State private var selectedSettingsPage: VisionSettingsPage = .general

  var body: some View {
    VStack(spacing: 20) {
      HStack {
        Text("settings_title_borgvr")
          .font(.largeTitle)
          .bold()
        Spacer()
        SettingsFileControls(store: { storedAppModel.settingsStore() },
          applySettings: { operation in try session.mutateSettings { try operation() } },
          exportSettings: { url, credentials, operation in
            try session.performAction(.saveSettings(path: url.path, includeCredentials: credentials), source: .userInterface) {
              try operation()
            }
          })
          .labelStyle(.iconOnly)
          .controlSize(.large)
      }

      HStack(spacing: 0) {
        settingsSidebar
        Divider()

        Group {
          if selectedSettingsPage == .general {
            Form {
              settingsIntroSection("settings_description_general")
              Section(header: Text("settings_section_general_behavior").bold()) {
                Toggle("settings_toggle_autoload_tf", isOn: session.settingsBinding($storedAppModel.autoloadTF))
                Toggle("settings_toggle_autoload_objects", isOn: session.settingsBinding($storedAppModel.autoloadObjects))
                Toggle(
                  "settings_toggle_autoload_measurements",
                  isOn: session.settingsBinding($storedAppModel.autoloadMeasurements)
                )
                Toggle(
                  "settings_toggle_autoload_render_state",
                  isOn: session.settingsBinding($storedAppModel.autoloadRenderState)
                )
                Toggle("settings_toggle_show_notifications", isOn: session.settingsBinding($storedAppModel.showNotifications))
                  .onChange(of: storedAppModel.showNotifications) { _, newValue in
                    if newValue {
                      Task {
                        await NotificationHelper.requestAuthorization(
                          storedAppModel: storedAppModel
                        )
                      }
                    }
                  }
                Toggle("settings_toggle_hide_built_in_datasets", isOn: session.settingsBinding($storedAppModel.hideBuiltInDatasets))
              }

              ShowAllExplanationDialogsButton(includesSectionHeader: true)

              Section(header: Text("Updates").bold()) {
                Toggle("Automatically check for updates", isOn: $updateChecker.checksEnabled)
                Text("BorgVR periodically checks the App Store for new versions and displays a notification when an update is available.")
                  .font(.footnote)
                  .foregroundStyle(.secondary)
              }
            }
          }

          if selectedSettingsPage == .interaction {
        Form {
          settingsIntroSection("settings_description_interaction")
          Section(header: Text("settings_hand_display").bold()) {
            Picker("settings_hand_display", selection: session.settingsBinding($storedAppModel.handDisplay)) {
              Text("settings_hand_mesh").tag(HandDisplayMode.mesh)
              Text(verbatim: "visionOS").tag(HandDisplayMode.system)
              Text("settings_hand_hidden").tag(HandDisplayMode.hidden)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
          }
          Section(header: Text("settings_section_markers").bold()) {
            Toggle(isOn: session.settingsBinding($storedAppModel.quickMarker)) {
              HStack(spacing: 8) {
                Text("settings_toggle_quick_marker")
                Button {
                  showQuickMarkerInfo = true
                } label: {
                  Image(systemName: "info.circle")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("settings_quick_marker_info_button"))
              }
            }
            .alert(
              "settings_quick_marker_info_title",
              isPresented: $showQuickMarkerInfo
            ) {
              Button("OK", role: .cancel) {}
            } message: {
              Text("settings_quick_marker_info_message")
            }

            VStack(alignment: .leading, spacing: 8) {
              HStack {
                Text("settings_quick_marker_double_pinch_window")
                Spacer()
                Text(
                  String(
                    format: NSLocalizedString(
                      "settings_quick_marker_seconds_format",
                      comment: "Quick Marker double pinch time window in seconds"
                    ),
                    storedAppModel.quickMarkerDoublePinchInterval
                  )
                )
                .foregroundStyle(.secondary)
              }
              Slider(
                value: session.settingsBinding($storedAppModel.quickMarkerDoublePinchInterval),
                in: 0.15...0.6,
                step: 0.05
              )
            }
            .disabled(!storedAppModel.quickMarker)

            ColorPicker(
              "settings_marker_default_color",
              selection: markerDefaultColorBinding,
              supportsOpacity: false
            )
          }

          Section(header: Text("settings_section_controller_shortcuts").bold()) {
            Picker("settings_stylus_start_function", selection: stylusStartFunctionBinding) {
              ForEach(SpatialStylusStartFunction.allCases) { function in
                Label(function.title, systemImage: function.systemImage)
                  .tag(function)
              }
            }
            Text("settings_stylus_start_function_description")
              .font(.footnote)
              .foregroundStyle(.secondary)

            Picker(
              "settings_left_controller_tool",
              selection: controllerToolBinding(for: .left)
            ) {
              ForEach(SpatialToolMode.allCases) { tool in
                Label(tool.title, systemImage: tool.systemImage)
                  .tag(tool)
              }
            }

            Picker(
              "settings_right_controller_tool",
              selection: controllerToolBinding(for: .right)
            ) {
              ForEach(SpatialToolMode.allCases) { tool in
                Label(tool.title, systemImage: tool.systemImage)
                  .tag(tool)
              }
            }
            Text("settings_controller_tools_description")
              .font(.footnote)
              .foregroundStyle(.secondary)

            Divider()

            Text("settings_controller_thumbsticks_description")
              .font(.footnote)
              .foregroundStyle(.secondary)

            controllerThumbstickPicker(
              "settings_left_controller_thumbstick_x",
              selection: session.settingsBinding($storedAppModel.leftControllerThumbstickXAction)
            )
            controllerThumbstickPicker(
              "settings_left_controller_thumbstick_y",
              selection: session.settingsBinding($storedAppModel.leftControllerThumbstickYAction)
            )
            controllerThumbstickPicker(
              "settings_right_controller_thumbstick_x",
              selection: session.settingsBinding($storedAppModel.rightControllerThumbstickXAction)
            )
            controllerThumbstickPicker(
              "settings_right_controller_thumbstick_y",
              selection: session.settingsBinding($storedAppModel.rightControllerThumbstickYAction)
            )

            Divider()

            Text("settings_controller_shortcuts_description")
              .font(.footnote)
              .foregroundStyle(.secondary)

            controllerShortcutPicker(
              button: .a,
              selection: session.settingsBinding($storedAppModel.controllerButtonAAction)
            )
            controllerShortcutPicker(
              button: .b,
              selection: session.settingsBinding($storedAppModel.controllerButtonBAction)
            )
            controllerShortcutPicker(
              button: .x,
              selection: session.settingsBinding($storedAppModel.controllerButtonXAction)
            )
            controllerShortcutPicker(
              button: .y,
              selection: session.settingsBinding($storedAppModel.controllerButtonYAction)
            )
          }
          .id(spatialControllerRevision)
          .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidConnect)) { _ in
            spatialControllerRevision += 1
          }
          .onReceive(NotificationCenter.default.publisher(for: .GCControllerDidDisconnect)) { _ in
            spatialControllerRevision += 1
          }

        }
          }

          if selectedSettingsPage == .rendering {
            Form {
              settingsIntroSection("settings_description_rendering")
              Section(header: Text("settings_section_rendering_interface").bold()) {
                Toggle("settings_toggle_disable_foveation", isOn: session.settingsBinding($storedAppModel.disableFoveation))
                VStack(alignment: .leading, spacing: 8) {
                  HStack {
                    Text("settings_render_quality")
                    Spacer()
                    Text(storedAppModel.renderQuality, format: .number.precision(.fractionLength(2)))
                      .monospacedDigit()
                  }
                  Slider(value: session.settingsBinding($storedAppModel.renderQuality), in: 0...1, step: 0.01) {
                    Text("settings_render_quality")
                  }
                }
                .disabled(storedAppModel.disableFoveation)
                Toggle("settings_peripheral_filter", isOn: session.settingsBinding($storedAppModel.peripheralFilter))
                  .disabled(storedAppModel.disableFoveation)
                Toggle("Show dataset bounding box", isOn: Binding(get: { storedAppModel.showDatasetBoundingBox },
                  set: { try? session.perform(.setBoundingBox($0), source: .userInterface) }))
              }

              Section(header: Text("settings_section_sampling").bold()) {
                VStack(alignment: .leading, spacing: 8) {
                  HStack {
                    Text("settings_label_foveation_sampling_strength")
                    Spacer()
                    Text(storedAppModel.foveationSamplingStrength,
                         format: .number.precision(.fractionLength(1)))
                      .monospacedDigit()
                  }
                  Slider(value: session.settingsBinding($storedAppModel.foveationSamplingStrength), in: 0...4, step: 0.1) {
                    Text("settings_label_foveation_sampling_strength")
                  }
                  Text("settings_description_foveation_sampling_strength")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .disabled(storedAppModel.disableFoveation)

                Picker(
                  "settings_picker_oversampling_mode",
                  selection: session.settingsBinding($storedAppModel.oversamplingMode)
                ) {
                  Text("settings_oversampling_mode_static")
                    .tag(OversamplingMode.staticMode.rawValue)
                  Text("settings_oversampling_mode_dynamic")
                    .tag(OversamplingMode.dynamicMode.rawValue)
                }
                .pickerStyle(.segmented)

                HStack {
                  Text(
                    NSLocalizedString(
                      storedAppModel.oversamplingMode == OversamplingMode.dynamicMode.rawValue
                        ? "settings_label_base_oversampling"
                        : "settings_label_oversampling",
                      comment: "Label for oversampling value depending on mode"
                    )
                  )
                  Spacer()
                  TextField(
                    "settings_placeholder_oversampling",
                    text: $tempOversampling,
                    onCommit: validateOversampling
                  )
                  .onChange(of: tempOversampling) { validateOversampling() }
                  .textFieldStyle(RoundedBorderTextFieldStyle())
                  .keyboardType(.decimalPad)
                  .frame(width: 100)
                  .onAppear { tempOversampling = String(storedAppModel.oversampling) }
                }
                if let error = oversamplingErrorMsg {
                  Text(error)
                    .foregroundColor(.red)
                    .font(.caption)
                }

                Toggle("settings_toggle_sample_jitter", isOn: session.settingsBinding($storedAppModel.sampleJitter))
                if storedAppModel.sampleJitter {
                  Toggle("Blue Noise", isOn: session.settingsBinding($storedAppModel.blueNoiseJitter))
                }
                Picker("JIT atlas compression (RGB/RGBA)", selection: session.settingsBinding($storedAppModel.atlasCompression)) {
                  Text("No compression").tag(0)
                  Text(verbatim: "ASTC 4x4").tag(4)
                  Text(verbatim: "ASTC 8x8").tag(8)
                }
                .help("Uses lossy compression when opening color volumes. Direct GPU Erase/Restore is disabled; edited bricks are rebuilt and uploaded.")
                Toggle("Subbrick skipping", isOn: Binding(get: { storedAppModel.subbrickSkipping },
                  set: { try? session.perform(.setRenderOptimizations(subbrickSkipping: $0), source: .userInterface) }))
                Toggle("Opacity-adaptive sampling", isOn: Binding(get: { storedAppModel.opacityAdaptiveSampling },
                  set: { try? session.perform(.setRenderOptimizations(opacityAdaptiveSampling: $0), source: .userInterface) }))
                Stepper(value: Binding(get: { storedAppModel.alphaEpsilon },
                  set: { try? session.perform(.setRenderOptimizations(alphaEpsilon: Float($0)), source: .userInterface) }), in: 0...1, step: 0.001) {
                  HStack {
                    Text("Alpha epsilon")
                    Spacer()
                    Text(storedAppModel.alphaEpsilon, format: .number.precision(.fractionLength(3)))
                      .monospacedDigit()
                  }
                }
                .help("Bricks with TF alpha below this threshold may be skipped. The transfer function stays unchanged. Zero disables the threshold.")

                if storedAppModel.oversamplingMode == OversamplingMode.dynamicMode.rawValue {
                  HStack {
                    Text("settings_label_drop_fps")
                    Spacer()
                    TextField(
                      "settings_label_drop_fps",
                      value: session.settingsBinding($storedAppModel.dropFPS),
                      formatter: NumberFormatter()
                    )
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .keyboardType(.numberPad)
                    .frame(width: 100)
                  }

                  HStack {
                    Text("settings_label_recovery_fps")
                    Spacer()
                    TextField(
                      "settings_label_recovery_fps",
                      value: session.settingsBinding($storedAppModel.recoveryFPS),
                      formatter: NumberFormatter()
                    )
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .keyboardType(.numberPad)
                    .frame(width: 100)
                  }

                  if storedAppModel.dropFPS >= storedAppModel.recoveryFPS
                      || storedAppModel.dropFPS <= 0
                      || storedAppModel.recoveryFPS <= 0
                  {
                    Text("settings_error_drop_recovery_fps")
                      .foregroundColor(.red)
                      .font(.caption)
                  }
                }
              }
            }
          }

          if selectedSettingsPage == .remoteDatasets {
        Form {
          settingsIntroSection("settings_description_remote_datasets")
          Section(header: Text("settings_section_remote_datasets").bold()) {

            // Header + Add / Validate buttons
            HStack {
              Text("settings_servers")
                .font(.headline)
              Spacer()
              Button {
                addServer()
              } label: {
                Label("settings_label_add_servers", systemImage: "plus")
              }
              .buttonStyle(.bordered)

              Button {
                Task {
                  await validateAllServers()
                }
              } label: {
                HStack {
                  if isValidatingServers {
                    ProgressView()
                  }
                  Text("settings_validate_servers")
                }
              }
              .buttonStyle(.borderedProminent)
            }

            // List of server rows (backed by local ServerConfig array)
            ForEach($servers) { $server in
              ServerRowView(server: $server) {
                deleteServer(id: server.id)
              }
            }
          }
          .onAppear {
            loadServersForEditingIfNeeded()
            Task {
              await validateAllServers()
            }
          }

          Section(header: Text("settings_section_remote_loading").bold()) {
            HStack {
              Text("settings_label_timeout")
              Spacer()
              TextField(
                "settings_placeholder_timeout",
                text: $tempTimeout,
                onCommit: validateTimeout
              )
              .onChange(of: tempTimeout) { validateTimeout() }
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
              .onAppear { tempTimeout = String(storedAppModel.timeout) }
            }
            if let error = timeoutError {
              Text(error)
                .foregroundColor(.red)
                .font(.caption)
            }
            Toggle(
              "settings_toggle_progressive_loading",
              isOn: session.settingsBinding($storedAppModel.progressiveLoading)
            )
            Text("Datasets provided through SharePlay ad-hoc connections are always loaded progressively, regardless of this setting.")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
            Toggle(
              "settings_toggle_store_local_copy",
              isOn: session.settingsBinding($storedAppModel.makeLocalCopy)
            )
            IncompleteDatasetCacheButton()
            DatasetMetadataCacheSetting(megabytes: session.settingsBinding($storedAppModel.metadataCacheMB))
          }

          Section(header: Text("Dataset origin cache").bold()) {
            Button(role: .destructive) {
              showClearOriginCacheConfirmation = true
            } label: {
              Label("Clear Dataset Origin Cache", systemImage: "trash")
            }
          }
        }
          }

          if selectedSettingsPage == .localServer {
        Form {
          settingsIntroSection("settings_description_local_server")
          Section(header: Text("settings_section_background_server").bold()) {
            Toggle("settings_toggle_enable_dataset_server", isOn: session.settingsBinding($storedAppModel.enableDatasetServer))
            if storedAppModel.enableDatasetServer {
              Toggle("settings_toggle_autostart_dataset_server", isOn: session.settingsBinding($storedAppModel.autoStartServer))
              HStack {
                Text("settings_label_dataset_server_port")
                Spacer()
                TextField(
                  String(BorgVRSharedDefaults.datasetServerPort),
                  value: session.settingsBinding($storedAppModel.serverPort),
                  formatter: portNumberFormatter
                )
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .keyboardType(.numberPad)
                .frame(width: 100)
              }
              SecureField("settings_label_dataset_server_password", text: session.settingsBinding($storedAppModel.serverPassword))
              if let error = storedAppModel.credentialStorageError { Text(error).foregroundStyle(.red) }
              Stepper(value: session.settingsBinding($storedAppModel.maxBricksPerGetRequest), in: 1...1000) {
                Text(String(format: NSLocalizedString("settings_label_max_bricks_per_request_format", comment: "Maximum bricks per request"), storedAppModel.maxBricksPerGetRequest))
              }
              Toggle("settings_toggle_enable_webgpu_server", isOn: session.settingsBinding($storedAppModel.enableWebServer))
              Toggle("settings_toggle_use_https", isOn: session.settingsBinding($storedAppModel.webServerUsesTLS))
              if !storedAppModel.webServerUsesTLS {
                Text("settings_note_http_localhost_only")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
              if storedAppModel.webServerUsesTLS {
                WebServerCertificateControls(
                  certificateData: session.settingsBinding($storedAppModel.webServerCertificateData)
                )
              }
              HStack {
                Text("settings_label_webgpu_server_port")
                Spacer()
                TextField(
                  String(BorgVRSharedDefaults.webServerPort),
                  value: session.settingsBinding($storedAppModel.webServerPort),
                  formatter: portNumberFormatter
                )
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .keyboardType(.numberPad)
                .frame(width: 100)
              }
            }
            Button("settings_button_reset_background_server") {
              storedAppModel.resetBackgroundServerDefaults()
            }
          }

          Section(header: Text("settings_section_ad_hoc_server").bold()) {
            HStack {
              Text("settings_label_shareplay_server_port")
              Spacer()
              TextField(
                "settings_placeholder_shareplay_server_port",
                value: session.settingsBinding($storedAppModel.sharePlayServerPort),
                formatter: portNumberFormatter
              )
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
            }
            HStack {
              Text("settings_label_ad_hoc_webgpu_server_port")
              Spacer()
              TextField(
                String(BorgVRSharedDefaults.sharePlayWebServerPort),
                value: session.settingsBinding($storedAppModel.sharePlayWebServerPort),
                formatter: portNumberFormatter
              )
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
            }
            Button("settings_button_reset_ad_hoc_server") {
              storedAppModel.resetAdHocServerDefaults()
            }
          }
        }
          }

          if selectedSettingsPage == .importSettings {
        Form {
          settingsIntroSection("settings_description_import")
          Section(header: Text("settings_section_import").bold()) {
            HStack {
              Text("settings_label_brick_size")
              Spacer()
              TextField(
                "settings_placeholder_brick_size",
                text: $tempBrickSize,
                onCommit: validateBrickSize
              )
              .onChange(of: tempBrickSize) { validateBrickSize() }
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
              .onAppear { tempBrickSize = String(storedAppModel.brickSize) }
            }
            if let error = brickSizeErrorMsg {
              Text(error)
                .foregroundColor(.red)
                .font(.caption)
            }

            HStack {
              Text("settings_label_overlap")
              Spacer()
              TextField(
                "settings_placeholder_overlap",
                text: $tempBrickOverlap,
                onCommit: validateBrickOverlap
              )
              .onChange(of: tempBrickOverlap) { validateBrickOverlap() }
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
              .onAppear {
                tempBrickOverlap = String(storedAppModel.brickOverlap)
              }
            }
            if let error = brickOverlapErrorMsg {
              Text(error)
                .foregroundColor(.red)
                .font(.caption)
            }

            Toggle(
              "settings_toggle_compression",
              isOn: session.settingsBinding($storedAppModel.enableCompression)
            )
            Toggle("Quantize imports to 8 bits per channel", isOn: session.settingsBinding($storedAppModel.quantizeImportsTo8Bit))
            Picker("Stored color compression (RGB/RGBA)", selection: session.settingsBinding($storedAppModel.importColorCompression)) {
              Text("No compression").tag(0)
              Text(verbatim: "ASTC 4x4").tag(4)
              Text(verbatim: "ASTC 8x8").tag(8)
            }
            Text("Maps each channel's value range to 0...255, permanently reducing intensity precision. Existing 8-bit data is unchanged.")
              .font(.caption)
              .foregroundStyle(.secondary)
              .fixedSize(horizontal: false, vertical: true)
            Picker("Fusion interpolation", selection: session.settingsBinding($storedAppModel.dicomResamplingFilter)) {
              Text("Trilinear").tag(BorgVRVolumeResamplingFilter.trilinear)
              Text("Nearest Neighbor").tag(BorgVRVolumeResamplingFilter.nearestNeighbor)
            }

            Picker("settings_picker_borders", selection: session.settingsBinding($storedAppModel.borderMode)) {
              Text("settings_border_zeroes").tag("zeroes")
              Text("settings_border_border").tag("border")
              Text("settings_border_repeat").tag("repeat")
            }
            .pickerStyle(.segmented)
          }

        }
          }

          if selectedSettingsPage == .voiceAgent {
            VoiceAgentSettingsView(agent: voiceAgent)
          }

          if selectedSettingsPage == .mcp {
        Form {
          settingsIntroSection(
            "Allow trusted AI agents and MCP clients to inspect and control the current BorgVR visualization. The MCP server is independent of the dataset and WebGPU servers."
          )
          Section(header: Text("Model Context Protocol").bold()) {
            MCPSettingsControls(
              enabled: session.settingsBinding($storedAppModel.enableMCPServer),
              port: session.settingsBinding($storedAppModel.mcpServerPort),
              allowRemoteConnections: session.settingsBinding($storedAppModel.mcpAllowRemoteConnections),
              accessToken: session.settingsBinding($storedAppModel.mcpAccessToken),
              certificateData: session.settingsBinding($storedAppModel.mcpServerCertificateData),
              statusText: mcpController.statusText
            )
            Button("Reset") {
              storedAppModel.resetMCPDefaults()
            }
          }
        }
          }

          if selectedSettingsPage == .sharePlay {
        Form {
          settingsIntroSection("Choose how you appear to other people during SharePlay collaboration. Your display name is shared only with participants in the current session.")
          Section(header: Text("Identity").bold()) {
            TextField("SharePlay display name", text: session.settingsBinding($storedAppModel.sharePlayDisplayName))
          }
          Section(header: Text("settings_section_markers").bold()) {
            Toggle(
              "settings_toggle_share_stylus_position",
              isOn: session.settingsBinding($storedAppModel.shareHandAndToolPositions)
            )
            Text("settings_share_stylus_position_description")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
          }

          if selectedSettingsPage == .interface {
            Form {
              settingsIntroSection("Choose which controls are visible. At least one rendering mode and one interaction mode must remain enabled. RGB/RGBA rendering is unaffected.")
              InterfaceVisibilitySettingsView(visibility: Binding(
                get: { storedAppModel.interfaceVisibility }, set: { storedAppModel.interfaceVisibility = $0 }))
              Section("Diagnostics") {
                Toggle("settings_toggle_show_profiling", isOn: session.settingsBinding($storedAppModel.showProfiling))
              }
              Button("Reset") {
                storedAppModel.interfaceVisibility = InterfaceVisibility()
                storedAppModel.showProfiling = false
              }
            }
          }

          if selectedSettingsPage == .performance {
        Form {
          settingsIntroSection("settings_description_performance")

          Section(header: Text("settings_section_advanced_options").bold()) {
            HStack {
              Text("settings_label_screen_space_pixel_error")
              Spacer()
              TextField(
                "settings_placeholder_pixel_error",
                text: $tempPixelError,
                onCommit: validatePixelError
              )
              .onChange(of: tempPixelError) { validatePixelError() }
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.decimalPad)
              .frame(width: 100)
              .onAppear {
                tempPixelError = String(storedAppModel.screenSpaceError)
              }
            }
            if let error = pixelErrorMsg {
              Text(error)
                .foregroundColor(.red)
                .font(.caption)
            }

            HStack {
              Text("settings_label_initial_bricks")
              Spacer()
              TextField(
                "settings_placeholder_initial_bricks",
                text: $tempInitialBricks,
                onCommit: validateInitialBricks
              )
              .onChange(of: tempInitialBricks) { validateInitialBricks() }
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
              .onAppear {
                tempInitialBricks = String(storedAppModel.initialBricks)
              }
            }
            if let error = bricksErrorMsg {
              Text(error)
                .foregroundColor(.red)
                .font(.caption)
            }

            HStack {
              Text("settings_label_hash_size")
              Spacer()
              TextField(
                "settings_placeholder_hash_size",
                text: $tempHashSize,
                onCommit: validateMinHashSize
              )
              .onChange(of: tempHashSize) { validateMinHashSize() }
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
              .onAppear {
                tempHashSize = String(storedAppModel.minHashTableSize)
              }
            }
            if let error = hashErrorMsg {
              Text(error)
                .foregroundColor(.red)
                .font(.caption)
            }

            HStack {
              Text("settings_label_max_probing_attempts")
              Spacer()
              TextField(
                "settings_placeholder_max_probing_attempts",
                text: $tempMaxProbingAttempts,
                onCommit: validateMaxProbingAttempts
              )
              .onChange(of: tempMaxProbingAttempts) { validateMaxProbingAttempts() }
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
              .onAppear {
                tempMaxProbingAttempts = String(storedAppModel.maxProbingAttempts)
              }
            }
            if let error = probingErrorMsg {
              Text(error)
                .foregroundColor(.red)
                .font(.caption)
            }

            HStack {
              Text("settings_label_atlas_size")
              Spacer()
              TextField(
                "settings_placeholder_atlas_size",
                text: $tempAtlasSize,
                onCommit: validateAtlasSize
              )
              .onChange(of: tempAtlasSize) { validateAtlasSize() }
              .textFieldStyle(RoundedBorderTextFieldStyle())
              .keyboardType(.numberPad)
              .frame(width: 100)
              .onAppear { tempAtlasSize = String(storedAppModel.atlasSizeMB) }
            }
            if let error = atlasErrorMsg {
              Text(error)
                .foregroundColor(.red)
                .font(.caption)
            }

            Toggle(
              "settings_toggle_request_low_res_lod",
              isOn: session.settingsBinding($storedAppModel.requestLowResLOD)
            )
            Toggle(
              "settings_toggle_stop_on_miss",
              isOn: session.settingsBinding($storedAppModel.stopOnMiss)
            )

          }
        }
          }
        }
      }

      Spacer()

      Button {
        runtimeAppModel.navigationState = .start
      } label: {
        Label("settings_button_back_to_main_menu", systemImage: "chevron.backward")
      }
      .background(RoundedRectangle(cornerRadius: 30).fill(Color.blue))
      .padding(.horizontal)
    }
    .padding()
    .onReceive(NotificationCenter.default.publisher(for: .borgVRSettingsImported)) { _ in
      tempTimeout = String(storedAppModel.timeout)
      tempPixelError = String(storedAppModel.screenSpaceError)
      tempInitialBricks = String(storedAppModel.initialBricks)
      tempHashSize = String(storedAppModel.minHashTableSize)
      tempMaxProbingAttempts = String(storedAppModel.maxProbingAttempts)
      tempAtlasSize = String(storedAppModel.atlasSizeMB)
      tempOversampling = String(storedAppModel.oversampling)
      tempBrickSize = String(storedAppModel.brickSize)
      tempBrickOverlap = String(storedAppModel.brickOverlap)
      didLoadServersForEditing = false
      loadServersForEditingIfNeeded()
    }
    .onDisappear {
      syncServersToStoredModel()

      validateTimeout()
      validatePixelError()
      validateInitialBricks()
      validateMinHashSize()
      validateAtlasSize()
      validateOversampling()
      validateBrickSize()
      validateBrickOverlap()
    }
    .confirmationDialog(
      "Clear Dataset Origin Cache?",
      isPresented: $showClearOriginCacheConfirmation,
      titleVisibility: .visible
    ) {
      Button("Clear", role: .destructive) {
        DatasetOriginCatalog.shared.clear()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("BorgVR will forget all previously discovered dataset sources.")
    }
  }

  private var settingsSidebar: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(VisionSettingsPage.allCases.filter { $0 != .voiceAgent || VoiceAgentController.isOffered }) { page in
          Button {
            selectedSettingsPage = page
          } label: {
            Label(page.title, systemImage: page.systemImage)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
              .frame(minHeight: 40)
          }
          .buttonStyle(VisionSelectionButtonStyle(isSelected: selectedSettingsPage == page))
        }
      }
      .padding(12)
    }
    .scrollBounceBehavior(.basedOnSize)
    .frame(width: 250)
    .frame(maxHeight: .infinity, alignment: .top)
  }

  private func controllerShortcutPicker(
    button: SpatialControllerFaceButton,
    selection: Binding<String>
  ) -> some View {
    let presentation = button.presentation()
    return Picker(selection: selection) {
      ForEach(SpatialControllerButtonAction.Category.allCases, id: \.self) { category in
        Section(category.title) {
          ForEach(SpatialControllerButtonAction.actions(in: category)) { action in
            Label(action.title, systemImage: action.systemImage)
              .tag(action.rawValue)
          }
        }
      }
    } label: {
      Label(presentation.name, systemImage: presentation.systemImage)
    }
  }

  private func controllerThumbstickPicker(
    _ title: LocalizedStringKey,
    selection: Binding<String>
  ) -> some View {
    Picker(title, selection: selection) {
      ForEach(SpatialControllerThumbstickAction.allCases) { action in
        Label(action.title, systemImage: action.systemImage)
          .tag(action.rawValue)
      }
    }
  }

  private func settingsIntroSection(_ key: LocalizedStringKey) -> some View {
    Section {
      Text(key)
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
  }

  private var stylusStartFunctionBinding: Binding<SpatialStylusStartFunction> {
    Binding(
      get: { storedAppModel.stylusStartFunction },
      set: { storedAppModel.stylusStartFunction = $0 }
    )
  }

  private func controllerToolBinding(
    for chirality: BorgSpatialInputChirality
  ) -> Binding<SpatialToolMode> {
    Binding(
      get: { storedAppModel.controllerTool(for: chirality) },
      set: { storedAppModel.setControllerTool($0, for: chirality) }
    )
  }

  private var markerDefaultColorBinding: Binding<Color> {
    Binding(
      get: {
        Color(
          red: storedAppModel.markerDefaultRed,
          green: storedAppModel.markerDefaultGreen,
          blue: storedAppModel.markerDefaultBlue
        )
      },
      set: { newColor in
        var red: CGFloat = 1
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 1
        UIColor(newColor).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        storedAppModel.markerDefaultRed = Double(red)
        storedAppModel.markerDefaultGreen = Double(green)
        storedAppModel.markerDefaultBlue = Double(blue)
      }
    )
  }

  // MARK: - Remote server helpers

  private func loadServersForEditingIfNeeded() {
    guard !didLoadServersForEditing else { return }
    didLoadServersForEditing = true

    if storedAppModel.servers.isEmpty {
      servers = [ServerConfig(address: "", port: "")]
    } else {
      servers = storedAppModel.servers.map {
        ServerConfig(
          id: $0.id,
          address: $0.address,
          port: String($0.port),
          password: $0.password,
          shareViaSharePlay: $0.shareViaSharePlay,
          isEnabled: $0.isEnabled
        )
      }
    }
  }

  private func addServer() {
    loadServersForEditingIfNeeded()
    servers.append(ServerConfig(address: "", port: ""))
  }

  private func deleteServer(id: UUID) {
    loadServersForEditingIfNeeded()
    if let index = servers.firstIndex(where: { $0.id == id }) {
      let server = servers[index]
      if let port = Int(server.port) {
        DatasetOriginCatalog.shared.setSharingAllowed(
          false,
          for: DatasetOrigin(address: server.address, port: port, password: server.password)
        )
      }
      servers.remove(at: index)
    }
  }

  /// Convert UI `ServerConfig` list into `[StoredServer]` and store it.
  private func syncServersToStoredModel() {
    guard didLoadServersForEditing else { return }
    let converted: [StoredServer] = servers.compactMap { cfg in
      let trimmedAddress = cfg.address.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmedAddress.isEmpty else { return nil }
      guard let portInt = Int(cfg.port) else { return nil }
      return StoredServer(
        id: cfg.id,
        address: trimmedAddress,
        port: portInt,
        password: cfg.password,
        shareViaSharePlay: cfg.shareViaSharePlay,
        isEnabled: cfg.isEnabled
      )
    }
    storedAppModel.servers = converted
    for server in converted {
      DatasetOriginCatalog.shared.setSharingAllowed(
        server.shareViaSharePlay,
        for: DatasetOrigin(address: server.address, port: server.port, password: server.password)
      )
    }
  }

  private func validateAllServers() async {
    if isValidatingServers { return }
    await MainActor.run { isValidatingServers = true }
    defer {
      Task { @MainActor in
        isValidatingServers = false
      }
    }

    for index in servers.indices {
      await validateServer(at: index)
    }

    // After validation, persist the current list to StoredAppModel
    await MainActor.run {
      syncServersToStoredModel()
    }
  }

  private func validateServer(at index: Int) async {
    guard servers.indices.contains(index) else { return }
    guard servers[index].isEnabled else {
      servers[index].status = .unknown
      return
    }

    await MainActor.run {
      servers[index].status = .validating
    }

    let server = await MainActor.run { servers[index] }

    // Basic validation of port
    guard let portValue = UInt16(server.port),
          (1...UInt16.max).contains(portValue) else {
      await MainActor.run {
        servers[index].status = .invalid(
          NSLocalizedString(
            "settings_error_port",
            comment: "Invalid port error message"
          )
        )
      }
      return
    }

    // Basic hostname check
    let trimmedAddress = server.address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedAddress.isEmpty else {
      await MainActor.run {
        servers[index].status = .invalid(NSLocalizedString(
          "settings_error_address_must_not_be_empty",
          comment: "Address must not be empty"
        ))
      }
      return
    }

    let ok: Bool
    do {
      ok = try await validateConnection(
        address: trimmedAddress,
        port: portValue,
        password: server.password,
        shareViaSharePlay: server.shareViaSharePlay
      )
    } catch {
      await MainActor.run {
        servers[index].status = .invalid(error.localizedDescription)
      }
      return
    }

    await MainActor.run {
      servers[index].status = ok ? .valid : .invalid(
        NSLocalizedString(
          "settings_error_connection_failed",
          comment: "Connection failed"
        )
      )
    }
  }

  private func validateConnection(
    address: String,
    port: UInt16,
    password: String,
    shareViaSharePlay: Bool
  ) async throws -> Bool {
    if port == 0 || address.isEmpty {
      return false
    }
    do {
      let manager = BORGVRRemoteDataManager(
        host: address,
        port: port,
        authSecret: password,
        logger: nil
      )
      try manager.connect(timeout: storedAppModel.timeout)
      let datasets = try manager.requestDatasetList()
      DatasetOriginCatalog.shared.recordServerSnapshot(
        origin: DatasetOrigin(address: address, port: Int(port), password: password),
        datasetIDs: datasets.map(\.id),
        allowsSharing: shareViaSharePlay
      )
      return true
    } catch {
      return false
    }
  }

  // MARK: - Other validation functions (unchanged)

  private func validateTimeout() {
    if let value = Double(tempTimeout), value > 0 {
      storedAppModel.timeout = Double(value)
      timeoutError = nil
    } else {
      timeoutError = NSLocalizedString(
        "settings_error_timeout",
        comment: "Invalid timeout error message"
      )
    }
  }

  private func validatePixelError() {
    tempPixelError = tempPixelError.replacingOccurrences(of: ",", with: ".")
    if let value = Double(tempPixelError), value > 0 {
      storedAppModel.screenSpaceError = value
      pixelErrorMsg = nil
    } else {
      pixelErrorMsg = NSLocalizedString(
        "settings_error_pixel_error",
        comment: "Invalid pixel error message"
      )
    }
  }

  private func validateInitialBricks() {
    if let value = Int(tempInitialBricks), value >= 0 {
      storedAppModel.initialBricks = value
      bricksErrorMsg = nil
    } else {
      bricksErrorMsg = NSLocalizedString(
        "settings_error_initial_bricks",
        comment: "Invalid initial bricks error message"
      )
    }
  }

  private func validateMinHashSize() {
    if let value = Int(tempHashSize), value >= 1 {
      storedAppModel.minHashTableSize = value
      hashErrorMsg = nil
    } else {
      hashErrorMsg = NSLocalizedString(
        "settings_error_hash_size",
        comment: "Invalid hash size error message"
      )
    }
  }

  private func validateMaxProbingAttempts() {
    if let value = Int(tempMaxProbingAttempts), value >= 1 {
      storedAppModel.maxProbingAttempts = value
      probingErrorMsg = nil
    } else {
      probingErrorMsg = NSLocalizedString(
        "settings_error_max_probing_attempts",
        comment: "Invalid max probing attempts error message"
      )
    }
  }

  private func validateAtlasSize() {
    if let value = Int(tempAtlasSize), value >= 1 {
      storedAppModel.atlasSizeMB = value
      atlasErrorMsg = nil
    } else {
      atlasErrorMsg = NSLocalizedString(
        "settings_error_atlas_size",
        comment: "Invalid atlas size error message"
      )
    }
  }

  private func validateOversampling() {
    tempOversampling = tempOversampling.replacingOccurrences(of: ",", with: ".")
    if let value = Double(tempOversampling), value > 0 {
      storedAppModel.oversampling = value
      oversamplingErrorMsg = nil
    } else {
      oversamplingErrorMsg = NSLocalizedString(
        "settings_error_oversampling",
        comment: "Invalid oversampling error message"
      )
    }
  }

  private func validateBrickSize() {
    if let size = Int(tempBrickSize),
       size >= 1 + storedAppModel.brickOverlap * 2 {
      storedAppModel.brickSize = size
      brickSizeErrorMsg = nil
    } else {
      brickSizeErrorMsg = NSLocalizedString(
        "settings_error_brick_size",
        comment: "Invalid brick size error message"
      )
    }
  }

  private func validateBrickOverlap() {
    if let overlap = Int(tempBrickOverlap),
       overlap >= 1,
       storedAppModel.brickSize - overlap * 2 >= 1 {
      storedAppModel.brickOverlap = overlap
      brickOverlapErrorMsg = nil
    } else {
      brickOverlapErrorMsg = NSLocalizedString(
        "settings_error_brick_overlap",
        comment: "Invalid brick overlap error message"
      )
    }
  }
}

// MARK: - Server row view

private struct ServerRowView: View {
  @Binding var server: ServerConfig
  var onDelete: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text("settings_label_hostname")
        Spacer()
        TextField(
          "settings_placeholder_hostname",
          text: $server.address
        )
        .textFieldStyle(RoundedBorderTextFieldStyle())
        .autocapitalization(.none)
        .disableAutocorrection(true)
        .frame(width: 200)

        Text("settings_label_port_number")
        TextField(
          "settings_placeholder_port",
          text: $server.port
        )
        .textFieldStyle(RoundedBorderTextFieldStyle())
        .keyboardType(.numberPad)
        .frame(width: 80)

        SecureField("settings_label_dataset_server_password", text: $server.password)
          .textFieldStyle(RoundedBorderTextFieldStyle())
          .frame(width: 180)

        if server.isEnabled { statusIndicator }

        Button(role: .destructive, action: onDelete) {
          Image(systemName: "trash")
        }
      }

      if server.isEnabled, case let .invalid(error) = server.status {
        Text(error)
          .foregroundColor(.red)
          .font(.caption)
      }

      Toggle("Server enabled", isOn: $server.isEnabled)
        .onChange(of: server.isEnabled) { server.status = .unknown }
      Toggle("Share source via SharePlay", isOn: $server.shareViaSharePlay)
      Text("When enabled, the server address, port, and password may be sent to SharePlay participants so they can load shared datasets directly.")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  @ViewBuilder
  private var statusIndicator: some View {
    switch server.status {
      case .unknown:
        EmptyView()
      case .validating:
        ProgressView()
          .frame(width: 18, height: 18)
      case .valid:
        Circle()
          .fill(Color.green)
          .frame(width: 12, height: 12)
      case .invalid:
        Circle()
          .fill(Color.red)
          .frame(width: 12, height: 12)
    }
  }
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of
 Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of
 this software and associated documentation files (the "Software"), to deal in
 the Software without restriction, including without limitation the rights to
 use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
 the Software, and to permit persons to whom the Software is furnished to do so,
 subject to the following conditions:

 The above copyright notice and this permission notice shall be included in all
 copies or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
 FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
 COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
 IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
 WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
