import SwiftUI
import RealityKit
import AudioToolbox

// MARK: - FilePickerDialog

extension NumberFormatter {
  static var positiveInt: NumberFormatter {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.minimum = 0
    formatter.maximumFractionDigits = 0
    return formatter
  }
}

/**
 A SwiftUI view that lists `.trafo` files in the app’s Documents directory for loading a transformation

 Presents a list of filenames; tapping one attempts to load it into the rendering parameters.
 */
struct TrafoFilePickerDialog: View {
  @EnvironmentObject private var session: VisionBorgVRSession
  /// The rendering parameters containing the transformation
  var sharedAppModel: SharedAppModel
  /// Binding controlling presentation.
  @Binding var isPresented: Bool
  /// URLs of available `.trafo` files.
  @State private var availableFiles: [URL] = []
  /// Error encountered during load.
  @State private var loadError: Error? = nil
  /// Whether to show load error alert.
  @State private var showLoadError = false

  var body: some View {
    NavigationView {
      List(availableFiles, id: \.self) { fileURL in
        Button(action: {
          do {
            try session.mutate(source: .userInterface, domain: .visualization) {
              try sharedAppModel.loadTransform(from: fileURL)
            }
            isPresented = false
          } catch {
            loadError     = error
            showLoadError = true
          }
        }) {
          Text(fileURL.lastPathComponent)
        }
      }
      .navigationTitle("trafo_picker_title")
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("trafo_picker_cancel_button") { isPresented = false }
        }
      }
    }
    .onAppear { refreshAvailableFiles() }
    .alert(
      "trafo_picker_load_failed_title",
      isPresented: $showLoadError,
      presenting: loadError
    ) { _ in
      Button("trafo_picker_ok_button", role: .cancel) { showLoadError = false }
    } message: { error in
      Text(error.localizedDescription)
    }
  }

  /**
   Scans the Documents directory for `.trafo` files and updates `availableFiles`.
   */
  func refreshAvailableFiles() {
    let fileManager = FileManager.default
    if let documentsURL = fileManager.urls(
      for: .documentDirectory,
      in: .userDomainMask
    ).first {
      availableFiles =
      (try? fileManager.contentsOfDirectory(
        at: documentsURL,
        includingPropertiesForKeys: nil
      )
        .filter { $0.pathExtension == "trafo" }) ?? []
    } else {
      availableFiles = []
    }
  }
}

struct ProfileView: View {
  @EnvironmentObject private var session: VisionBorgVRSession
  /// The shared application model containing performance data.
  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  @Environment(SharedAppModel.self) private var sharedAppModel
  @EnvironmentObject var storedAppModel: StoredAppModel
  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) private var dismissWindow

  /// Whether the Save As dialog is presented.
  @State private var showSaveDialog = false
  /// The filename entered in the Save As dialog (without extension).
  @State private var saveFilename = ""
  /// An error encountered during save operations.
  @State private var saveError: Error? = nil
  /// Whether to show an alert for a save error.
  @State private var showSaveError = false
  /// Whether the file picker sheet for loading transformations is presented.
  @State private var showLoadFilePicker = false

  @State private var preRotationCountdown: Int? = nil
  @State private var preRotationTimer: Timer?

  @State private var workingSetTask: Task<Void, Never>?

  @State private var startupCountdown: Int = 5
  @State private var measureCountdown: Int = 10
  @State private var reuseTask: Task<Void, Never>?
  @State private var reuseSeconds = 0
  @State private var measuringReuse = false
  @State private var reuseReport = ""
  @State private var qualityTask: Task<Void, Never>?
  @State private var qualityProgress = ""
  @State private var qualityReport = ""

  var body: some View {
    VStack(spacing: 20) {
      Text("profile_advanced_settings_title")
        .font(.title)
        .bold()
        .padding()

      GroupBox(label: Label("profile_group_additional_windows", systemImage: "macwindow")) {
        HStack {
          Button(action: openPerformanceGraphView) {
            Label("profile_button_performance_graph", systemImage: "waveform.path.ecg")
          }

          Button {
            if !runtimeAppModel.isViewOpen("MemoryUsageView") {
              openWindow(id: "MemoryUsageView")
            }
          } label: {
            Label("profile_button_memory_usage", systemImage: "memorychip")
          }

          Button(action: openLoggerView) {
            Label("profile_button_show_log", systemImage: "text.alignleft")
          }
        }
        .font(.headline)
        .lineLimit(1)
        .padding()
      }
      .padding()

      GroupBox(label: Label("profile_group_rendermodes", systemImage: "eye")) {
        VStack(alignment: .leading, spacing: 16) {
          Toggle(
            "profile_toggle_show_bricks",
            isOn: Binding(
              get: { sharedAppModel.brickVis },
              set: { try? session.perform(.setBrickVisualization(enabled: $0), source: .userInterface) }
            )
          )
          .padding()
          .fixedSize()

          VStack(spacing: 12) {
            Toggle(isOn: Binding(
              get: { sharedAppModel.brickVisResident },
              set: { try? session.perform(.setBrickVisualization(resident: $0), source: .userInterface) }
            )) {
              Label("Resident Bricks (Red)", systemImage: "square.fill")
                .foregroundStyle(.red)
            }
            Toggle(isOn: Binding(
              get: { sharedAppModel.brickVisEmpty },
              set: { try? session.perform(.setBrickVisualization(empty: $0), source: .userInterface) }
            )) {
              Label("Empty Bricks (Green)", systemImage: "square.fill")
                .foregroundStyle(.green)
            }
            Toggle(isOn: Binding(
              get: { sharedAppModel.brickVisMissing },
              set: { try? session.perform(.setBrickVisualization(missing: $0), source: .userInterface) }
            )) {
              Label("Missing Bricks (Blue)", systemImage: "square.fill")
                .foregroundStyle(.blue)
            }
          }
          .disabled(!sharedAppModel.brickVis)
          .padding(.horizontal)
          .padding(.bottom)
        }
      }
      .padding()

      GroupBox(label: Label("profile_group_countdown", systemImage: "clock")) {
        HStack {
          HStack {
            Text("profile_label_startup")
            TextField(
              "",
              value: $startupCountdown,
              formatter: NumberFormatter.positiveInt
            )
            .frame(width: 60)
            .textFieldStyle(.roundedBorder)
          }

          HStack {
            Text("profile_label_measurement")
            TextField(
              "",
              value: $measureCountdown,
              formatter: NumberFormatter.positiveInt
            )
            .frame(width: 60)
            .textFieldStyle(.roundedBorder)
          }
        }
      }
      .padding()

      GroupBox(label: Label("profile_group_performance_profiling", systemImage: "gauge")) {
        HStack {
          Toggle(
            "profile_toggle_log_performance",
            isOn: Binding(
              get: { runtimeAppModel.logPerformance },
              set: { runtimeAppModel.logPerformance = $0 }
            )
          )
          .padding()
          .fixedSize()

          Spacer()

          Button(action: captureRotation) {
            Text("profile_button_capture_rotation")
              .font(.headline)
              .padding()
          }
          .disabled(preRotationCountdown != nil || qualityTask != nil)

        }
        .padding()
        .onDisappear {
          preRotationTimer?.invalidate()
        }

        HStack {
          if reuseTask == nil {
            Button(action: measureReuse) {
              Label("profile_camera_stability", systemImage: "viewfinder")
            }
            .disabled(startupCountdown < 0 || measureCountdown < 1 || qualityTask != nil)
            if !reuseReport.isEmpty {
              ShareLink(item: reuseReport)
            }
          } else {
            Text(measuringReuse ? "profile_label_measurement" : "profile_label_startup")
            Text(verbatim: "\(reuseSeconds) s").monospacedDigit()
            Button("open_cancel_button") { reuseTask?.cancel() }
          }
        }
        .onDisappear { reuseTask?.cancel() }

        HStack {
          if qualityTask == nil {
            Button(action: measureRenderQuality) {
              Label("profile_render_quality", systemImage: "square.grid.3x3")
            }
            .disabled(startupCountdown < 0 || measureCountdown < 1 || reuseTask != nil ||
                      preRotationCountdown != nil || workingSetTask != nil)
            if !qualityReport.isEmpty { ShareLink(item: qualityReport) }
          } else {
            Text("profile_render_quality")
            Text(verbatim: qualityProgress).monospacedDigit()
            Button("open_cancel_button") { qualityTask?.cancel() }
          }
        }
        .onDisappear { qualityTask?.cancel() }
      }
      .padding()

      GroupBox(label: Label("profile_group_memory_profiling", systemImage: "memorychip")) {

        HStack {
          Button("profile_button_clear_atlas") {
            try? session.perform(.action(.purgeAtlas), source: .userInterface)
          }
          .buttonStyle(.borderedProminent)
          .disabled(qualityTask != nil)
          .padding()

          Button("profile_button_measure_working_set") {
            countDownWorkingSetSize()
          }
          .buttonStyle(.borderedProminent)
          .padding()
          .disabled(workingSetTask != nil || qualityTask != nil || startupCountdown < 0 || measureCountdown < 1)
        }
        .onDisappear {
          workingSetTask?.cancel()
        }
        Spacer()
      }
      .padding()
      .onAppear() {
        openLoggerView()
      }
    }

    GroupBox(label: Label("profile_group_transform", systemImage: "arrow.triangle.2.circlepath")) {

      HStack {
        Button("profile_button_save") {
          saveFilename = ""
          showSaveDialog = true
        }
        .buttonStyle(.borderedProminent)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .sheet(isPresented: $showSaveDialog) {
          SaveAsDialog(
            isPresented: $showSaveDialog,
            filename: $saveFilename
          ) { name in
            let url = FileManager.default
              .urls(for: .documentDirectory, in: .userDomainMask).first!
              .appendingPathComponent(name)
              .appendingPathExtension("trafo")
            do {
              try session.performFileAction(outputs: [url]) {
                try sharedAppModel.modelTransform.save(to: url)
              }
            } catch {
              saveError       = error
              showSaveError   = true
            }
          }
        }
        .alert(
          "profile_save_failed_title",
          isPresented: $showSaveError,
          presenting: saveError
        ) { _ in
          Button("profile_alert_ok_button", role: .cancel) {}
        } message: { error in
          Text(error.localizedDescription)
        }

        Button("profile_button_load") {
          showLoadFilePicker = true
        }
        .buttonStyle(.borderedProminent)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .sheet(isPresented: $showLoadFilePicker) {
          TrafoFilePickerDialog(
            sharedAppModel: sharedAppModel,
            isPresented: $showLoadFilePicker
          )
        }

      }
    }
    .padding()
  }

  private func openLoggerView() {
    if !self.runtimeAppModel.isViewOpen("LoggerView") {
      openWindow(id: "LoggerView")
    }
  }

  private func openPerformanceGraphView() {
    if !self.runtimeAppModel.isViewOpen("PerformanceGraphView") {
      openWindow(id: "PerformanceGraphView")
    }
  }

  private func countDownWorkingSetSize() {
    let phases = [startupCountdown, measureCountdown]
    workingSetTask = Task { @MainActor in
      defer { workingSetTask = nil }
      for duration in phases {
        for remaining in stride(from: duration, to: 0, by: -1) {
          do { try await Task.sleep(for: .seconds(1)) }
          catch { return }
          if remaining > 1 { AudioServicesPlaySystemSound(1104) }
        }
        guard !Task.isCancelled else { return }
        AudioServicesPlaySystemSound(1322)
        try? session.perform(.action(.purgeAtlas), source: .userInterface)
      }
    }
  }

  private func measureRenderQuality() {
    let delay = startupCountdown
    let duration = measureCountdown
    let probe = runtimeAppModel.renderQualityProbe
    qualityReport = ""
    qualityProgress = ""
    qualityTask = Task { @MainActor in
      defer {
        probe.withLock { $0.stop() }
        qualityTask = nil
      }
      do {
        for seconds in stride(from: delay, to: 0, by: -1) {
          qualityProgress = "\(seconds) s"
          try await Task.sleep(for: .seconds(1))
        }
        try Task.checkCancellation()
        AudioServicesPlaySystemSound(1322)
        probe.withLock { $0.begin(seconds: duration) }
        let timeout = ContinuousClock.now + .seconds((duration + 12) * VisionRenderQualityProbe.levels.count)
        while true {
          try await Task.sleep(for: .milliseconds(200))
          let (progress, result) = probe.withLock { ($0.progress, $0.report) }
          qualityProgress = progress
          if let result {
            qualityReport = "Vision Pro · \(duration) s/Q\n" + result
            runtimeAppModel.logger.info(qualityReport)
            AudioServicesPlaySystemSound(1322)
            return
          }
          if ContinuousClock.now >= timeout {
            runtimeAppModel.logger.error("Render quality: no response from renderer.")
            return
          }
        }
      } catch is CancellationError {
        return
      } catch {
        runtimeAppModel.logger.error(error.localizedDescription)
      }
    }
  }

  private func measureReuse() {
    let delay = startupCountdown
    let duration = measureCountdown
    let probe = runtimeAppModel.rayReuseMeasurement
    reuseTask = Task { @MainActor in
      defer {
        probe.withLock { $0 = nil }
        measuringReuse = false
        reuseTask = nil
      }
      do {
        for seconds in stride(from: delay, to: 0, by: -1) {
          reuseSeconds = seconds
          try await Task.sleep(for: .seconds(1))
        }
        try Task.checkCancellation()
        measuringReuse = true
        AudioServicesPlaySystemSound(1322)
        probe.withLock { $0 = .init() }
        for seconds in stride(from: duration, to: 0, by: -1) {
          reuseSeconds = seconds
          try await Task.sleep(for: .seconds(1))
        }
        let result = probe.withLock { value in
          defer { value = nil }
          return value
        }
        AudioServicesPlaySystemSound(1322)
        if let result {
          reuseReport = "Vision Pro · \(duration) s\n" + result.report
          runtimeAppModel.logger.info(reuseReport)
        }
      } catch is CancellationError {
        return
      } catch {
        runtimeAppModel.logger.error(error.localizedDescription)
      }
    }
  }

  private func captureRotation() {
    preRotationCountdown = startupCountdown
    preRotationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
      guard let current = preRotationCountdown else { return }

      if current > 1 {
        AudioServicesPlaySystemSound(1104)
        preRotationCountdown = current - 1
      } else {
        AudioServicesPlaySystemSound(1322)
        preRotationCountdown = nil
        preRotationTimer?.invalidate()
        DispatchQueue.main.async {
          try? session.perform(.action(.captureRotation), source: .userInterface)
        }
      }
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
