import Foundation

struct BorgVRServerConfiguration {
  var dataDirectory: String
  var port: Int
  var maxBricksPerGetRequest: Int
  var authSecret: String = ""
  var applicationVersion: String = WebAssetProvider.applicationVersion
  var startDatasetServer: Bool = true
  var enableWebServer: Bool = false
  var webPort: Int = 8080
  var useWebServerTLS: Bool = true
  var webServerCertificateData: Data = Data()
  var webServerCertificatePassword: String = ""
}

enum BorgVRServiceStatus: Equatable {
  case stopped, starting, running, failed(String)
}

struct BorgVRServerState {
  var isDatasetServerRunning: Bool
  var isRunning: Bool { isDatasetServerRunning || isWebServerRunning }
  var datasets: [DatasetInfo]
  var port: Int
  var serverError: String?
  var isWebServerRunning: Bool
  var webPort: Int
  var webServerUsesTLS: Bool
  var webServerError: String?
}

final class BorgVRServerHost {
  private var server: TCPServer?
  private var webServer: HTTPWebServer?
  private let logger: LoggerBase?
  private var catalogFingerprint = Set<String>()
  private var startGeneration = UUID()
  private let lock = NSRecursiveLock()

  var state: BorgVRServerState { lock.withLock { storedState } }

  private var storedState = BorgVRServerState(
    isDatasetServerRunning: false,
    datasets: [],
    port: StoredServerDefaults.port,
    serverError: nil,
    isWebServerRunning: false,
    webPort: StoredServerDefaults.webPort,
    webServerUsesTLS: StoredServerDefaults.useWebServerTLS,
    webServerError: nil
  )

  init(logger: LoggerBase? = nil) {
    self.logger = logger
  }

  @discardableResult
  func start(
    configuration: BorgVRServerConfiguration,
    additionalDatasets: [DatasetInfo] = [],
    additionalMeshFiles: [MeshFileInfo] = [],
    includeScannedDatasets: Bool = true
  ) async -> BorgVRServerState {
    guard !Task.isCancelled else { return state }
    let (generation, catalog, newServer, newWebServer, serverPort, webPort) = lock.withLock {
      stop()
      let generation = startGeneration

      let catalog = loadCatalog(
        configuration: configuration,
        additionalDatasets: additionalDatasets,
        additionalMeshFiles: additionalMeshFiles,
        includeScannedDatasets: includeScannedDatasets,
        scanLogger: logger
      )
      logger?.info(
        "Server catalog contains \(catalog.datasets.count) datasets, "
          + "\(catalog.transferFunctions.count) transfer functions, and "
          + "\(catalog.markerFiles.count) marker files, "
          + "\(catalog.measurementFiles.count) measurement files, and "
          + "\(catalog.meshFiles.count) meshes."
      )

      let serverPort = UInt16(clamping: configuration.port)
      let newServer = TCPServer(
        port: serverPort,
        maxBricksPerGetRequest: configuration.maxBricksPerGetRequest,
        logger: logger,
        datasets: catalog.datasets,
        transferFunctions: catalog.transferFunctions,
        markerFiles: catalog.markerFiles,
        measurementFiles: catalog.measurementFiles,
        meshFiles: catalog.meshFiles,
        authSecret: configuration.authSecret
      )
      if configuration.startDatasetServer {
        newServer.start()
      }

      let webPort = effectiveWebPort(configuration: configuration, serverPort: serverPort)
      let newWebServer: HTTPWebServer?
      if configuration.enableWebServer {
        let server = HTTPWebServer(
          port: webPort,
          datasetServer: newServer,
          logger: logger,
          applicationVersion: configuration.applicationVersion,
          authSecret: configuration.authSecret,
          useTLS: configuration.useWebServerTLS,
          tlsCertificateData: configuration.webServerCertificateData,
          tlsCertificatePassword: configuration.webServerCertificatePassword
        )
        server.start()
        newWebServer = server
      } else {
        newWebServer = nil
      }

      server = newServer
      webServer = newWebServer
      return (generation, catalog, newServer, newWebServer, serverPort, webPort)
    }
    if configuration.startDatasetServer { _ = await newServer.waitUntilReady() }
    if let newWebServer { _ = await newWebServer.waitUntilReady() }
    return lock.withLock {
      guard generation == startGeneration else { return storedState }
      catalogFingerprint = fingerprint(for: catalog)
      storedState = BorgVRServerState(
        isDatasetServerRunning: newServer.isRunning,
        datasets: catalog.datasets,
        port: Int(serverPort),
        serverError: newServer.lastError,
        isWebServerRunning: newWebServer?.isRunning ?? false,
        webPort: Int(webPort),
        webServerUsesTLS: configuration.useWebServerTLS,
        webServerError: newWebServer?.lastError
      )
      return storedState
    }
  }

  @discardableResult
  func refreshCatalog(
    configuration: BorgVRServerConfiguration,
    additionalDatasets: [DatasetInfo] = [],
    additionalMeshFiles: [MeshFileInfo] = [],
    includeScannedDatasets: Bool = true
  ) -> Bool {
    lock.withLock {
      guard let server else { return false }

      let catalog = loadCatalog(
        configuration: configuration,
        additionalDatasets: additionalDatasets,
        additionalMeshFiles: additionalMeshFiles,
        includeScannedDatasets: includeScannedDatasets,
        scanLogger: nil
      )
      let refreshedFingerprint = fingerprint(for: catalog)
      guard refreshedFingerprint != catalogFingerprint else { return false }

      server.updateCatalog(
        datasets: catalog.datasets,
        transferFunctions: catalog.transferFunctions,
        markerFiles: catalog.markerFiles,
        measurementFiles: catalog.measurementFiles,
        meshFiles: catalog.meshFiles
      )
      catalogFingerprint = refreshedFingerprint
      storedState.datasets = catalog.datasets
      return true
    }
  }

  func stop() {
    lock.withLock {
      startGeneration = UUID()
      webServer?.stop()
      webServer = nil
      server?.stop()
      server = nil
      catalogFingerprint.removeAll()
      storedState = BorgVRServerState(
        isDatasetServerRunning: false,
        datasets: [],
        port: storedState.port,
        serverError: nil,
        isWebServerRunning: false,
        webPort: storedState.webPort,
        webServerUsesTLS: storedState.webServerUsesTLS,
        webServerError: nil
      )
    }
  }

  private func mergedDatasets(_ scannedDatasets: [DatasetInfo], additionalDatasets: [DatasetInfo])
    -> [DatasetInfo]
  {
    var datasets = scannedDatasets
    var knownIDs = Set(scannedDatasets.map(\.id))

    for dataset in additionalDatasets where !knownIDs.contains(dataset.id) {
      datasets.append(dataset)
      knownIDs.insert(dataset.id)
    }

    return datasets
  }

  private func mergedTransferFunctions(
    _ scannedTransferFunctions: [TransferFunctionInfo],
    additionalTransferFunctions: [TransferFunctionInfo]
  ) -> [TransferFunctionInfo] {
    var transferFunctions = scannedTransferFunctions
    var knownIDs = Set(scannedTransferFunctions.map(\.id))

    for transferFunction in additionalTransferFunctions
    where !knownIDs.contains(transferFunction.id) {
      transferFunctions.append(transferFunction)
      knownIDs.insert(transferFunction.id)
    }

    return transferFunctions
  }

  private func mergedMeshFiles(
    _ scannedMeshFiles: [MeshFileInfo],
    additionalMeshFiles: [MeshFileInfo]
  ) -> [MeshFileInfo] {
    var meshFiles = scannedMeshFiles
    var knownIDs = Set(scannedMeshFiles.map(\.id))

    for meshFile in additionalMeshFiles where !knownIDs.contains(meshFile.id) {
      meshFiles.append(meshFile)
      knownIDs.insert(meshFile.id)
    }

    return meshFiles
  }

  private func loadCatalog(
    configuration: BorgVRServerConfiguration,
    additionalDatasets: [DatasetInfo],
    additionalMeshFiles: [MeshFileInfo],
    includeScannedDatasets: Bool,
    scanLogger: LoggerBase?
  ) -> ServerCatalog {
    let scannedDatasets: [DatasetInfo]
    let scannedTransferFunctions: [TransferFunctionInfo]
    let scannedMarkerFiles: [MarkerFileInfo]
    let scannedMeasurementFiles: [MeasurementFileInfo]
    let scannedMeshFiles: [MeshFileInfo]
    if includeScannedDatasets {
      let scanner = DatasetScanner(directory: configuration.dataDirectory, logger: scanLogger)
      scanner.loadDatasets()
      scannedDatasets = scanner.getDatasets()
      scannedTransferFunctions = scanner.getTransferFunctions()
      scannedMarkerFiles = scanner.getMarkerFiles()
      scannedMeasurementFiles = scanner.getMeasurementFiles()
      scannedMeshFiles = scanner.getMeshFiles()
    } else {
      scannedDatasets = []
      scannedTransferFunctions = []
      scannedMarkerFiles = []
      scannedMeasurementFiles = []
      scannedMeshFiles = []
    }

    return ServerCatalog(
      datasets: mergedDatasets(scannedDatasets, additionalDatasets: additionalDatasets),
      transferFunctions: mergedTransferFunctions(
        scannedTransferFunctions,
        additionalTransferFunctions: DatasetScanner.bundledTransferFunctions(logger: scanLogger)
      ),
      markerFiles: scannedMarkerFiles,
      measurementFiles: scannedMeasurementFiles,
      meshFiles: mergedMeshFiles(
        scannedMeshFiles,
        additionalMeshFiles: additionalMeshFiles
      )
    )
  }

  private func fingerprint(for catalog: ServerCatalog) -> Set<String> {
    Set(
      catalog.datasets.map {
        "dataset|\($0.id)|\($0.filename)|\($0.datasetDescription)|\(fileFingerprint(at: $0.filename))"
      }
    )
    .union(
      catalog.transferFunctions.map {
        "transfer-function|\($0.id)|\($0.filename)|\($0.transferFunctionDescription)|\($0.byteCount)"
      }
    )
    .union(
      catalog.markerFiles.map {
        "marker|\($0.id)|\($0.filename)|\($0.datasetID)|\($0.markerDescription)|\($0.byteCount)"
      }
    )
    .union(
      catalog.measurementFiles.map {
        "measurement|\($0.id)|\($0.filename)|\($0.datasetID)|\($0.measurementDescription)|\($0.byteCount)"
      }
    )
    .union(
      catalog.meshFiles.map {
        "mesh|\($0.id.uuidString)|\($0.filename)|\($0.name)|\($0.byteCount)"
      })
  }

  private func fileFingerprint(at path: String) -> String {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
      return "missing"
    }
    let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    let modificationDate =
      (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
    return "\(size)|\(modificationDate)"
  }

  private func effectiveWebPort(configuration: BorgVRServerConfiguration, serverPort: UInt16)
    -> UInt16
  {
    var webPort = UInt16(clamping: configuration.webPort)
    if configuration.startDatasetServer, webPort == serverPort {
      webPort = serverPort == UInt16.max ? 1 : serverPort + 1
      logger?.warning(
        "WebGPU web server port matches the dataset server port. Using \(webPort) instead.")
    }
    return webPort
  }
}

private struct ServerCatalog {
  let datasets: [DatasetInfo]
  let transferFunctions: [TransferFunctionInfo]
  let markerFiles: [MarkerFileInfo]
  let measurementFiles: [MeasurementFileInfo]
  let meshFiles: [MeshFileInfo]
}

private enum StoredServerDefaults {
  static let port = BorgVRSharedDefaults.datasetServerPort
  static let webPort = 8080
  static let useWebServerTLS = true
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
