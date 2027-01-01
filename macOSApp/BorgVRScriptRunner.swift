import AppKit
import Foundation
import Metal
import SwiftUI
import simd

@MainActor
final class BorgVRScriptRunner: ObservableObject {
  private enum ScriptInputKind: Equatable {
    case text
    case file
    case directory
    case outputDirectory(URL)
  }

  private struct ScriptInputRequest: Equatable {
    let id = UUID()
    let kind: ScriptInputKind
    let prompt: String
  }

  private enum ScriptImportKind: Equatable {
    case file
    case dicomDirectory
  }

  private struct ScriptImportRequest: Equatable {
    let id: UUID
    let kind: ScriptImportKind
    let source: String
    let destination: String
    let datasetDescription: String

    static func == (lhs: ScriptImportRequest, rhs: ScriptImportRequest) -> Bool {
      lhs.kind == rhs.kind &&
      lhs.source == rhs.source &&
      lhs.destination == rhs.destination &&
      lhs.datasetDescription == rhs.datasetDescription
    }
  }

  private struct ScriptExportRequest: Equatable {
    let id: UUID
    let source: String
    let destination: String
    let level: Int

    static func == (lhs: ScriptExportRequest, rhs: ScriptExportRequest) -> Bool {
      lhs.source == rhs.source &&
      lhs.destination == rhs.destination &&
      lhs.level == rhs.level
    }
  }

  private struct ScriptIsoSurfaceExportRequest: Equatable {
    let id: UUID
    let destination: String
    let normalizedIsoValue: Float

    static func == (lhs: ScriptIsoSurfaceExportRequest, rhs: ScriptIsoSurfaceExportRequest) -> Bool {
      lhs.destination == rhs.destination &&
      lhs.normalizedIsoValue == rhs.normalizedIsoValue
    }
  }

  private enum VolumeEditOperation: Equatable {
    case select(UUID?)
    case create(String, Bool)
    case apply(BorgVRVolumeBrushMode, [BorgVRVolumeBrushSample])
    case discard
    case wait(Double)
    case prepare
    case export(String, String?, String?)
  }

  @Published private(set) var isRunning = false
  /// Final interpreter code, or nil while running or after an explicit stop.
  private(set) var lastScriptResult: CommandResultCode?
  @Published private(set) var statusText = String(localized: "No script active")
  @Published private(set) var scriptURL: URL?
  @Published private(set) var scriptLogText = ""
  @Published private(set) var scriptProgressText = ""
  @Published private(set) var scriptProgressValue: Double?
  @Published private(set) var scriptLogWindowRequest = 0

  private let interpreter = CommandInterpreter()
  private let tests = ScriptTestCommands()
  private let imaging = GSCImaging<RenderPreviewImage>()
  private var executionTask: Task<Void, Never>?
  private var commandsRegistered = false

  private weak var appModel: AppModel?
  private weak var renderingParameters: RenderingParameters?
  private weak var session: ScreenBorgVRSession?
  private weak var appSettings: AppSettings?
  private weak var storedAppModel: StoredAppModel?
  private weak var sharePlay: SharePlayCoordinator?
  private weak var docking: DockingController?
  private var commandService: BorgVRScreenCommandService?

  private var outputSubdirectory = ""
  private let selectOutputDirectory: ((URL, String, @escaping (URL?) -> Void) -> Void)?
  private var outputDirectoryAccessURLs: [URL] = []
  private var logFileURL: URL?
  private var logFileAccessURL: URL?

  private var pendingScreenshotKey: String?
  private var pendingScreenshotResult: CommandResultCode?
  private var windowCommandTask: Task<Void, Never>?
  private var pendingWindowCommandKey: String?
  private var pendingWindowCommandResult: CommandResultCode?
  private var pendingWaitFrameTarget: UInt64?
  private var pendingWaitLoadedStartReadback: UInt64?
  private var pendingWaitLoadedRequiredEmptyReadbacks: UInt64 = 3
  private var pendingWaitLoadedFrameTarget: UInt64?
  private var pendingWaitLoadedDatasetKey: String?
  private var pendingScriptInput: ScriptInputRequest?
  private var pendingScriptInputValue: String?
  private var scriptInputURLs: [String: URL] = [:]
  private var pendingScriptImport: ScriptImportRequest?
  private var pendingScriptImportResult: CommandResultCode?
  private var scriptImportCancellationToken: BorgVRVolumeConversionCancellationToken?
  private var pendingScriptExport: ScriptExportRequest?
  private var pendingScriptExportResult: CommandResultCode?
  private var pendingIsoSurfaceExport: ScriptIsoSurfaceExportRequest?
  private var pendingIsoSurfaceExportResult: CommandResultCode?
  private var isoSurfaceExportTask: Task<Void, Never>?
  private var volumeEditTask: Task<Void, Never>?
  private var pendingVolumeEdit: (id: UUID, operation: VolumeEditOperation)?
  private var pendingVolumeEditResult: CommandResultCode?
  private var importBrickSizeOverride: Int?
  private var importOverlapOverride: Int?
  private var importBorderModeOverride: ExtensionStrategy?
  private var initialRenderDisplaySyncEnabled: Bool?

  init(selectOutputDirectory: ((URL, String, @escaping (URL?) -> Void) -> Void)? = nil) {
    self.selectOutputDirectory = selectOutputDirectory
  }

  deinit {
    executionTask?.cancel()
    windowCommandTask?.cancel()
    isoSurfaceExportTask?.cancel()
    volumeEditTask?.cancel()
    storedAppModel?.stopAccessingDataDirectory(logFileAccessURL)
    for url in outputDirectoryAccessURLs { url.stopAccessingSecurityScopedResource() }
  }

  func configure(
    appModel: AppModel,
    renderingParameters: RenderingParameters,
    session: ScreenBorgVRSession,
    appSettings: AppSettings,
    storedAppModel: StoredAppModel,
    sharePlay: SharePlayCoordinator,
    docking: DockingController,
    commandService: BorgVRScreenCommandService,
    automation: (any ScriptAutomation)? = nil
  ) {
    self.appModel = appModel
    self.renderingParameters = renderingParameters
    self.session = session
    self.appSettings = appSettings
    self.storedAppModel = storedAppModel
    self.sharePlay = sharePlay
    self.docking = docking
    self.commandService = commandService

    if !commandsRegistered {
      tests.automation = automation
      tests.register(in: interpreter, state: { [weak self] in
        guard let service = self?.commandService else { throw BorgVRMCPCommandError.noDataset }
        return try JSONEncoder().encode(service.applicationState())
      }, output: { [weak self] name, ext in
        self?.scriptFileURL(filename: name, defaultExtension: ext)
      }, log: { [weak self] message in _ = self?.logInfo(message) })
      registerCommands()
      commandsRegistered = true
    }
  }

  func showOpenPanelAndRun() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.plainText]
    panel.allowsMultipleSelection = true
    panel.canChooseDirectories = false
    panel.canChooseFiles = true
    panel.title = String(localized: "Run Script")
    panel.message = String(localized: "Choose a BorgVR gsc script.")

    if panel.runModal() == .OK {
      runScripts(panel.urls)
    }
  }

  func runDroppedScript(_ urls: [URL]) -> Bool {
    let scripts = urls.filter {
      $0.isFileURL && !$0.hasDirectoryPath && $0.pathExtension.caseInsensitiveCompare("gsc") == .orderedSame
    }
    guard !scripts.isEmpty else { return false }
    runScripts(scripts)
    return true
  }

  func runScript(at url: URL) {
    runScripts([url])
  }

  private func runScripts(_ urls: [URL]) {
    guard !urls.isEmpty else { return }
    stopScript()
    lastScriptResult = nil
    scriptLogText = ""
    scriptLogWindowRequest &+= 1
    isRunning = true
    let runID = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-") + "-" + UUID().uuidString.prefix(8)
    executionTask = Task { [weak self] in
      guard let self, !Task.isCancelled else { return }
      var firstError: CommandResultCode?
      for (index, url) in urls.enumerated() {
        guard !Task.isCancelled else { return }
        if urls.count > 1 { logInfo("Batch \(runID): \(index + 1)/\(urls.count)") }
        let result = await runOne(url, runID: runID)
        guard !Task.isCancelled else { return }
        if result != .finished && firstError == nil { firstError = result }
        resetScriptResources()
      }
      if urls.count > 1 { logInfo("Batch \(runID): \(firstError == nil ? "passed" : "failed")") }
      lastScriptResult = firstError ?? .finished
      isRunning = false
      statusText = firstError == nil ? String(localized: "No script active") : String(localized: "Script error")
      executionTask = nil
    }
  }

  private func runOne(_ url: URL, runID: String) async -> CommandResultCode {
    interpreter.clearVariables()
    scriptURL = url
    scriptProgressText = ""
    scriptProgressValue = nil
    outputSubdirectory = ""
    scriptInputURLs.removeAll()
    importBrickSizeOverride = nil
    importOverlapOverride = nil
    importBorderModeOverride = nil
    logFileURL = nil
    storedAppModel?.stopAccessingDataDirectory(logFileAccessURL)
    logFileAccessURL = nil

    let hasSecurityScope = url.startAccessingSecurityScopedResource()
    let result = interpreter.loadFromFile(url.path)
    if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
    guard result == .success else {
      logError("Script could not be loaded: \(result)")
      return result
    }

    interpreter.setVariable("runID", runID)
    initialRenderDisplaySyncEnabled = appModel?.renderDisplaySyncEnabled
    tests.begin()
    statusText = String(format: String(localized: "Script running: %@"), url.lastPathComponent)
    logInfo("Script started: \(url.lastPathComponent)")

    return await runLoop()
  }

  func stopScript() {
    executionTask?.cancel()
    executionTask = nil
    if isRunning { logInfo("Script stopped") }
    resetScriptResources()
    isRunning = false
    statusText = String(localized: "No script active")
  }

  private func resetScriptResources() {
    tests.stop()
    imaging.clear()
    windowCommandTask?.cancel()
    windowCommandTask = nil
    pendingWindowCommandKey = nil
    pendingWindowCommandResult = nil
    volumeEditTask?.cancel()
    volumeEditTask = nil
    pendingVolumeEdit = nil
    pendingVolumeEditResult = nil
    scriptImportCancellationToken?.cancel()
    scriptImportCancellationToken = nil
    isoSurfaceExportTask?.cancel()
    isoSurfaceExportTask = nil
    pendingScreenshotKey = nil
    pendingScreenshotResult = nil
    pendingWaitFrameTarget = nil
    pendingWaitLoadedStartReadback = nil
    pendingWaitLoadedFrameTarget = nil
    pendingWaitLoadedDatasetKey = nil
    pendingScriptInput = nil
    pendingScriptInputValue = nil
    scriptInputURLs.removeAll()
    pendingScriptImport = nil
    pendingScriptImportResult = nil
    pendingScriptExport = nil
    pendingScriptExportResult = nil
    pendingIsoSurfaceExport = nil
    pendingIsoSurfaceExportResult = nil
    scriptProgressText = ""
    scriptProgressValue = nil
    releaseOutputDirectoryAccess()
    restoreRenderDisplaySync()
  }

  private func runLoop() async -> CommandResultCode {
    while !Task.isCancelled, isRunning {
      let result: CommandResultCode
      do {
        result = try await interpreter.runAsyncBatch()
      } catch {
        guard !Task.isCancelled else { return .callbackError }
        logError(error.localizedDescription)
        result = .callbackError
      }
      guard !Task.isCancelled else { return .callbackError }
      switch result {
        case .success, .triggerLoop:
          await Task.yield()
        case .waitingNoop:
          try? await Task.sleep(nanoseconds: 16_000_000)
        case .finished:
          let passed: Bool
          do { passed = try await tests.finish() }
          catch {
            if !Task.isCancelled { logError(error.localizedDescription) }
            return .callbackError
          }
          guard !Task.isCancelled else { return .callbackError }
          if passed { logInfo("Script finished") }
          else { logError("Script finished with failed expectations") }
          return passed ? result : .callbackError
        default:
          let lineText = interpreter.lastErrorLine.map { " in Zeile \($0)" } ?? ""
          logError("Script error\(lineText): \(result)")
          return result
      }
    }
    return .callbackError
  }

  private func registerCommands() {
    let captureFrame = { [weak self] (size: Int, previous: RenderPreviewImage?, includeAlpha: Bool) async throws -> RenderPreviewImage in
      guard let service = self?.commandService, let model = self?.appModel, model.rendererHasActiveDataset
      else { throw BorgVRMCPCommandError.noDataset }
      try await service.waitUntilRendered(after: model.completedRenderFrameCount, timeout: 5)
      if includeAlpha, let frame = try await service.captureRenderPreview(maxWidth: size, previous: previous?.frame) {
        return .raw(frame)
      }
      let screenshot = try await service.captureScreenshot(includeAlpha: includeAlpha, maxWidth: size)
      guard let image = RenderPreviewImage.decodePNG(screenshot.pngData) else { throw RenderPreviewCapture.Failure.encoding }
      return image
    }
    imaging.register(in: interpreter, smoothstep: { [weak self] channel, ramp, palette in
      guard let session = self?.session, let service = self?.commandService else { throw BorgVRMCPCommandError.noDataset }
      let count = try service.transferFunction(channel: channel).samples.count
      let samples = ramp.samples(count: count, rainbow: palette == "rainbow")
      try session.perform(.setTransferFunction(.init(channel: channel, samples: samples)), source: .gsc)
    }, capture: { size, previous in
      try await captureFrame(size, previous, true)
    }, captureWithBackground: { size in
      try await captureFrame(size, nil, false)
    }, difference: { before, after in
      try await before.compare(to: after, color: true, useGPU: true, verify: false).fraction
    }, progress: { [weak self] current, total in
      self?.scriptProgressValue = Double(current) / Double(total)
      self?.scriptProgressText = "\(current) / \(total)"
    })
    register("savecapture", [.string, .string]) { [weak self] args in
      guard let self, let image = self.imaging.frame(args.string(0)) else { return .invalidArguments }
      do {
        try image.png().write(to: self.screenshotURL(filename: args.string(1), extension: "png"), options: .atomic)
        return .success
      } catch {
        self.logError(error.localizedDescription)
        return .callbackError
      }
    }

    register("sessioncommand", [.string]) { [weak self] args in
      guard let self, let service = self.commandService else { return .callbackError }
      let command: BorgVRCommand
      do { command = try BorgVRCommand.decodeGSCCommand(args.string(0)) }
      catch { self.logError(error.localizedDescription); return .invalidArguments }
      return self.performAsynchronousCommand(key: "sessioncommand") { _ in
        try await service.executeRecordedCommand(command)
      }
    }
    register("log", [.restString]) { [weak self] args in
      self?.logInfo(args.restString) ?? .callbackError
    }

    register("logfile", [.string]) { [weak self] args in
      self?.setLogFile(args.string(0)) ?? .callbackError
    }

    register("clearlog", []) { [weak self] _ in
      self?.clearLogFile() ?? .callbackError
    }

    register("logtime", []) { [weak self] _ in
      let formatter = ISO8601DateFormatter()
      return self?.logInfo(formatter.string(from: Date())) ?? .callbackError
    }

    register("logGPUInfo", []) { [weak self] _ in
      self?.logGPUInfo(includeFamilies: true) ?? .callbackError
    }

    register("logGPUInfo", [.bool]) { [weak self] args in
      self?.logGPUInfo(includeFamilies: args.bool(0)) ?? .callbackError
    }

    register("setdir", [.string]) { [weak self] args in
      self?.setOutputDirectory(args.string(0)) ?? .callbackError
    }

    registerValue("input", [.restString]) { [weak self] args in
      self?.requestScriptInput(.text, prompt: args.restString) ?? .status(.callbackError)
    }

    registerValue("fileinput", [.restString]) { [weak self] args in
      self?.requestScriptInput(.file, prompt: args.restString) ?? .status(.callbackError)
    }

    registerValue("dirinput", [.restString]) { [weak self] args in
      self?.requestScriptInput(.directory, prompt: args.restString) ?? .status(.callbackError)
    }

    register("importfile", [.string, .string, .string]) { [weak self] args in
      self?.importDataset(
        kind: .file,
        source: args.string(0),
        destination: args.string(1),
        datasetDescription: args.string(2)
      ) ?? .callbackError
    }

    register("importdirectory", [.string, .string, .string]) { [weak self] args in
      self?.importDataset(
        kind: .dicomDirectory,
        source: args.string(0),
        destination: args.string(1),
        datasetDescription: args.string(2)
      ) ?? .callbackError
    }

    register("exportdataset", [.string, .string, .int]) { [weak self] args in
      self?.exportDataset(
        source: args.string(0),
        destination: args.string(1),
        level: args.int(2)
      ) ?? .callbackError
    }

    register("exportisosurface", [.string]) { [weak self] args in
      self?.exportIsoSurface(
        destination: args.string(0),
        normalizedIsoValue: self?.renderingParameters?.isoValue
      ) ?? .callbackError
    }

    register("exportisosurface", [.string, .float]) { [weak self] args in
      self?.exportIsoSurface(
        destination: args.string(0),
        normalizedIsoValue: args.float(1)
      ) ?? .callbackError
    }

    register("setvolumeeditchannels", [.string]) { [weak self] args in
      guard let self, let service = self.commandService else { return .callbackError }
      do {
        try service.volumeEditing.setVolumeBrushChannels(BorgVRVolumeEditingArguments.channels(args.string(0)))
        return .success
      } catch { self.logError(error.localizedDescription); return .invalidArguments }
    }
    register("setvolumebrush", [.string, .double, .bool]) { [weak self] args in
      guard let self, let service = self.commandService else { return .callbackError }
      do {
        try service.volumeEditing.configureVolumeBrush(mode: BorgVRVolumeEditingArguments.mode(args.string(0)),
          radiusFraction: args.double(1), projectsOntoVolume: args.bool(2))
        service.activateVolumeEditing()
        return .success
      } catch { self.logError(error.localizedDescription); return .invalidArguments }
    }
    register("selecteditstate", [.string]) { [weak self] args in
      let value = args.string(0)
      let id = value == "original" ? nil : UUID(uuidString: value)
      guard value == "original" || id != nil else { return .invalidArguments }
      return self?.runVolumeEdit(.select(id)) ?? .callbackError
    }
    for (command, empty) in [("neweditstate", true), ("duplicateeditstate", false)] {
      register(command, [.string]) { [weak self] args in self?.runVolumeEdit(.create(args.string(0), empty)) ?? .callbackError }
    }
    register("renameeditstate", [.string, .string]) { [weak self] args in
      guard let self, let id = UUID(uuidString: args.string(0)), let editor = self.commandService?.volumeEditing else { return .invalidArguments }
      do { try editor.renameState(id, name: args.string(1)); return .success }
      catch { self.logError(error.localizedDescription); return .callbackError }
    }
    register("deleteeditstate", [.string]) { [weak self] args in
      guard let self, let id = UUID(uuidString: args.string(0)), let editor = self.commandService?.volumeEditing else { return .invalidArguments }
      do { try editor.deleteState(id); return .success }
      catch { self.logError(error.localizedDescription); return .callbackError }
    }
    register("logeditstates", []) { [weak self] _ in
      guard let self, let editor = self.commandService?.volumeEditing else { return .callbackError }
      do {
        let data = try JSONEncoder().encode(editor.volumeEditingState())
        return self.logInfo(String(decoding: data, as: UTF8.self))
      } catch { return .callbackError }
    }
    for mode in [BorgVRVolumeBrushMode.erase, .restore] {
      register(mode == .erase ? "erasevolume" : "restorevolume", [.double, .double, .double, .double]) { [weak self] args in
        self?.runVolumeEdit(.apply(mode, [.init(center: SIMD3(args.double(0), args.double(1), args.double(2)),
          radius: args.double(3))])) ?? .callbackError
      }
    }
    register("editvolume", [.string, .restString]) { [weak self] args in
      guard let self, case let .strings(words)? = args.last else { return .invalidArguments }
      do {
        return self.runVolumeEdit(.apply(try BorgVRVolumeEditingArguments.mode(args.string(0)),
          try BorgVRVolumeEditingArguments.samples(text: words.joined(separator: " "))))
      } catch { self.logError(error.localizedDescription); return .invalidArguments }
    }
    register("clearvolumeedits", []) { [weak self] _ in self?.runVolumeEdit(.discard) ?? .callbackError }
    register("waitvolumeedits", []) { [weak self] _ in self?.runVolumeEdit(.wait(30)) ?? .callbackError }
    register("preparevolumeedits", []) { [weak self] _ in self?.runVolumeEdit(.prepare) ?? .callbackError }
    register("waitvolumeedits", [.double]) { [weak self] args in
      self?.runVolumeEdit(.wait(args.double(0))) ?? .callbackError
    }
    register("exportediteddataset", [.string]) { [weak self] args in
      self?.runVolumeEdit(.export(args.string(0), nil, nil)) ?? .callbackError
    }
    register("exportediteddataset", [.string, .string, .string]) { [weak self] args in
      self?.runVolumeEdit(.export(args.string(0), args.string(1), args.string(2))) ?? .callbackError
    }
    registerValue("hasvolumeedits", []) { [weak self] _ in
      guard let service = self?.commandService else { return .status(.callbackError) }
      return .value(service.volumeEditing.volumeEditingState().hasEdits ? "true" : "false")
    }
    registerValue("volumeeditsbusy", []) { [weak self] _ in
      guard let service = self?.commandService else { return .status(.callbackError) }
      return .value(service.volumeEditing.volumeEditingState().isUpdatingBricks ? "true" : "false")
    }

    register("setimportbricksize", [.int]) { [weak self] args in
      self?.setImportBrickSize(args.int(0)) ?? .callbackError
    }
    register("setimportoverlap", [.int]) { [weak self] args in
      self?.setImportOverlap(args.int(0)) ?? .callbackError
    }

    register("setbordermode", [.int]) { [weak self] args in
      self?.setImportBorderMode(args.int(0)) ?? .callbackError
    }

    register("screenshot", []) { [weak self] _ in
      self?.takeScreenshot(filename: nil) ?? .callbackError
    }

    // The interpreter takes the first match; strings also accept flags and widths.
    register("screenshot", [.bool]) { [weak self] args in
      self?.takeScreenshot(filename: nil, includeAlpha: args.bool(0)) ?? .callbackError
    }
    register("screenshot", [.int]) { [weak self] args in
      self?.takeScreenshot(filename: nil, maxWidth: args.int(0)) ?? .callbackError
    }
    register("screenshot", [.bool, .int]) { [weak self] args in
      self?.takeScreenshot(filename: nil, includeAlpha: args.bool(0), maxWidth: args.int(1)) ?? .callbackError
    }
    register("screenshot", [.string]) { [weak self] args in
      self?.takeScreenshot(filename: args.string(0)) ?? .callbackError
    }
    register("screenshot", [.string, .bool]) { [weak self] args in
      self?.takeScreenshot(filename: args.string(0), includeAlpha: args.bool(1)) ?? .callbackError
    }
    register("screenshot", [.string, .int]) { [weak self] args in
      self?.takeScreenshot(filename: args.string(0), maxWidth: args.int(1)) ?? .callbackError
    }
    register("screenshot", [.string, .bool, .int]) { [weak self] args in
      self?.takeScreenshot(filename: args.string(0), includeAlpha: args.bool(1), maxWidth: args.int(2)) ?? .callbackError
    }
    register("extendedscreenshot", [.string]) { [weak self] args in
      self?.takeScreenshot(filename: args.string(0), extended: true) ?? .callbackError
    }
    register("extendedscreenshot", [.string, .bool]) { [weak self] args in
      self?.takeScreenshot(filename: args.string(0), includeAlpha: args.bool(1), extended: true) ?? .callbackError
    }

    for name in ["savestate", "savevisualizationstate"] {
      register(name, [.string]) { [weak self] args in
        guard let self else { return .callbackError }
        return self.performAutomation { try $0.saveVisualizationState(
          to: self.scriptFileURL(filename: args.string(0), defaultExtension: "json"), overwrite: true) }
      }
    }
    for name in ["loadstate", "loadvisualizationstate"] {
      register(name, [.string]) { [weak self] args in
        guard let self else { return .callbackError }
        return self.performAutomation { try $0.loadVisualizationState(
          from: self.scriptFileURL(filename: args.string(0), defaultExtension: "json")) }
      }
    }
    register("setviewstate", [.string]) { [weak self] args in
      guard let self, let data = Data(base64Encoded: args.string(0)) else { return .invalidArguments }
      return self.performAutomation { try $0.restoreDatasetViewState(data) }
    }
    for signature: [ArgType] in [[.string], [.string, .bool]] {
      register("savesettings", signature) { [weak self] args in
        guard let self else { return .callbackError }
        return self.performAutomation { try $0.saveSettings(
          to: self.scriptFileURL(filename: args.string(0), defaultExtension: BorgVRSettingsStore.fileExtension),
          includeCredentials: signature.count == 2 && args.bool(1), overwrite: true) }
      }
    }
    register("loadsettings", [.string]) { [weak self] args in
      guard let self else { return .callbackError }
      return self.performAutomation { try $0.loadSettings(
        from: self.scriptFileURL(filename: args.string(0), defaultExtension: BorgVRSettingsStore.fileExtension)) }
    }
    register("resetsettings", []) { [weak self] _ in
      self?.performAutomation { try $0.resetSettings() } ?? .callbackError
    }

    register("resize", [.int, .int]) { [weak self] args in
      self?.resize(width: args.int(0), height: args.int(1)) ?? .callbackError
    }
    register("resize", [.int, .int, .string, .string]) { [weak self] args in
      self?.resize(width: args.int(0), height: args.int(1), units: args.string(2), area: args.string(3)) ?? .callbackError
    }
    register("fullscreen", [.bool]) { [weak self] args in
      self?.performAsynchronousCommand(key: "fullscreen-\(args.bool(0))") {
        _ = try await $0.setFullscreen(args.bool(0))
      } ?? .callbackError
    }
    registerValue("getwindowstate", []) { [weak self] _ in
      guard let service = self?.commandService else { return .status(.callbackError) }
      do { return .value(String(decoding: try JSONEncoder().encode(service.windowState()), as: UTF8.self)) }
      catch {
        self?.logError("Window state failed: \(error.localizedDescription)")
        return .status(.callbackError)
      }
    }

    register("quit", []) { _ in
      NSApp.terminate(nil)
      return .success
    }

    register("opendataset", [.string]) { [weak self] args in
      guard let self else { return .callbackError }
      let id = args.string(0)
      return self.interpreter.suspend {
        try await self.openDataset(id: id)
        return ""
      }
    }

    register("reset", []) { [weak self] _ in
      self?.resetRendering() ?? .callbackError
    }

    register("resetrotation", []) { [weak self] _ in
      guard let self, let session = self.session else { return .callbackError }
      var transform = session.currentSnapshot().transform
      transform.rotation = SIMD4<Float>(0, 0, 0, 1)
      do {
        try session.perform(.setTransform(transform), source: .gsc)
        return .success
      } catch {
        return .callbackError
      }
    }

    register("setrotationquaternion", [.float, .float, .float, .float]) { [weak self] args in
      guard let self, let session = self.session else { return .callbackError }
      var transform = session.currentSnapshot().transform
      transform.rotation = SIMD4<Float>(
        args.float(0),
        args.float(1),
        args.float(2),
        args.float(3)
      )
      do {
        try session.perform(.setTransform(transform), source: .gsc)
        return .success
      } catch {
        return .invalidArguments
      }
    }

    registerValue("viewangle", [.float, .float, .float]) { [weak self] args in
      guard let session = self?.session else { return .status(.callbackError) }
      let direction = SIMD3<Float>(args.float(0), args.float(1), args.float(2))
      let rotation = session.currentSnapshot().transform.rotation
      // Local direction toward the viewer. Roll about the view axis is irrelevant.
      let cosine = simd_quatf(vector: rotation).normalized.act(simd_normalize(direction)).z
      guard cosine.isFinite else { return .status(.invalidArguments) }
      return .value(String(acos(min(1, max(-1, cosine))) * 180 / Float.pi))
    }

    register("addrotationx", [.float]) { [weak self] args in
      self?.addRotation(axis: SIMD3<Float>(1, 0, 0), degrees: args.float(0)) ?? .callbackError
    }

    register("addrotationy", [.float]) { [weak self] args in
      self?.addRotation(axis: SIMD3<Float>(0, 1, 0), degrees: args.float(0)) ?? .callbackError
    }

    register("addrotationz", [.float]) { [weak self] args in
      self?.addRotation(axis: SIMD3<Float>(0, 0, 1), degrees: args.float(0)) ?? .callbackError
    }

    register("settranslation", [.float, .float]) { [weak self] args in
      guard let self, let session = self.session else { return .callbackError }
      var transform = session.currentSnapshot().transform
      transform.translation = SIMD3<Float>(args.float(0), args.float(1), 0)
      do {
        try session.perform(.setTransform(transform), source: .gsc)
        return .success
      } catch {
        return .callbackError
      }
    }

    register("zoom", [.float]) { [weak self] args in
      self?.setScale(args.float(0)) ?? .callbackError
    }

    register("setscale", [.float]) { [weak self] args in
      self?.setScale(args.float(0)) ?? .callbackError
    }

    register("rendermode", [.string]) { [weak self] args in
      self?.setRenderMode(args.string(0)) ?? .callbackError
    }

    for name in ["showbricks", "showresidentbricks", "showemptybricks", "showmissingbricks",
                 "setsubbrickskipping", "setopacityadaptivesampling", "setparallelprojection", "showboundingbox"] {
      register(name, [.bool]) { [weak self] args in
        guard let session = self?.session else { return .callbackError }
        let value = args.bool(0)
        let command: BorgVRCommand = switch name {
          case "showbricks": .setBrickVisualization(enabled: value)
          case "showresidentbricks": .setBrickVisualization(resident: value)
          case "showemptybricks": .setBrickVisualization(empty: value)
          case "showmissingbricks": .setBrickVisualization(missing: value)
          case "setsubbrickskipping": .setRenderOptimizations(subbrickSkipping: value)
          case "setparallelprojection": .setScreenProjection(parallel: value)
          case "showboundingbox": .setBoundingBox(value)
          default: .setRenderOptimizations(opacityAdaptiveSampling: value)
        }
        do { try session.perform(command, source: .gsc); return .success }
        catch { return .invalidArguments }
      }
    }
    register("setalphaepsilon", [.float]) { [weak self] args in
      guard let session = self?.session else { return .callbackError }
      do {
        try session.perform(.setRenderOptimizations(alphaEpsilon: args.float(0)), source: .gsc)
        return .success
      } catch { return .invalidArguments }
    }

    register("setfieldofview", [.float]) { [weak self] args in
      guard let session = self?.session else { return .callbackError }
      do {
        try session.perform(.setScreenProjection(fieldOfView: args.float(0)), source: .gsc)
        return .success
      } catch { return .invalidArguments }
    }

    register("setmethod", [.int]) { [weak self] args in
      self?.setRenderMethod(args.int(0)) ?? .callbackError
    }

    register("clip", [.float, .float, .float, .float, .float, .float]) { [weak self] args in
      self?.setClip(args) ?? .callbackError
    }

    register("resetclip", []) { [weak self] _ in
      guard let session = self?.session else { return .callbackError }
      do {
        try session.perform(.reset(.clipping), source: .gsc)
        return .success
      } catch {
        return .callbackError
      }
    }

    register("isovalue", [.float]) { [weak self] args in
      self?.setIsoValue(rawValue: args.float(0)) ?? .callbackError
    }

    register("isovalueNormalized", [.float]) { [weak self] args in
      self?.setIsoValue(normalizedValue: args.float(0)) ?? .callbackError
    }

    register("settffile", [.string]) { [weak self] args in
      self?.loadTransferFunction(filename: args.string(0)) ?? .callbackError
    }

    register("loadtf", [.string]) { [weak self] args in
      self?.loadTransferFunction(filename: args.string(0)) ?? .callbackError
    }

    register("savetffile", [.string]) { [weak self] args in
      self?.saveTransferFunction(filename: args.string(0)) ?? .callbackError
    }

    register("savetf", [.string]) { [weak self] args in
      self?.saveTransferFunction(filename: args.string(0)) ?? .callbackError
    }

    register("settransferfunction", [.int, .string]) { [weak self] args in
      self?.setTransferFunction(channel: args.int(0), encodedSamples: args.string(1))
        ?? .callbackError
    }
    for signature: [ArgType] in [[.int], [.int, .bool]] {
      registerValue("gettransferfunction", signature) { [weak self] args in
        guard let self, let service = self.commandService else { return .status(.callbackError) }
        do {
          let value = try service.transferFunction(channel: args.int(0), original: signature.count == 2 && args.bool(1))
          return .value(BorgVRTransferFunctionSnapshot(channel: value.channel,
            samples: try value.validatedSamples()).base64EncodedSamples)
        } catch { self.logError(error.localizedDescription); return .status(.callbackError) }
      }
    }
    for dimension in BorgVRMCPHistogram.Dimension.allCases {
      for signature: [ArgType] in [[.int], [.int, .int]] {
        registerValue("gethistogram\(dimension.rawValue)d", signature) { [weak self] args in
          guard let self, let service = self.commandService else { return .status(.callbackError) }
          do {
            let bins = signature.count == 2 ? args.int(1) : BorgVRHistogram2D.resolution
            let histogram = try service.histogram(dimension, channel: args.int(0), bins: bins)
            return .value(String(decoding: try JSONEncoder().encode(histogram), as: UTF8.self))
          } catch { self.logError(error.localizedDescription); return .status(.callbackError) }
        }
      }
    }
    registerValue("gettransferfunctionmixer", [.int]) { [weak self] args in
      guard let self, let service = self.commandService else { return .status(.callbackError) }
      do {
        let mix = try service.transferFunctionMixer(channel: args.int(0))
        return .value(String(decoding: try JSONEncoder().encode(mix), as: UTF8.self))
      } catch { self.logError(error.localizedDescription); return .status(.callbackError) }
    }
    register("settransferfunctionmixer", [.int, .string]) { [weak self] args in
      guard let self else { return .callbackError }
      return self.performAutomation { service in
        try service.setTransferFunctionMixer(channel: args.int(0), json: Data(args.string(1).utf8), source: .gsc)
      }
    }
    registerValue("gettransferfunction2d", [.int]) { [weak self] args in
      guard let self, let service = self.commandService else { return .status(.callbackError) }
      do {
        let tf = try service.transferFunction2D(channel: args.int(0))
        return .value(String(decoding: try JSONEncoder().encode(tf), as: UTF8.self))
      } catch { self.logError(error.localizedDescription); return .status(.callbackError) }
    }
    register("settransferfunction2d", [.int, .string]) { [weak self] args in
      guard let self else { return .callbackError }
      return self.performAutomation { service in
        let channel = args.int(0)
        let current = try service.transferFunction2D(channel: channel)
        let function = try current.applyingCommandJSON(Data(args.string(1).utf8))
        try service.setTransferFunction2D(channel: channel, function: function, source: .gsc)
      }
    }
    register("settransferfunctionjson", [.int, .string]) { [weak self] args in
      guard let self else { return .callbackError }
      return self.performAutomation { service in
        let samples = try JSONDecoder().decode([[UInt8]].self, from: Data(args.string(1).utf8))
        try service.setTransferFunction(.init(channel: args.int(0), samples: samples))
      }
    }
    register("settransferfunctioncomponent", [.int, .int, .string]) { [weak self] args in
      guard let self else { return .callbackError }
      return self.performAutomation { service in
        let points = try JSONDecoder().decode([[Double]].self, from: Data(args.string(2).utf8))
        try service.setTransferFunctionComponent(channel: args.int(0), component: args.int(1), points: points)
      }
    }
    for name in ["loadtf", "settffile"] {
      register(name, [.int, .string]) { [weak self] args in
        guard let self else { return .callbackError }
        return self.performAutomation { try $0.loadTransferFunction(channel: args.int(0),
          from: self.scriptFileURL(filename: args.string(1), defaultExtension: "tf1d")) }
      }
    }
    for name in ["savetf", "savetffile"] {
      register(name, [.int, .string]) { [weak self] args in
        guard let self else { return .callbackError }
        return self.performAutomation { try $0.saveTransferFunction(channel: args.int(0),
          to: self.scriptFileURL(filename: args.string(1), defaultExtension: "tf1d"), overwrite: true) }
      }
    }

    register("resettf", []) { [weak self] _ in
      guard let session = self?.session else { return .callbackError }
      do {
        try session.perform(.reset(.transferFunction), source: .gsc)
        return .success
      } catch {
        return .callbackError
      }
    }

    register("setlightdirection", [.float, .float, .float]) { [weak self] args in
      self?.setLightDirection(args) ?? .callbackError
    }

    register("setambientlight", [.float, .float, .float]) { [weak self] args in
      self?.setLightColor(\.ambientLightColor, arguments: args) ?? .callbackError
    }

    register("setdiffuselight", [.float, .float, .float]) { [weak self] args in
      self?.setLightColor(\.diffuseLightColor, arguments: args) ?? .callbackError
    }

    register("setspecularlight", [.float, .float, .float]) { [weak self] args in
      self?.setLightColor(\.specularLightColor, arguments: args) ?? .callbackError
    }

    register("resetlighting", []) { [weak self] _ in
      self?.resetLighting() ?? .callbackError
    }

    register("hideobjects", [.bool]) { [weak self] args in
      self?.setAnnotationVisibility(objectsHidden: args.bool(0), measurementsHidden: nil)
        ?? .callbackError
    }

    register("hidemeasurements", [.bool]) { [weak self] args in
      self?.setAnnotationVisibility(objectsHidden: nil, measurementsHidden: args.bool(0))
        ?? .callbackError
    }

    register("addspheremarker", [.string, .float, .float, .float, .float, .float, .float, .float]) { [weak self] args in
      self?.addSphereMarker(args, directional: false) ?? .callbackError
    }

    register(
      "adddirectionalmarker",
      [.string, .float, .float, .float, .float, .float, .float, .float, .float, .float, .float]
    ) { [weak self] args in
      self?.addSphereMarker(args, directional: true) ?? .callbackError
    }

    register("addstrokemarker", [.string, .float, .float, .float, .float, .restString]) { [weak self] args in
      self?.addStrokeMarker(args) ?? .callbackError
    }

    register("removemarker", [.string]) { [weak self] args in
      self?.removeMarker(identifier: args.string(0)) ?? .callbackError
    }

    register("clearmarkers", []) { [weak self] _ in
      self?.clearMarkers() ?? .callbackError
    }

    register("loadmarkers", [.string]) { [weak self] args in
      self?.loadMarkers(filename: args.string(0), replacingExisting: true) ?? .callbackError
    }

    register("loadmarkers", [.string, .bool]) { [weak self] args in
      self?.loadMarkers(filename: args.string(0), replacingExisting: args.bool(1)) ?? .callbackError
    }

    register("savemarkers", [.string]) { [weak self] args in
      self?.saveMarkers(filename: args.string(0)) ?? .callbackError
    }

    register(
      "setspheremarker",
      [
        .string, .string,
        .float, .float, .float, .float,
        .float, .float, .float, .float,
        .bool, .float, .float, .float
      ]
    ) { [weak self] args in
      self?.setSphereMarker(args) ?? .callbackError
    }

    register(
      "setstrokemarker",
      [.string, .string, .float, .float, .float, .float, .restString]
    ) { [weak self] args in
      self?.setStrokeMarker(args) ?? .callbackError
    }

    register(
      "setmeshinstance",
      [
        .string, .string, .string,
        .float, .float, .float,
        .float, .float, .float, .float,
        .float, .float, .float,
        .bool
      ]
    ) { [weak self] args in
      self?.setMeshInstance(args) ?? .callbackError
    }

    register("removeobject", [.string]) { [weak self] args in
      self?.removeObject(identifier: args.string(0)) ?? .callbackError
    }

    register("clearobjects", []) { [weak self] _ in
      self?.performAnnotationCommand(.clearObjects) ?? .callbackError
    }

    register("savemeasurements", [.string]) { [weak self] args in
      self?.measurementFile(args.string(0), save: true) ?? .callbackError
    }
    register("loadmeasurements", [.string]) { [weak self] args in
      self?.measurementFile(args.string(0), save: false) ?? .callbackError
    }
    register("loadmeasurements", [.string, .bool]) { [weak self] args in
      self?.measurementFile(args.string(0), save: false, replace: args.bool(1)) ?? .callbackError
    }
    register("setmeasurement", [.string, .string, .string, .restString]) {
      [weak self] args in
      self?.setMeasurement(args) ?? .callbackError
    }

    register("removemeasurement", [.string]) { [weak self] args in
      self?.removeMeasurement(identifier: args.string(0)) ?? .callbackError
    }

    register("clearmeasurements", []) { [weak self] _ in
      self?.performAnnotationCommand(.clearMeasurements) ?? .callbackError
    }

    register("setbackground", [.double, .double, .double, .double]) { [weak self] args in
      self?.setSolidBackground(red: args.double(0), green: args.double(1), blue: args.double(2), alpha: args.double(3)) ?? .callbackError
    }
    registerValue("getbackground", []) { [weak self] _ in
      guard let self, let service = self.commandService else { return .status(.callbackError) }
      do { return .value(String(decoding: try JSONEncoder().encode(service.background()), as: UTF8.self)) }
      catch { return .status(.callbackError) }
    }
    register("setbackgroundstate", [.string]) { [weak self] args in
      self?.performAutomation { try $0.setBackground(JSONDecoder().decode(
        BorgVRMCPBackgroundState.self, from: Data(args.string(0).utf8))) } ?? .callbackError
    }

    register("background", [.string]) { [weak self] args in
      self?.setBackgroundMode(args.string(0)) ?? .callbackError
    }

    register("background", [.string, .double, .double, .double]) { [weak self] args in
      guard args.string(0).lowercased() == "solid" else { return .invalidArguments }
      return self?.setSolidBackground(red: args.double(1), green: args.double(2), blue: args.double(3), alpha: 1) ?? .callbackError
    }

    register("background", [.string, .double, .double, .double, .double, .double, .double]) { [weak self] args in
      guard args.string(0).lowercased() == "gradient" else { return .invalidArguments }
      return self?.setGradientBackground(args) ?? .callbackError
    }

    register("resetfps", []) { [weak self] _ in
      self?.appModel?.timer?.reset()
      return .success
    }

    register("setfpswindow", [.double]) { [weak self] args in
      self?.appModel?.timer?.historyDuration = args.double(0)
      return .success
    }

    register("setDisplaySync", [.bool]) { [weak self] args in
      self?.setDisplaySyncEnabled(args.bool(0)) ?? .callbackError
    }

    register("logfps", []) { [weak self] _ in
      self?.logFPS() ?? .callbackError
    }

    register("waitframes", [.int]) { [weak self] args in
      self?.waitFrames(args.int(0)) ?? .callbackError
    }

    register("waitloaded", []) { [weak self] _ in
      self?.waitLoaded(requiredEmptyReadbacks: 3) ?? .callbackError
    }

    register("waitloaded", [.int]) { [weak self] args in
      self?.waitLoaded(requiredEmptyReadbacks: args.int(0)) ?? .callbackError
    }

    register("waitidle", []) { [weak self] _ in
      self?.waitLoaded(requiredEmptyReadbacks: 3) ?? .callbackError
    }

    register("waitidle", [.int]) { [weak self] args in
      self?.waitLoaded(requiredEmptyReadbacks: args.int(0)) ?? .callbackError
    }
  }

  private func register(
    _ name: String,
    _ signature: [ArgType],
    _ callback: @escaping CommandInterpreter.CommandCallback
  ) {
    interpreter.registerCommand(name, signature, callback)
  }

  private func registerValue(
    _ name: String,
    _ signature: [ArgType],
    _ callback: @escaping CommandInterpreter.ValueCommandCallback
  ) {
    interpreter.registerValueCommand(name, signature, callback)
  }

  private func requestScriptInput(
    _ kind: ScriptInputKind,
    prompt: String
  ) -> CommandValueResult {
    if let pendingScriptInput, pendingScriptInput.kind == kind, pendingScriptInput.prompt == prompt {
      guard let value = pendingScriptInputValue else {
        return .status(.waitingNoop)
      }
      self.pendingScriptInput = nil
      pendingScriptInputValue = nil
      return .value(value)
    }

    guard pendingScriptInput == nil else {
      return .status(.callbackError)
    }
    let request = ScriptInputRequest(kind: kind, prompt: prompt)
    pendingScriptInput = request
    pendingScriptInputValue = nil

    switch kind {
      case .text:
        presentTextInput(for: request)
      case .file:
        presentFileInput(for: request, choosesDirectories: false)
      case .directory:
        presentFileInput(for: request, choosesDirectories: true)
      case .outputDirectory(let base):
        if let selectOutputDirectory {
          selectOutputDirectory(base, prompt) { [weak self] url in self?.completeFileInput(request, url: url) }
        } else {
          presentFileInput(for: request, choosesDirectories: true, startingAt: base.deletingLastPathComponent())
        }
    }
    return .status(.waitingNoop)
  }

  private func presentTextInput(for request: ScriptInputRequest) {
    let alert = NSAlert()
    alert.messageText = request.prompt
    alert.addButton(withTitle: String(localized: "OK"))
    alert.addButton(withTitle: String(localized: "Cancel"))

    let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
    alert.accessoryView = textField
    alert.window.initialFirstResponder = textField

    let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
      Task { @MainActor in
        if response == .alertFirstButtonReturn {
          self?.completeScriptInput(request, value: textField.stringValue)
        } else {
          self?.cancelScriptInput(request)
        }
      }
    }

    if let window = scriptDialogWindow {
      alert.beginSheetModal(for: window, completionHandler: completion)
    } else {
      completion(alert.runModal())
    }
  }

  private func presentFileInput(
    for request: ScriptInputRequest,
    choosesDirectories: Bool,
    startingAt directory: URL? = nil
  ) {
    let panel = NSOpenPanel()
    panel.title = request.prompt
    panel.message = request.prompt
    panel.allowsMultipleSelection = false
    panel.canChooseDirectories = choosesDirectories
    panel.canChooseFiles = !choosesDirectories
    panel.canCreateDirectories = choosesDirectories
    panel.directoryURL = directory

    let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
      Task { @MainActor in
        self?.completeFileInput(request, url: response == .OK ? panel.url : nil)
      }
    }

    if let window = scriptDialogWindow {
      panel.beginSheetModal(for: window, completionHandler: completion)
    } else {
      panel.begin(completionHandler: completion)
    }
  }

  private func completeFileInput(_ request: ScriptInputRequest, url: URL?) {
    guard isRunning, pendingScriptInput == request else { return }
    guard let url else { cancelScriptInput(request); return }
    rememberScriptInputURL(url)
    completeScriptInput(request, value: url.path)
  }

  private var scriptDialogWindow: NSWindow? {
    NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible }
  }

  private func completeScriptInput(
    _ request: ScriptInputRequest,
    value: String
  ) {
    guard isRunning, pendingScriptInput == request else { return }
    pendingScriptInputValue = value
  }

  private func cancelScriptInput(_ request: ScriptInputRequest) {
    guard pendingScriptInput == request else { return }
    pendingScriptInput = nil
    pendingScriptInputValue = nil
    logInfo("Script input cancelled")
    stopScript()
  }

  private func rememberScriptInputURL(_ url: URL) {
    scriptInputURLs[url.standardizedFileURL.path] = url
  }

  private func setImportBrickSize(_ value: Int) -> CommandResultCode {
    guard value >= 1 else { return .invalidArguments }
    importBrickSizeOverride = value
    return logInfo("Script import brick size: \(value)")
  }

  private func setImportOverlap(_ value: Int) -> CommandResultCode {
    guard value >= 1 else { return .invalidArguments }
    importOverlapOverride = value
    return logInfo("Script import overlap: \(value)")
  }

  private func setImportBorderMode(_ value: Int) -> CommandResultCode {
    switch value {
      case 0:
        importBorderModeOverride = .fillZeroes
      case 1:
        importBorderModeOverride = .clamp
      case 2:
        importBorderModeOverride = .repeatValue
      default:
        return .invalidArguments
    }
    return logInfo("Script import border mode: \(value)")
  }

  private func importDataset(
    kind: ScriptImportKind,
    source: String,
    destination: String,
    datasetDescription: String
  ) -> CommandResultCode {
    if let pendingScriptImport,
       pendingScriptImport.kind == kind,
       pendingScriptImport.source == source,
       pendingScriptImport.destination == destination,
       pendingScriptImport.datasetDescription == datasetDescription {
      guard let result = pendingScriptImportResult else {
        return .waitingNoop
      }
      self.pendingScriptImport = nil
      pendingScriptImportResult = nil
      return result
    }

    guard pendingScriptImport == nil,
          let storedAppModel,
          let logger = appModel?.logger,
          !source.isEmpty,
          !destination.isEmpty else {
      return .callbackError
    }

    let settings = BorgVRVolumeConversionSettings(
      brickSize: importBrickSizeOverride ?? storedAppModel.brickSize,
      overlap: importOverlapOverride ?? storedAppModel.brickOverlap,
      useCompression: storedAppModel.enableCompression,
      extensionStrategy: importBorderModeOverride ?? Self.extensionStrategy(
        for: storedAppModel.borderModeString
      ),
      quantizeTo8Bit: storedAppModel.quantizeImportsTo8Bit, colorCompression: storedAppModel.importColorCompression
    )
    do {
      try settings.validate()
    } catch {
      logError(
        "Invalid import settings: \(error.localizedDescription)"
      )
      return .invalidArguments
    }

    let sourceURL = scriptPathURL(source, isDirectory: kind == .dicomDirectory)
    let destinationURL = scriptOutputURL(destination, defaultExtension: "data")
    let conversionSource: BorgVRVolumeConversionSource
    let defaultDatasetDescription: String
    let sourceDescription: String
    switch kind {
      case .file:
        conversionSource = .file(sourceURL)
        defaultDatasetDescription = "Imported from \(sourceURL.deletingPathExtension().lastPathComponent)"
        let formatName: String
        switch sourceURL.pathExtension.lowercased() {
          case "dat": formatName = "QVIS"
          case "pvm": formatName = "PVM"
          case "i3m", "zip": formatName = "IV3Dm"
          case "ozx", "zarr": formatName = "Zarr"
          default: formatName = "NRRD"
        }
        sourceDescription = "Imported from \(formatName) volume \(sourceURL.deletingPathExtension().lastPathComponent)"
      case .dicomDirectory:
        conversionSource = .dicomDirectory(sourceURL)
        sourceDescription = "Imported from DICOM directory \(sourceURL.lastPathComponent)"
        defaultDatasetDescription = sourceDescription
    }
    let conversionRequest = BorgVRVolumeConversionRequest(
      source: conversionSource,
      destinationURL: destinationURL,
      datasetDescription: datasetDescription.isEmpty
        ? defaultDatasetDescription
        : datasetDescription,
      metaDescription: sourceDescription,
      settings: settings
    )
    let request = ScriptImportRequest(
      id: UUID(),
      kind: kind,
      source: source,
      destination: destination,
      datasetDescription: datasetDescription
    )
    pendingScriptImport = request
    pendingScriptImportResult = nil

    let dataDirectoryAccessURL = storedAppModel.startAccessingDataDirectory()
    let sourceAccess = sourceURL.startAccessingSecurityScopedResource()
    let destinationDirectory = destinationURL.deletingLastPathComponent()
    let destinationAccess = destinationDirectory.startAccessingSecurityScopedResource()
    let scriptLogger = ScriptExecutionLogger(
      destination: logger,
      onMessage: { [weak self] level, message in
        Task { @MainActor in
          self?.appendScriptLog(level: level, message: message)
        }
      },
      onProgress: { [weak self] message, progress in
        Task { @MainActor in
          self?.scriptProgressText = message
          self?.scriptProgressValue = progress
        }
      }
    )
    let cancellationToken = BorgVRVolumeConversionCancellationToken()
    scriptImportCancellationToken = cancellationToken
    logInfo("Import started: \(sourceURL.path) -> \(destinationURL.path)")

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result: Result<Void, Error>
      do {
        try BorgVRVolumeConversionService.convert(
          conversionRequest,
          logger: scriptLogger,
          cancellationToken: cancellationToken
        )
        result = .success(())
      } catch {
        result = .failure(error)
      }

      if sourceAccess {
        sourceURL.stopAccessingSecurityScopedResource()
      }
      if destinationAccess {
        destinationDirectory.stopAccessingSecurityScopedResource()
      }

      Task { @MainActor in
        self?.storedAppModel?.stopAccessingDataDirectory(dataDirectoryAccessURL)
        self?.completeScriptImport(requestID: request.id, destinationURL: destinationURL, result: result)
      }
    }

    return .waitingNoop
  }

  private func completeScriptImport(
    requestID: UUID,
    destinationURL: URL,
    result: Result<Void, Error>
  ) {
    guard pendingScriptImport?.id == requestID else { return }
    scriptImportCancellationToken = nil
    switch result {
      case .success:
        scriptProgressText = ""
        scriptProgressValue = nil
        logInfo("Import completed: \(destinationURL.path)")
        pendingScriptImportResult = .success
      case let .failure(error):
        scriptProgressText = ""
        scriptProgressValue = nil
        logError("Import failed: \(error.localizedDescription)")
        pendingScriptImportResult = .callbackError
    }
  }

  private func exportDataset(
    source: String,
    destination: String,
    level: Int
  ) -> CommandResultCode {
    if let pendingScriptExport,
       pendingScriptExport.source == source,
       pendingScriptExport.destination == destination,
       pendingScriptExport.level == level {
      guard let result = pendingScriptExportResult else {
        return .waitingNoop
      }
      self.pendingScriptExport = nil
      pendingScriptExportResult = nil
      return result
    }

    guard pendingScriptExport == nil,
          pendingScriptImport == nil,
          let storedAppModel,
          let logger = appModel?.logger,
          !source.isEmpty,
          !destination.isEmpty,
          level >= 0 else {
      return .invalidArguments
    }

    let sourceURL = scriptPathURL(source, isDirectory: false)
    let destinationURL = scriptOutputURL(destination, defaultExtension: "nrrd")
    let request = ScriptExportRequest(
      id: UUID(),
      source: source,
      destination: destination,
      level: level
    )
    pendingScriptExport = request
    pendingScriptExportResult = nil

    let dataDirectoryAccessURL = storedAppModel.startAccessingDataDirectory()
    let sourceAccess = sourceURL.startAccessingSecurityScopedResource()
    let destinationDirectory = destinationURL.deletingLastPathComponent()
    let destinationAccess = destinationDirectory.startAccessingSecurityScopedResource()
    let scriptLogger = ScriptExecutionLogger(
      destination: logger,
      onMessage: { [weak self] level, message in
        Task { @MainActor in
          self?.appendScriptLog(level: level, message: message)
        }
      },
      onProgress: { [weak self] message, progress in
        Task { @MainActor in
          self?.scriptProgressText = message
          self?.scriptProgressValue = progress
        }
      }
    )
    logInfo("Export started: \(sourceURL.path) -> \(destinationURL.path), LoD \(level)")

    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result: Result<Void, Error>
      do {
        _ = try BORGVRVolumeExporter.export(
          inputURL: sourceURL,
          outputURL: destinationURL,
          level: level,
          logger: scriptLogger
        )
        result = .success(())
      } catch {
        result = .failure(error)
      }

      if sourceAccess {
        sourceURL.stopAccessingSecurityScopedResource()
      }
      if destinationAccess {
        destinationDirectory.stopAccessingSecurityScopedResource()
      }

      Task { @MainActor in
        self?.storedAppModel?.stopAccessingDataDirectory(dataDirectoryAccessURL)
        self?.completeScriptExport(
          requestID: request.id,
          destinationURL: destinationURL,
          result: result
        )
      }
    }

    return .waitingNoop
  }

  private func completeScriptExport(
    requestID: UUID,
    destinationURL: URL,
    result: Result<Void, Error>
  ) {
    guard pendingScriptExport?.id == requestID else { return }
    scriptProgressText = ""
    scriptProgressValue = nil
    switch result {
      case .success:
        logInfo("Export completed: \(destinationURL.path)")
        pendingScriptExportResult = .success
      case .failure(let error):
        logError("Export failed: \(error.localizedDescription)")
        pendingScriptExportResult = .callbackError
    }
  }

  private func exportIsoSurface(
    destination: String,
    normalizedIsoValue: Float?
  ) -> CommandResultCode {
    guard let normalizedIsoValue,
          normalizedIsoValue.isFinite,
          (0...1).contains(normalizedIsoValue) else {
      return .invalidArguments
    }

    if let pendingIsoSurfaceExport,
       pendingIsoSurfaceExport.destination == destination,
       pendingIsoSurfaceExport.normalizedIsoValue == normalizedIsoValue {
      guard let result = pendingIsoSurfaceExportResult else {
        return .waitingNoop
      }
      self.pendingIsoSurfaceExport = nil
      pendingIsoSurfaceExportResult = nil
      return result
    }

    guard pendingIsoSurfaceExport == nil,
          pendingScriptExport == nil,
          pendingScriptImport == nil,
          !destination.isEmpty,
          let commandService,
          let storedAppModel else {
      return .invalidArguments
    }

    let destinationURL = scriptOutputURL(destination, defaultExtension: "obj")
    let request = ScriptIsoSurfaceExportRequest(
      id: UUID(),
      destination: destination,
      normalizedIsoValue: normalizedIsoValue
    )
    pendingIsoSurfaceExport = request
    pendingIsoSurfaceExportResult = nil
    scriptProgressText = String(localized: "Extracting isosurface")
    scriptProgressValue = nil
    logInfo(
      "Isosurface export started: \(destinationURL.path), normalized isovalue \(normalizedIsoValue)"
    )

    let dataDirectoryAccessURL = storedAppModel.startAccessingDataDirectory()
    isoSurfaceExportTask = Task { [weak self] in
      let result: Result<BorgVRMCPIsoSurfaceExport, Error>
      do {
        result = .success(
          try await commandService.exportIsoSurface(
            to: destinationURL,
            normalizedIsoValue: normalizedIsoValue
          )
        )
      } catch {
        result = .failure(error)
      }
      storedAppModel.stopAccessingDataDirectory(dataDirectoryAccessURL)
      self?.completeIsoSurfaceExport(requestID: request.id, result: result)
    }
    return .waitingNoop
  }

  private func runVolumeEdit(_ operation: VolumeEditOperation) -> CommandResultCode {
    if let pendingVolumeEdit {
      guard pendingVolumeEdit.operation == operation else { return .invalidArguments }
      guard let result = pendingVolumeEditResult else { return .waitingNoop }
      self.pendingVolumeEdit = nil
      pendingVolumeEditResult = nil
      return result
    }
    guard let service = commandService, let storedAppModel else { return .callbackError }
    let id = UUID()
    pendingVolumeEdit = (id, operation)
    pendingVolumeEditResult = nil
    let access = storedAppModel.startAccessingDataDirectory()
    volumeEditTask = Task { [weak self] in
      defer { storedAppModel.stopAccessingDataDirectory(access) }
      do {
        try Task.checkCancellation()
        switch operation {
          case .select(let id): try await service.volumeEditing.selectState(id)
          case .create(let name, let empty): try await service.volumeEditing.duplicateState(name: name, empty: empty)
          case .apply(let mode, let samples):
            try await service.volumeEditing.editVolume(mode: mode, samples: samples)
          case .discard:
            try await service.volumeEditing.discardVolumeEdits()
          case .wait(let timeout):
            try await service.volumeEditing.waitForVolumeEdits(timeout: timeout)
          case .prepare:
            try await service.volumeEditing.prepareVolumeEdits()
          case .export(let path, let name, let description):
            guard let self else { throw CancellationError() }
            guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
              throw BorgVRVolumeEditingCommandError.invalidArgument("Export destination must not be empty.")
            }
            let output = self.scriptOutputURL(path, defaultExtension: "data")
            self.logInfo("Edited dataset export started: \(output.path)")
            let job = try service.volumeEditing.startVolumeExport(to: output, name: name, description: description)
            self.scriptProgressText = String(localized: "Export Edited Dataset")
            self.scriptProgressValue = 0
            let progressTask = Task { [weak self] in
              while !Task.isCancelled {
                guard let self, self.pendingVolumeEdit?.id == id else { return }
                guard let current = service.volumeEditing.volumeEditingState().export, current.id == job.id else { return }
                self.scriptProgressValue = current.progress
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
              }
            }
            defer { progressTask.cancel() }
            _ = try await service.volumeEditing.waitForVolumeExport(id: job.id)
            guard self.pendingVolumeEdit?.id == id else { return }
            self.logInfo("Edited dataset export completed: \(output.path)")
        }
        guard let self, self.pendingVolumeEdit?.id == id else { return }
        self.pendingVolumeEditResult = .success
      } catch {
        guard let self, self.pendingVolumeEdit?.id == id else { return }
        self.logError("Volume edit command failed: \(error.localizedDescription)")
        self.pendingVolumeEditResult = .callbackError
      }
      if let self, self.pendingVolumeEdit?.id == id {
        self.volumeEditTask = nil
        self.scriptProgressValue = nil
        self.scriptProgressText = ""
      }
    }
    return .waitingNoop
  }

  private func completeIsoSurfaceExport(
    requestID: UUID,
    result: Result<BorgVRMCPIsoSurfaceExport, Error>
  ) {
    guard pendingIsoSurfaceExport?.id == requestID else { return }
    isoSurfaceExportTask = nil
    scriptProgressText = ""
    scriptProgressValue = nil
    switch result {
      case .success(let extraction):
        logInfo(
          "Isosurface export completed: \(extraction.outputPath), " +
          "\(extraction.vertexCount) vertices, \(extraction.triangleCount) triangles"
        )
        pendingIsoSurfaceExportResult = .success
      case .failure(let error):
        logError("Isosurface export failed: \(error.localizedDescription)")
        pendingIsoSurfaceExportResult = .callbackError
    }
  }

  private func scriptPathURL(_ path: String, isDirectory: Bool) -> URL {
    if NSString(string: path).isAbsolutePath {
      let standardizedPath = URL(fileURLWithPath: path, isDirectory: isDirectory)
        .standardizedFileURL.path
      return scriptInputURLs[standardizedPath]
        ?? URL(fileURLWithPath: path, isDirectory: isDirectory)
    }
    return outputDirectoryURL().appendingPathComponent(path, isDirectory: isDirectory)
  }

  private func scriptOutputURL(_ path: String, defaultExtension: String) -> URL {
    var url = scriptPathURL(path, isDirectory: false)
    if url.pathExtension.isEmpty {
      url.appendPathExtension(defaultExtension)
    }
    return url
  }

  private static func extensionStrategy(for value: String) -> ExtensionStrategy {
    switch value {
      case "border": return .clamp
      case "repeat": return .repeatValue
      default: return .fillZeroes
    }
  }

  private func setOutputDirectory(_ path: String) -> CommandResultCode {
    let base = scriptOutputBaseURL()
    let directory = path.isEmpty ? base : base.appendingPathComponent(path, isDirectory: true)
    func acceptDirectory() -> CommandResultCode {
      outputSubdirectory = path
      return logInfo("Script output directory: \(directory.path)")
    }
    if let request = pendingScriptInput, case .outputDirectory(let requestedBase) = request.kind {
      guard requestedBase == base else {
        logError("The script output location changed while waiting for access.")
        return .callbackError
      }
      switch requestScriptInput(request.kind, prompt: request.prompt) {
        case .status(let result): return result
        case .value(let path):
          guard let selected = scriptInputURLs[URL(fileURLWithPath: path).standardizedFileURL.path] else { return .callbackError }
          let accessing = selected.startAccessingSecurityScopedResource()
          var retainAccess = false
          defer { if accessing, !retainAccess { selected.stopAccessingSecurityScopedResource() } }
          guard selected.resolvingSymlinksInPath().path == base.resolvingSymlinksInPath().path else {
            logError("Select the requested folder to grant access: \(base.path)")
            return .callbackError
          }
          do {
            try prepareOutputDirectory(directory)
            if accessing { outputDirectoryAccessURLs.append(selected); retainAccess = true }
            return acceptDirectory()
          } catch {
            logError("Output directory could not be prepared: \(error.localizedDescription)")
            return .callbackError
          }
      }
    }
    do {
      try prepareOutputDirectory(directory)
      return acceptDirectory()
    } catch {
      if Self.isOutputPermissionError(error) {
        let prompt = String(format: String(localized: "Select the folder to allow script output: %@"), base.path)
        if case let .status(result) = requestScriptInput(.outputDirectory(base), prompt: prompt) { return result }
        return .callbackError
      }
      logError("Output directory could not be prepared: \(error.localizedDescription)")
      return .callbackError
    }
  }

  private func prepareOutputDirectory(_ directory: URL) throws {
    let accessURL = storedAppModel?.startAccessingDataDirectory()
    defer { storedAppModel?.stopAccessingDataDirectory(accessURL) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // Creating an existing directory can succeed even when writing files inside it is denied.
    let probe = directory.appendingPathComponent(".borgvr-write-test-\(UUID().uuidString)")
    try Data().write(to: probe, options: .withoutOverwriting)
    try FileManager.default.removeItem(at: probe)
  }

  private static func isOutputPermissionError(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteNoPermissionError { return true }
    if error.domain == NSPOSIXErrorDomain, error.code == Int(EACCES) || error.code == Int(EPERM) { return true }
    return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(isOutputPermissionError) ?? false
  }

  private func releaseOutputDirectoryAccess() {
    for url in outputDirectoryAccessURLs { url.stopAccessingSecurityScopedResource() }
    outputDirectoryAccessURLs.removeAll()
  }

  private func takeScreenshot(filename: String?, includeAlpha: Bool = true,
                              maxWidth: Int? = nil, extended: Bool = false) -> CommandResultCode {
    let key = "\(filename ?? "<default>"):\(includeAlpha):\(maxWidth ?? 0):\(extended)"
    if pendingScreenshotKey == key {
      if let result = pendingScreenshotResult {
        pendingScreenshotKey = nil
        pendingScreenshotResult = nil
        return result
      }
      return .waitingNoop
    }

    let url = screenshotURL(filename: filename, extension: extended ? BorgVRScreenshotPositions.fileExtension : "png")
    let accessURL = storedAppModel?.startAccessingDataDirectory()
    pendingScreenshotKey = key
    pendingScreenshotResult = nil
    guard let service = commandService else {
      storedAppModel?.stopAccessingDataDirectory(accessURL)
      pendingScreenshotKey = nil
      return .callbackError
    }
    Task { @MainActor [weak self] in
      defer { self?.storedAppModel?.stopAccessingDataDirectory(accessURL) }
      do {
        try await BorgVRCommandExecutionContext.$source.withValue(.gsc) {
          if extended {
            _ = try await service.captureExtendedScreenshot(to: url, includeAlpha: includeAlpha, overwrite: true)
          } else {
            _ = try await service.captureScreenshot(to: url, includeAlpha: includeAlpha, overwrite: true, maxWidth: maxWidth)
          }
        }
        self?.logInfo("Screenshot saved: \(url.path)")
        self?.pendingScreenshotResult = .success
      } catch {
        self?.logError("Screenshot failed: \(error.localizedDescription)")
        self?.pendingScreenshotResult = .callbackError
      }
    }
    return .waitingNoop
  }

  private func resize(width: Int, height: Int, units: String = "points", area: String = "content") -> CommandResultCode {
    performAsynchronousCommand(key: "resize-\(width)-\(height)-\(units)-\(area)") {
      _ = try await $0.resizeWindow(width: width, height: height, units: units, area: area)
    }
  }

  private func performAsynchronousCommand(
    key: String, action: @escaping (BorgVRScreenCommandService) async throws -> Void
  ) -> CommandResultCode {
    if pendingWindowCommandKey == key {
      guard let result = pendingWindowCommandResult else { return .waitingNoop }
      pendingWindowCommandKey = nil
      pendingWindowCommandResult = nil
      windowCommandTask = nil
      return result
    }
    guard pendingWindowCommandKey == nil, let service = commandService else { return .callbackError }
    pendingWindowCommandKey = key
    windowCommandTask = Task { @MainActor [weak self] in
      let result: CommandResultCode
      do {
        try await action(service)
        result = .success
      } catch {
        guard !Task.isCancelled else { return }
        self?.logError("Command failed: \(error.localizedDescription)")
        result = .callbackError
      }
      guard !Task.isCancelled, self?.pendingWindowCommandKey == key else { return }
      self?.pendingWindowCommandResult = result
    }
    return .waitingNoop
  }

  private func openDataset(id: String) async throws {
    guard let appSettings, let storedAppModel, let appModel else { throw BorgVRMCPCommandError.noDataset }
    let catalog = DatasetCatalogService(
      appSettings: appSettings,
      storage: DatasetStorageAccess(
        directoryURL: storedAppModel.resolvedDataDirectoryURL(),
        beginAccess: { storedAppModel.startAccessingDataDirectory() },
        endAccess: { storedAppModel.stopAccessingDataDirectory($0) },
        accessError: { storedAppModel.lastDataDirectoryAccessError }
      ),
      logger: appModel.logger
    )
    guard let dataset = await catalog.dataset(matchingID: id) else {
      throw BorgVRMCPCommandError.datasetNotFound(id)
    }
    try Task.checkCancellation()
    let openable = catalog.openableDataset(from: dataset)
    do {
      let accessURL = storedAppModel.startAccessingDataDirectory()
      defer { storedAppModel.stopAccessingDataDirectory(accessURL) }
      try await appModel.volumeBrush.prepareOpening(datasetID: openable.uniqueId,
        datasetURL: openable.editStorageURL(directoryURL: storedAppModel.resolvedDataDirectoryURL()),
        interactive: false, restoreLastSelection: false)
    }
    try Task.checkCancellation()
    guard appModel.backgroundImportID == nil else { throw BorgVRVolumeEditingCommandError.busy }
    appModel.openDataset(
      openable,
      asGroupSessionHost: sharePlay?.isInSession == true ? nil : true,
      automaticallyLoadState: false
    )
    guard case .opening(let selected, let requestID) = appModel.datasetSessionState,
          selected.uniqueId == openable.uniqueId else { throw BorgVRMCPCommandError.rendererUnavailable }
    docking?.resetForDatasetClose()
    sharePlay?.datasetOpened()
    logInfo("Dataset selected: \(openable.description)")

    // Even a reopen of the same volume must wait for this request's first frame.
    while case .opening(_, let current) = appModel.datasetSessionState, current == requestID {
      guard !appModel.rendererFailedActiveDataset else { throw BorgVRMCPCommandError.rendererUnavailable }
      try await Task.sleep(for: .milliseconds(16))
    }
    guard case .rendering(_, let completed) = appModel.datasetSessionState,
          completed == requestID, appModel.rendererHasActiveDataset else {
      throw BorgVRMCPCommandError.rendererUnavailable
    }
    logInfo("Dataset ready in renderer: \(openable.description)")
  }

  private func resetRendering() -> CommandResultCode {
    do {
      guard let session else { return .callbackError }
      try session.perform(.reset(.all), source: .gsc)
      return .success
    } catch {
      logError(error.localizedDescription)
      return .callbackError
    }
  }

  private func addRotation(axis: SIMD3<Float>, degrees: Float) -> CommandResultCode {
    do {
      guard let session else { return .callbackError }
      try session.perform(.rotate(axis: axis, degrees: degrees), source: .gsc)
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func setScale(_ scale: Float) -> CommandResultCode {
    guard scale > 0, let session else { return .invalidArguments }
    do {
      var transform = session.currentSnapshot().transform
      transform.scale = SIMD3<Float>(repeating: scale)
      try session.perform(.setTransform(transform), source: .gsc)
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func setRenderMode(_ value: String) -> CommandResultCode {
    guard let session else { return .callbackError }
    let mode: RenderMode
    switch value.lowercased() {
      case "tf", "transfer", "transfer_function", "transferfunction", "transferfunction1d":
        mode = .transferFunction1D
      case "tf2d", "transfer_function_2d":
        mode = .transferFunction2D
      case "lighting2d", "transfer_function_2d_lighting":
        mode = .transferFunction2DLighting
      case "lighting", "transfer_function_lighting", "tflighting", "transferfunction1dlighting":
        mode = .transferFunction1DLighting
      case "iso", "isovalue":
        mode = .isoValue
      default:
        return .invalidArguments
    }
    do {
      try session.perform(.setRenderMode(mode), source: .gsc)
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func setRenderMethod(_ index: Int) -> CommandResultCode {
    switch index {
      case 0: return setRenderMode("tf")
      case 1: return setRenderMode("tflighting")
      case 2: return setRenderMode("iso")
      case 3: return setRenderMode("tf2d")
      case 4: return setRenderMode("lighting2d")
      default: return .invalidArguments
    }
  }

  private func setClip(_ args: [CommandArg]) -> CommandResultCode {
    let minValues = SIMD3<Float>(
      clamp(args.float(0)),
      clamp(args.float(2)),
      clamp(args.float(4))
    )
    let maxValues = SIMD3<Float>(
      clamp(args.float(1)),
      clamp(args.float(3)),
      clamp(args.float(5))
    )
    guard minValues.x <= maxValues.x,
          minValues.y <= maxValues.y,
          minValues.z <= maxValues.z else {
      return .invalidArguments
    }
    do {
      guard let session else { return .callbackError }
      try session.perform(
        .setClipping(minimum: minValues, maximum: maxValues),
        source: .gsc
      )
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func setIsoValue(rawValue: Float) -> CommandResultCode {
    guard let parameters = renderingParameters,
          parameters.maxValue > 0,
          let session else {
      return .callbackError
    }
    do {
      let value = clamp(
        rawValue * Float(max(parameters.rangeMax, 1)) / Float(parameters.maxValue)
      )
      try session.perform(.setNormalizedIsoValue(value), source: .gsc)
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func setIsoValue(normalizedValue: Float) -> CommandResultCode {
    do {
      guard let session else { return .callbackError }
      try session.perform(
        .setNormalizedIsoValue(clamp(normalizedValue)),
        source: .gsc
      )
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func loadTransferFunction(filename: String) -> CommandResultCode {
    guard let parameters = renderingParameters else { return .callbackError }
    let url = scriptFileURL(filename: filename, defaultExtension: "tf1d")
    do {
      guard let commandService else { return .callbackError }
      try commandService.loadTransferFunction(channel: parameters.selectedTransferFunctionChannel, from: url)
      return logInfo("Transfer function loaded: \(url.path)")
    } catch {
      logError("Transfer function could not be loaded: \(error.localizedDescription)")
      return .callbackError
    }
  }

  private func saveTransferFunction(filename: String) -> CommandResultCode {
    guard let parameters = renderingParameters else { return .callbackError }
    let url = scriptFileURL(filename: filename, defaultExtension: "tf1d")
    do {
      let accessURL = storedAppModel?.startAccessingDataDirectory()
      defer { storedAppModel?.stopAccessingDataDirectory(accessURL) }
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      guard let commandService else { return .callbackError }
      try commandService.saveTransferFunction(channel: parameters.selectedTransferFunctionChannel,
        to: url, overwrite: true)
      return logInfo("Transfer function saved: \(url.path)")
    } catch {
      logError("Transfer function could not be saved: \(error.localizedDescription)")
      return .callbackError
    }
  }

  private func setTransferFunction(
    channel: Int,
    encodedSamples: String
  ) -> CommandResultCode {
    guard let parameters = renderingParameters,
          let session,
          parameters.transferFunctions.indices.contains(channel),
          let bytes = Data(base64Encoded: encodedSamples),
          bytes.count == parameters.transferFunctions[channel].data.count * 4 else {
      return .invalidArguments
    }

    var samples: [SIMD4<UInt8>] = []
    samples.reserveCapacity(bytes.count / 4)
    var index = bytes.startIndex
    while index < bytes.endIndex {
      samples.append(SIMD4<UInt8>(
        bytes[index],
        bytes[bytes.index(index, offsetBy: 1)],
        bytes[bytes.index(index, offsetBy: 2)],
        bytes[bytes.index(index, offsetBy: 3)]
      ))
      index = bytes.index(index, offsetBy: 4)
    }

    do {
      try session.perform(
        .setTransferFunction(
          BorgVRTransferFunctionSnapshot(channel: channel, samples: samples)
        ),
        source: .gsc
      )
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func setLightDirection(_ args: [CommandArg]) -> CommandResultCode {
    let direction = SIMD3<Float>(args.float(0), args.float(1), args.float(2))
    guard isFinite(direction), simd_length_squared(direction) > 0.000_001 else {
      return .invalidArguments
    }
    do {
      guard let session else { return .callbackError }
      try session.perform(
        .setLighting(direction: direction, ambient: nil, diffuse: nil, specular: nil),
        source: .gsc
      )
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func setLightColor(
    _ keyPath: ReferenceWritableKeyPath<RenderingParameters, SIMD3<Float>>,
    arguments: [CommandArg]
  ) -> CommandResultCode {
    let color = SIMD3<Float>(arguments.float(0), arguments.float(1), arguments.float(2))
    guard isFinite(color),
          color.x >= 0, color.x <= 1,
          color.y >= 0, color.y <= 1,
          color.z >= 0, color.z <= 1 else {
      return .invalidArguments
    }
    do {
      guard let session else { return .callbackError }
      if keyPath == \RenderingParameters.ambientLightColor {
        try session.perform(
          .setLighting(direction: nil, ambient: color, diffuse: nil, specular: nil),
          source: .gsc
        )
      } else if keyPath == \RenderingParameters.diffuseLightColor {
        try session.perform(
          .setLighting(direction: nil, ambient: nil, diffuse: color, specular: nil),
          source: .gsc
        )
      } else {
        try session.perform(
          .setLighting(direction: nil, ambient: nil, diffuse: nil, specular: color),
          source: .gsc
        )
      }
    } catch {
      return .invalidArguments
    }
    return .success
  }

  private func resetLighting() -> CommandResultCode {
    do {
      guard let session else { return .callbackError }
      try session.perform(.reset(.lighting), source: .gsc)
      return .success
    } catch {
      return .callbackError
    }
  }

  private func setAnnotationVisibility(
    objectsHidden: Bool?,
    measurementsHidden: Bool?
  ) -> CommandResultCode {
    do {
      guard let session else { return .callbackError }
      try session.perform(
        .setAnnotationVisibility(
          objects: objectsHidden.map { !$0 },
          measurements: measurementsHidden.map { !$0 }
        ),
        source: .gsc
      )
      return .success
    } catch {
      return .callbackError
    }
  }

  private func addSphereMarker(
    _ args: [CommandArg],
    directional: Bool
  ) -> CommandResultCode {
    let name = markerName(args.string(0))
    let position = SIMD3<Float>(args.float(1), args.float(2), args.float(3))
    let radius = args.float(4)
    let color = SIMD4<Float>(args.float(5), args.float(6), args.float(7), 1)
    guard !name.isEmpty,
          isFinite(position),
          radius.isFinite,
          isFinite(color),
          validColor(color),
          VolumeMarkerRadius.sphereRange.contains(radius) else {
      return .invalidArguments
    }

    let marker: VolumeMarker
    if directional {
      let origin = SIMD3<Float>(args.float(8), args.float(9), args.float(10))
      guard isFinite(origin) else { return .invalidArguments }
      marker = VolumeMarker(
        id: UUID(),
        name: name,
        position: position,
        radius: radius,
        color: color,
        directionOrigin: origin,
        showsDirection: true
      )
    } else {
      marker = VolumeMarker(
        id: UUID(),
        name: name,
        color: color,
        geometry: .sphere(VolumeMarkerPoint(position: position, radius: radius))
      )
    }

    guard performAnnotationCommand(
      .upsertObject(.marker(BorgVRMarkerCommandState(marker)))
    ) == .success else { return .callbackError }
    return logInfo("Marker added: \(name) [\(marker.id.uuidString)]")
  }

  private func addStrokeMarker(_ args: [CommandArg]) -> CommandResultCode {
    let name = markerName(args.string(0))
    let radius = args.float(1)
    let color = SIMD4<Float>(args.float(2), args.float(3), args.float(4), 1)
    let coordinateTokens = args.strings(5)
    guard !name.isEmpty,
          radius.isFinite,
          VolumeMarkerRadius.strokeRange.contains(radius),
          isFinite(color),
          validColor(color),
          !coordinateTokens.isEmpty,
          coordinateTokens.count.isMultiple(of: 3) else {
      return .invalidArguments
    }

    var points: [VolumeMarkerPoint] = []
    points.reserveCapacity(coordinateTokens.count / 3)
    for index in stride(from: 0, to: coordinateTokens.count, by: 3) {
      guard let x = Float(coordinateTokens[index]),
            let y = Float(coordinateTokens[index + 1]),
            let z = Float(coordinateTokens[index + 2]) else {
        return .invalidArguments
      }
      let position = SIMD3<Float>(x, y, z)
      guard isFinite(position) else { return .invalidArguments }
      points.append(VolumeMarkerPoint(position: position, radius: radius))
    }

    guard points.count <= VolumeMarker.maximumInteractiveStrokePointCount else {
      return .invalidArguments
    }
    let marker = VolumeMarker(
      id: UUID(),
      name: name,
      color: color,
      geometry: .stroke(points)
    )
    guard performAnnotationCommand(
      .upsertObject(.marker(BorgVRMarkerCommandState(marker)))
    ) == .success else { return .callbackError }
    return logInfo("Stroke marker added: \(name) [\(marker.id.uuidString)]")
  }

  private func removeMarker(identifier: String) -> CommandResultCode {
    guard let appModel else { return .callbackError }
    let index: Int?
    if let id = UUID(uuidString: identifier) {
      index = appModel.volumeMarkers.firstIndex { $0.id == id }
    } else {
      index = appModel.volumeMarkers.firstIndex {
        $0.name.caseInsensitiveCompare(identifier) == .orderedSame
      }
    }
    guard let index else { return .invalidArguments }
    let marker = appModel.volumeMarkers[index]
    guard performAnnotationCommand(.removeObject(marker.id)) == .success else {
      return .callbackError
    }
    return logInfo("Marker removed: \(marker.name) [\(marker.id.uuidString)]")
  }

  private func clearMarkers() -> CommandResultCode {
    guard let appModel else { return .callbackError }
    for marker in appModel.volumeMarkers {
      guard performAnnotationCommand(.removeObject(marker.id)) == .success else {
        return .callbackError
      }
    }
    return .success
  }

  private func loadMarkers(
    filename: String,
    replacingExisting: Bool
  ) -> CommandResultCode {
    guard let appModel else { return .callbackError }
    let url = scriptFileURL(filename: filename, defaultExtension: "marker")
    do {
      let contents = try VolumeMarkerDocument.decode(
        from: Data(contentsOf: url, options: .mappedIfSafe)
      )
      if let datasetID = appModel.activeDataset?.uniqueId,
         contents.datasetID.caseInsensitiveCompare(datasetID) != .orderedSame {
        logInfo(
          "Marker dataset mismatch: file=\(contents.datasetID), active=\(datasetID); loading as requested."
        )
      }
      appModel.applyLoadedObjects(
        markers: contents.markers,
        meshInstances: contents.meshInstances,
        replacingExisting: replacingExisting
      )
      synchronizeMarkers()
      return logInfo("Markers loaded: \(url.path)")
    } catch {
      logError("Markers could not be loaded: \(error.localizedDescription)")
      return .callbackError
    }
  }

  private func saveMarkers(filename: String) -> CommandResultCode {
    guard let appModel, let datasetID = appModel.activeDataset?.uniqueId else {
      return .callbackError
    }
    let url = scriptFileURL(filename: filename, defaultExtension: "marker")
    do {
      let accessURL = storedAppModel?.startAccessingDataDirectory()
      defer { storedAppModel?.stopAccessingDataDirectory(accessURL) }
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      let data = try VolumeMarkerDocument.encode(
        datasetID: datasetID,
        markers: appModel.volumeMarkers,
        meshInstances: appModel.sceneMeshInstances
      )
      try data.write(to: url, options: .atomic)
      return logInfo("Markers saved: \(url.path)")
    } catch {
      logError("Markers could not be saved: \(error.localizedDescription)")
      return .callbackError
    }
  }

  private func setSphereMarker(_ args: [CommandArg]) -> CommandResultCode {
    guard let id = UUID(uuidString: args.string(0)) else { return .invalidArguments }
    let name = markerName(args.string(1))
    let position = SIMD3<Float>(args.float(2), args.float(3), args.float(4))
    let radius = args.float(5)
    let color = SIMD4<Float>(args.float(6), args.float(7), args.float(8), args.float(9))
    let showsDirection = args.bool(10)
    let origin = SIMD3<Float>(args.float(11), args.float(12), args.float(13))
    let state = BorgVRMarkerCommandState(
      id: id,
      name: name,
      kind: .sphere,
      color: color,
      points: [
        BorgVRMarkerPointCommandState(position: position, radius: radius)
      ],
      directionOrigin: showsDirection ? origin : nil,
      showsDirection: showsDirection
    )
    return performAnnotationCommand(.upsertObject(.marker(state)))
  }

  private func setStrokeMarker(_ args: [CommandArg]) -> CommandResultCode {
    guard let id = UUID(uuidString: args.string(0)) else { return .invalidArguments }
    let tokens = args.strings(6)
    guard !tokens.isEmpty,
          tokens.count.isMultiple(of: 4),
          tokens.count / 4 <= VolumeMarker.maximumInteractiveStrokePointCount else {
      return .invalidArguments
    }
    var points: [BorgVRMarkerPointCommandState] = []
    points.reserveCapacity(tokens.count / 4)
    for index in stride(from: 0, to: tokens.count, by: 4) {
      guard let x = Float(tokens[index]),
            let y = Float(tokens[index + 1]),
            let z = Float(tokens[index + 2]),
            let radius = Float(tokens[index + 3]) else {
        return .invalidArguments
      }
      points.append(BorgVRMarkerPointCommandState(
        position: SIMD3<Float>(x, y, z),
        radius: radius
      ))
    }
    let state = BorgVRMarkerCommandState(
      id: id,
      name: markerName(args.string(1)),
      kind: .stroke,
      color: SIMD4<Float>(args.float(2), args.float(3), args.float(4), args.float(5)),
      points: points,
      directionOrigin: nil,
      showsDirection: false
    )
    return performAnnotationCommand(.upsertObject(.marker(state)))
  }

  private func setMeshInstance(_ args: [CommandArg]) -> CommandResultCode {
    guard let id = UUID(uuidString: args.string(0)),
          let assetID = UUID(uuidString: args.string(1)) else {
      return .invalidArguments
    }
    let state = BorgVRMeshInstanceCommandState(
      id: id,
      assetID: assetID,
      name: args.string(2),
      translationMeters: SIMD3<Float>(args.float(3), args.float(4), args.float(5)),
      rotation: SIMD4<Float>(args.float(6), args.float(7), args.float(8), args.float(9)),
      scale: SIMD3<Float>(args.float(10), args.float(11), args.float(12)),
      isVisible: args.bool(13)
    )
    return performAnnotationCommand(.upsertObject(.mesh(state)))
  }

  private func removeObject(identifier: String) -> CommandResultCode {
    guard let appModel else { return .callbackError }
    let id = UUID(uuidString: identifier)
      ?? appModel.volumeMarkers.first(where: {
        $0.name.caseInsensitiveCompare(identifier) == .orderedSame
      })?.id
      ?? appModel.sceneMeshInstances.first(where: {
        $0.name.caseInsensitiveCompare(identifier) == .orderedSame
      })?.id
    guard let id else { return .invalidArguments }
    return performAnnotationCommand(.removeObject(id))
  }

  private func measurementFile(_ filename: String, save: Bool, replace: Bool = true) -> CommandResultCode {
    guard let appModel, let datasetID = appModel.activeDataset?.uniqueId,
          appModel.activeDatasetMetadata != nil else { return .callbackError }
    let url = scriptFileURL(filename: filename, defaultExtension: BorgVRMeasurementFormat.fileExtension)
    let accessURL = storedAppModel?.startAccessingDataDirectory()
    defer { storedAppModel?.stopAccessingDataDirectory(accessURL) }
    do {
      if save {
        let data = try VolumeMeasurementDocument.encode(
          datasetID: datasetID, measurements: appModel.volumeMeasurements
        )
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return logInfo("Measurements saved: \(url.path)")
      }
      let contents = try VolumeMeasurementDocument.decode(from: Data(contentsOf: url, options: .mappedIfSafe))
      if contents.datasetID.caseInsensitiveCompare(datasetID) != .orderedSame {
        logInfo("Measurement dataset mismatch: file=\(contents.datasetID), active=\(datasetID); loading as requested.")
      }
      appModel.applyLoadedMeasurements(contents.measurements, replacingExisting: replace)
      session?.commitExternalMutation(source: .gsc, domain: .measurements)
      sharePlay?.synchronizeMeasurements(immediately: true)
      return logInfo("Measurements loaded: \(url.path)")
    } catch {
      logError("Measurement file \(url.path): \(error.localizedDescription)")
      return .callbackError
    }
  }

  private func setMeasurement(_ args: [CommandArg]) -> CommandResultCode {
    guard let id = UUID(uuidString: args.string(0)),
          let kind = VolumeMeasurementKind(rawValue: args.string(1)) else {
      return .invalidArguments
    }
    let tokens = args.strings(3)
    guard tokens.count.isMultiple(of: 4),
          tokens.count / 4 <= BorgVRMeasurementFormat.maximumPointCount else {
      return .invalidArguments
    }
    var points: [BorgVRMeasurementPointCommandState] = []
    points.reserveCapacity(tokens.count / 4)
    for index in stride(from: 0, to: tokens.count, by: 4) {
      guard let pointID = UUID(uuidString: tokens[index]),
            let x = Float(tokens[index + 1]),
            let y = Float(tokens[index + 2]),
            let z = Float(tokens[index + 3]) else {
        return .invalidArguments
      }
      points.append(BorgVRMeasurementPointCommandState(
        id: pointID,
        position: SIMD3<Float>(x, y, z)
      ))
    }
    let state = BorgVRMeasurementCommandState(
      id: id,
      name: args.string(2),
      kind: kind,
      points: points
    )
    return performAnnotationCommand(.upsertMeasurement(state))
  }

  private func removeMeasurement(identifier: String) -> CommandResultCode {
    guard let appModel else { return .callbackError }
    let id = UUID(uuidString: identifier)
      ?? appModel.volumeMeasurements.first(where: {
        $0.name.caseInsensitiveCompare(identifier) == .orderedSame
      })?.id
    guard let id else { return .invalidArguments }
    return performAnnotationCommand(.removeMeasurement(id))
  }

  private func performAnnotationCommand(_ command: BorgVRCommand) -> CommandResultCode {
    guard let session else { return .callbackError }
    do {
      try session.perform(command, source: .gsc)
      return .success
    } catch {
      return .invalidArguments
    }
  }

  private func markerName(_ name: String) -> String {
    String(name.prefix(BorgVRMarkerFormat.maximumNameCharacterCount))
  }

  private func validColor(_ color: SIMD4<Float>) -> Bool {
    color.x >= 0 && color.x <= 1 &&
      color.y >= 0 && color.y <= 1 &&
      color.z >= 0 && color.z <= 1
  }

  private func isFinite(_ value: SIMD3<Float>) -> Bool {
    value.x.isFinite && value.y.isFinite && value.z.isFinite
  }

  private func isFinite(_ value: SIMD4<Float>) -> Bool {
    value.x.isFinite && value.y.isFinite && value.z.isFinite && value.w.isFinite
  }

  private func synchronizeMarkers() {
    session?.commitExternalMutation(source: .gsc, domain: .objects)
    sharePlay?.synchronizeMarkers()
    sharePlay?.flushSynchronization()
  }

  private func setSolidBackground(red: Double, green: Double, blue: Double, alpha: Double) -> CommandResultCode {
    guard let commandService else { return .callbackError }
    var value = commandService.background()
    value.mode = "solid"
    value.primary = [Float(red), Float(green), Float(blue), Float(alpha)]
    return performAutomation { try $0.setBackground(value) }
  }

  private func setBackgroundMode(_ mode: String) -> CommandResultCode {
    guard let commandService, let backgroundMode = RenderBackgroundMode(rawValue: mode.lowercased()) else {
      return .invalidArguments
    }
    var value = commandService.background()
    value.mode = backgroundMode.rawValue
    return performAutomation { try $0.setBackground(value) }
  }

  private func setGradientBackground(_ args: [CommandArg]) -> CommandResultCode {
    let value = BorgVRMCPBackgroundState(mode: "gradient",
      primary: [Float(args.double(1)), Float(args.double(2)), Float(args.double(3)), 1],
      secondary: [Float(args.double(4)), Float(args.double(5)), Float(args.double(6)), 1])
    return performAutomation { try $0.setBackground(value) }
  }

  private func performAutomation(_ action: (BorgVRScreenCommandService) throws -> Void) -> CommandResultCode {
    guard let commandService else { return .callbackError }
    let access = storedAppModel?.startAccessingDataDirectory()
    defer { storedAppModel?.stopAccessingDataDirectory(access) }
    do { try action(commandService); return .success }
    catch { logError(error.localizedDescription); return .callbackError }
  }

  private func logFPS() -> CommandResultCode {
    guard let timer = appModel?.timer else {
      logError("FPS timer is not available.")
      return .callbackError
    }

    guard timer.hasCompleteMeasurementWindow else {
      return .waitingNoop
    }

    let model = appModel
    return logInfo(
      String(
        format: "FPS window=%.2fs measured=%.2fs last=%.2f avg=%.2f smooth=%.2f min=%.2f max=%.2f frames=%llu brickReadbacks=%llu missing=%d emptyReadbacks=%llu",
        timer.historyDuration,
        timer.measurementDuration,
        timer.lastFPS,
        timer.averageFPS,
        timer.smoothedFPS,
        timer.minFPS,
        timer.maxFPS,
        timer.renderedFrameCount,
        model?.brickReadbackCount ?? 0,
        model?.lastMissingBrickCount ?? 0,
        model?.consecutiveEmptyBrickReadbacks ?? 0
      )
    )
  }

  private func setDisplaySyncEnabled(_ enabled: Bool) -> CommandResultCode {
    guard let appModel else {
      return .callbackError
    }

    appModel.setRenderDisplaySyncEnabled(enabled)
    return logInfo(enabled ? "Display Sync eingeschaltet" : "Display Sync ausgeschaltet")
  }

  private func restoreRenderDisplaySync() {
    guard let initialRenderDisplaySyncEnabled else { return }
    self.initialRenderDisplaySyncEnabled = nil
    appModel?.setRenderDisplaySyncEnabled(initialRenderDisplaySyncEnabled)
  }

  private func logGPUInfo(includeFamilies: Bool) -> CommandResultCode {
    guard let device = MTLCreateSystemDefaultDevice() else {
      logError("No Metal device available.")
      return .callbackError
    }

    logInfo("Metal device: \(device.name)")
    logInfo("Metal registryID: \(device.registryID)")
    logInfo("Metal lowPower: \(device.isLowPower)")
    logInfo("Metal headless: \(device.isHeadless)")
    logInfo("Metal removable: \(device.isRemovable)")
    logInfo("Metal unifiedMemory: \(device.hasUnifiedMemory)")
    logInfo("Metal recommendedMaxWorkingSetSize: \(device.recommendedMaxWorkingSetSize) bytes")
    logInfo(
      "Metal maxThreadsPerThreadgroup: \(device.maxThreadsPerThreadgroup.width)x\(device.maxThreadsPerThreadgroup.height)x\(device.maxThreadsPerThreadgroup.depth)"
    )

    if includeFamilies {
      let families: [(String, MTLGPUFamily)] = [
        ("common1", .common1),
        ("common2", .common2),
        ("common3", .common3),
        ("mac2", .mac2),
        ("apple1", .apple1),
        ("apple2", .apple2),
        ("apple3", .apple3),
        ("apple4", .apple4),
        ("apple5", .apple5),
        ("apple6", .apple6),
        ("apple7", .apple7),
        ("apple8", .apple8),
        ("apple9", .apple9)
      ]
      let supported = families
        .filter { device.supportsFamily($0.1) }
        .map(\.0)
        .joined(separator: ", ")
      logInfo("Metal supportedFamilies: \(supported.isEmpty ? "none" : supported)")
    }

    return .success
  }

  private func waitFrames(_ count: Int) -> CommandResultCode {
    guard count >= 0 else { return .invalidArguments }
    let current = appModel?.timer?.renderedFrameCount ?? 0
    if let target = pendingWaitFrameTarget {
      if current >= target {
        pendingWaitFrameTarget = nil
        return .success
      }
      return .waitingNoop
    }

    pendingWaitFrameTarget = current + UInt64(count)
    return count == 0 ? .success : .waitingNoop
  }

  private func waitLoaded(requiredEmptyReadbacks: Int) -> CommandResultCode {
    guard requiredEmptyReadbacks >= 0 else { return .invalidArguments }
    guard let appModel, appModel.activeDataset != nil else { return .callbackError }
    let datasetKey = appModel.activeDatasetRenderKey

    if appModel.rendererFailedActiveDataset {
      clearPendingWaitLoaded()
      logError("Renderer could not load the active dataset.")
      return .callbackError
    }

    guard appModel.rendererHasActiveDataset else {
      return .waitingNoop
    }

    if pendingWaitLoadedDatasetKey != datasetKey {
      pendingWaitLoadedDatasetKey = datasetKey
      pendingWaitLoadedStartReadback = nil
      pendingWaitLoadedFrameTarget = nil
    }

    if let startReadback = pendingWaitLoadedStartReadback {
      if appModel.brickReadbackCount > startReadback &&
          appModel.consecutiveEmptyBrickReadbacks >= pendingWaitLoadedRequiredEmptyReadbacks {
        if pendingWaitLoadedFrameTarget == nil {
          pendingWaitLoadedFrameTarget = appModel.completedRenderFrameCount + 1
          return .waitingNoop
        }

        if let frameTarget = pendingWaitLoadedFrameTarget,
           appModel.completedRenderFrameCount >= frameTarget,
           appModel.lastCompletedFrameDatasetKey == datasetKey {
          clearPendingWaitLoaded()
          logInfo(
            "Dataset loaded: \(appModel.consecutiveEmptyBrickReadbacks) empty hash table readbacks, last request \(appModel.lastMissingBrickCount) bricks"
          )
          return .success
        }
      }
      return .waitingNoop
    }

    pendingWaitLoadedRequiredEmptyReadbacks = UInt64(max(1, requiredEmptyReadbacks))
    pendingWaitLoadedStartReadback = appModel.brickReadbackCount
    pendingWaitLoadedFrameTarget = nil
    return .waitingNoop
  }

  private func clearPendingWaitLoaded() {
    pendingWaitLoadedStartReadback = nil
    pendingWaitLoadedFrameTarget = nil
    pendingWaitLoadedDatasetKey = nil
  }

  private func synchronizeState() {
    sharePlay?.synchronize(kind: .stateOnly)
  }

  private func scriptOutputBaseURL() -> URL {
    if let dataset = appModel?.activeDataset, dataset.source == .local {
      return URL(fileURLWithPath: dataset.identifier).deletingLastPathComponent()
    }
    return storedAppModel?.resolvedDataDirectoryURL() ?? FileManager.default.homeDirectoryForCurrentUser
  }

  private func outputDirectoryURL() -> URL {
    let base = scriptOutputBaseURL()
    guard !outputSubdirectory.isEmpty else { return base }
    return base.appendingPathComponent(outputSubdirectory, isDirectory: true)
  }

  private func screenshotURL(filename: String?, extension fileExtension: String) -> URL {
    if let filename, !filename.isEmpty {
      return scriptFileURL(filename: filename, defaultExtension: fileExtension)
    }

    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    return outputDirectoryURL()
      .appendingPathComponent("BorgVR-\(formatter.string(from: Date()))")
      .appendingPathExtension(fileExtension)
  }

  private func scriptFileURL(filename: String, defaultExtension: String) -> URL {
    var url = NSString(string: filename).isAbsolutePath
      ? URL(fileURLWithPath: filename) : outputDirectoryURL().appendingPathComponent(filename)
    if url.pathExtension.isEmpty {
      url.appendPathExtension(defaultExtension)
    }
    return url
  }

  private func setLogFile(_ filename: String) -> CommandResultCode {
    let url = scriptFileURL(filename: filename, defaultExtension: "log")
    do {
      storedAppModel?.stopAccessingDataDirectory(logFileAccessURL)
      logFileAccessURL = storedAppModel?.startAccessingDataDirectory()
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data().write(to: url, options: .atomic)
      logFileURL = url
      return logInfo("Logdatei: \(url.path)")
    } catch {
      logError("Log file could not be opened: \(error.localizedDescription)")
      return .callbackError
    }
  }

  private func clearLogFile() -> CommandResultCode {
    guard let logFileURL else { return .success }
    do {
      try Data().write(to: logFileURL, options: .atomic)
      return .success
    } catch {
      logError("Log file could not be cleared: \(error.localizedDescription)")
      return .callbackError
    }
  }

  @discardableResult
  private func logInfo(_ message: String) -> CommandResultCode {
    appModel?.logger.info(message)
    appendScriptLog(level: .info, message: message)
    appendToLogFile(message)
    return .success
  }

  private func logError(_ message: String) {
    appModel?.logger.error(message)
    appendScriptLog(level: .error, message: message)
    appendToLogFile("[ERROR] \(message)")
  }

  private func appendScriptLog(level: LogLevel, message: String) {
    let levelName: String
    switch level {
      case .dev: levelName = "DEV"
      case .progress: levelName = "PROGRESS"
      case .info: levelName = "INFO"
      case .warning: levelName = "WARNING"
      case .error: levelName = "ERROR"
    }
    if !scriptLogText.isEmpty {
      scriptLogText.append("\n")
    }
    scriptLogText.append("[\(levelName)] \(message)")
  }

  func clearScriptExecutionLog() {
    scriptLogText = ""
  }

  private func appendToLogFile(_ message: String) {
    guard let logFileURL,
          let data = (message + "\n").data(using: .utf8),
          let fileHandle = try? FileHandle(forWritingTo: logFileURL) else {
      return
    }
    defer { try? fileHandle.close() }
    _ = try? fileHandle.seekToEnd()
    try? fileHandle.write(contentsOf: data)
  }

  private func clamp(_ value: Float, _ lowerBound: Float = 0, _ upperBound: Float = 1) -> Float {
    min(upperBound, max(lowerBound, value))
  }

  private func clamp(_ value: Double, _ lowerBound: Double = 0, _ upperBound: Double = 1) -> Double {
    min(upperBound, max(lowerBound, value))
  }
}

private final class ScriptExecutionLogger: LoggerBase, @unchecked Sendable {
  private let destination: LoggerBase
  private let onMessage: @Sendable (LogLevel, String) -> Void
  private let onProgress: @Sendable (String, Double) -> Void
  private let filter = LogLevelFilter(minimumLevel: .dev)

  init(
    destination: LoggerBase,
    onMessage: @escaping @Sendable (LogLevel, String) -> Void,
    onProgress: @escaping @Sendable (String, Double) -> Void
  ) {
    self.destination = destination
    self.onMessage = onMessage
    self.onProgress = onProgress
  }

  func dev(_ message: String) {
    destination.dev(message)
    emit(.dev, message)
  }

  func info(_ message: String) {
    destination.info(message)
    emit(.info, message)
  }

  func warning(_ message: String) {
    destination.warning(message)
    emit(.warning, message)
  }

  func error(_ message: String) {
    destination.error(message)
    emit(.error, message)
  }

  func progress(_ message: String, _ progress: Double) {
    destination.progress(message, progress)
    guard shouldEmit(.progress) else { return }
    onProgress(message, progress)
  }

  func setMinimumLogLevel(_ level: LogLevel) {
    filter.setMinimumLevel(level)
    destination.setMinimumLogLevel(level)
  }

  private func emit(_ level: LogLevel, _ message: String) {
    guard shouldEmit(level) else { return }
    onMessage(level, message)
  }

  private func shouldEmit(_ level: LogLevel) -> Bool {
    filter.allows(level)
  }
}

extension Array where Element == CommandArg {
  var restString: String {
    guard case let .strings(values) = self.first else { return "" }
    return values.joined(separator: " ")
  }

  func int(_ index: Int) -> Int {
    guard case let .int(value) = self[index] else { return 0 }
    return value
  }

  func float(_ index: Int) -> Float {
    guard case let .float(value) = self[index] else { return 0 }
    return value
  }

  func double(_ index: Int) -> Double {
    guard case let .double(value) = self[index] else { return 0 }
    return value
  }

  func bool(_ index: Int) -> Bool {
    guard case let .bool(value) = self[index] else { return false }
    return value
  }

  func string(_ index: Int) -> String {
    guard case let .string(value) = self[index] else { return "" }
    return value
  }

  func strings(_ index: Int) -> [String] {
    guard case let .strings(values) = self[index] else { return [] }
    return values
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
