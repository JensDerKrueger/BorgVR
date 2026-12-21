import Foundation
import Combine

public struct VoiceAgentContext: Hashable, Codable {
  public let datasetID: String
  public let openingID: UUID
  public let editStateID: UUID?

  public static func diagnostic(_ context: Self?) -> String {
    guard let context else { return "none" }
    return "{dataset=\(context.datasetID) opening=\(context.openingID) edit=\(context.editStateID?.uuidString ?? "none")}"
  }

  public func hasSameOpening(as other: VoiceAgentContext) -> Bool {
    datasetID == other.datasetID && openingID == other.openingID
  }

  public init(datasetID: String, openingID: UUID, editStateID: UUID?) {
    self.datasetID = datasetID
    self.openingID = openingID
    self.editStateID = editStateID
  }
}

public struct VoiceAgentFileSelection: Identifiable, Equatable {
  public let id = UUID()
  public let title: String
  public let kind: Kind
  public enum Kind { case file, folder, visualization }

  public init(title: String, kind: Kind) {
    self.title = title
    self.kind = kind
  }
}

public struct VoiceAgentImportStatus: Equatable {
  public enum Phase: String { case running, cancelling, completed, cancelled, failed }
  public let id: UUID
  public let filename: String
  public var phase: Phase
  public var progress: Double
  public var detail: String? = nil
  public var fileSelection: VoiceAgentFileSelection? = nil
  public var active: Bool { phase == .running || phase == .cancelling }

  public init(
    id: UUID,
    filename: String,
    phase: Phase,
    progress: Double,
    detail: String? = nil,
    fileSelection: VoiceAgentFileSelection? = nil
  ) {
    self.id = id
    self.filename = filename
    self.phase = phase
    self.progress = progress
    self.detail = detail
    self.fileSelection = fileSelection
  }
}

public struct VoiceAgentApplicationChange {
  public enum Phase { case began, committed, failed }
  public let id: UUID
  public let domain: String
  public let phase: Phase
  public let origin: String

  public init(id: UUID, domain: String, phase: Phase, origin: String) {
    self.id = id
    self.domain = domain
    self.phase = phase
    self.origin = origin
  }
}

public struct VoiceAgentAnnotationDeletion: Identifiable {
  public let id: UUID
  public let scope: String
  public let markerCount: Int
  public let measurementCount: Int

  public init(id: UUID, scope: String, markerCount: Int, measurementCount: Int) {
    self.id = id
    self.scope = scope
    self.markerCount = markerCount
    self.measurementCount = measurementCount
  }
}

public struct VoiceAgentEditStateDeletion: Identifiable {
  public let id: UUID
  public let stateID: UUID
  public let name: String

  public init(id: UUID, stateID: UUID, name: String) {
    self.id = id
    self.stateID = stateID
    self.name = name
  }
}

public struct VoiceAgentVolumeEdit: Identifiable {
  public let id: UUID
  public let erase: Bool
  public let sampleCount: Int
  public let boundsMinimumMeters: SIMD3<Double>
  public let boundsMaximumMeters: SIMD3<Double>
  public let channels: [Int]

  public init(
    id: UUID,
    erase: Bool,
    sampleCount: Int,
    boundsMinimumMeters: SIMD3<Double>,
    boundsMaximumMeters: SIMD3<Double>,
    channels: [Int]
  ) {
    self.id = id
    self.erase = erase
    self.sampleCount = sampleCount
    self.boundsMinimumMeters = boundsMinimumMeters
    self.boundsMaximumMeters = boundsMaximumMeters
    self.channels = channels
  }
}

public enum VoiceAgentVolumeBrickStatus: Equatable {
  case pending(Int), ready
}

/// The optional assistant depends only on this application-facing contract.
public struct VoiceVolumeCapture: Sendable {
  public typealias Reader = @Sendable ([Range<Int>]) throws -> [UInt16]
  public struct Point: Identifiable, Sendable {
    public let id: String
    let name: String
    let position: SIMD3<Double>
    public init(id: String, name: String, position: SIMD3<Float>) {
      self.id = id
      self.name = name
      self.position = SIMD3<Double>(position)
    }
  }
  let points: [Point]
  let dimensions: [Int]
  let view: Data
  let read: Reader?

  public init(points: [Point], dimensions: [Int], view: Data, read: Reader?) {
    self.points = points
    self.dimensions = dimensions
    self.view = view
    self.read = read
  }
}

@MainActor
public protocol VoiceAgentApplicationBridge: AnyObject {
  func captureVolume() throws -> VoiceVolumeCapture
  func restoreVolumeView(_ data: Data) throws
  // No dataset is a valid application context, not an unavailable assistant.
  var context: VoiceAgentContext? { get }
  var applicationDatasetContext: VoiceAgentContext? { get }
  /// Unlike the live edit lease, the unmodified original has no persistent edit ID.
  var persistentEditStateID: UUID? { get }
  var rendererReady: Bool { get }
  var datasetID: String? { get }
  var hasTransferFunctions: Bool { get }
  var features: VoiceAgentFeatures { get }
  var toolDefinitions: [[String: Any]] { get }
  var importUpdates: AnyPublisher<VoiceAgentImportStatus?, Never> { get }
  func cancelImport(id: UUID)
  func resolveImportFileSelection(id: UUID, url: URL?)
  var changes: AnyPublisher<VoiceAgentApplicationChange, Never> { get }
  func stateSnapshot() throws -> [String: Any]
  func capturePreviewFrame(maxWidth: Int, previous: (any AssistantPreviewFrame)?) async throws -> (any AssistantPreviewFrame)?
  func decodePreviewFrame(_ png: Data) -> (any AssistantPreviewFrame)?
  func executeTool(name: String, arguments: [String: Any], validateContext: @escaping () throws -> Void) async throws -> [String: Any]
  func executeFileTool(name: String, arguments: [String: Any], select: (VoiceAgentFileSelection) async -> URL?,
                       validateContext: @escaping () throws -> Void, willCommit: () -> Void) async throws -> [String: Any]
  func prepareAnnotationDeletion(scope: String, targetID: String?) throws -> VoiceAgentAnnotationDeletion?
  func executeAnnotationDeletion(_ confirmation: VoiceAgentAnnotationDeletion,
                                validateContext: @escaping () throws -> Void) async throws -> [String: Any]
  func prepareEditStateDeletion(id: UUID) -> VoiceAgentEditStateDeletion?
  func executeEditStateDeletion(_ confirmation: VoiceAgentEditStateDeletion,
                                validateContext: @escaping () throws -> Void) async throws -> [String: Any]
  func prepareVolumeEdit(arguments: [String: Any]) throws -> VoiceAgentVolumeEdit
  func executeVolumeEdit(_ confirmation: VoiceAgentVolumeEdit,
                         validateContext: @escaping () throws -> Void) async throws -> [String: Any]
  func volumeBrickStatus() -> VoiceAgentVolumeBrickStatus?
  func openDataset(id: String, validateContext: @escaping () throws -> Void,
                   validateRequest: @escaping (_ phase: String) throws -> Void) async throws -> [String: Any]
}

public extension VoiceAgentApplicationBridge {
  func capturePreviewFrame(maxWidth: Int, previous: (any AssistantPreviewFrame)?) async throws -> (any AssistantPreviewFrame)? { nil }
  func decodePreviewFrame(_ png: Data) -> (any AssistantPreviewFrame)? { nil }
  var importUpdates: AnyPublisher<VoiceAgentImportStatus?, Never> { Just(nil).eraseToAnyPublisher() }
  func cancelImport(id: UUID) {}
  func resolveImportFileSelection(id: UUID, url: URL?) {}
  func executeFileTool(name: String, arguments: [String: Any], select: (VoiceAgentFileSelection) async -> URL?,
                       validateContext: @escaping () throws -> Void, willCommit: () -> Void) async throws -> [String: Any] { throw VoiceAgentError.commandFailed }
  func prepareAnnotationDeletion(scope: String, targetID: String?) throws -> VoiceAgentAnnotationDeletion? { throw VoiceAgentError.commandFailed }
  func executeAnnotationDeletion(_ confirmation: VoiceAgentAnnotationDeletion,
                                validateContext: @escaping () throws -> Void) async throws -> [String: Any] { throw VoiceAgentError.commandFailed }
  func prepareEditStateDeletion(id: UUID) -> VoiceAgentEditStateDeletion? { nil }
  func executeEditStateDeletion(_ confirmation: VoiceAgentEditStateDeletion,
                                validateContext: @escaping () throws -> Void) async throws -> [String: Any] { throw VoiceAgentError.commandFailed }
  func prepareVolumeEdit(arguments: [String: Any]) throws -> VoiceAgentVolumeEdit { throw VoiceAgentError.commandFailed }
  func executeVolumeEdit(_ confirmation: VoiceAgentVolumeEdit,
                         validateContext: @escaping () throws -> Void) async throws -> [String: Any] { throw VoiceAgentError.commandFailed }
  func volumeBrickStatus() -> VoiceAgentVolumeBrickStatus? { nil }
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
