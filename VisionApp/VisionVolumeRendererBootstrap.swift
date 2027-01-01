import Foundation
import SwiftUI
import CompositorServices
import GameController

@MainActor
private enum SpatialControllerEventRouting {
  private static let immersiveSceneRole = "UIWindowSceneSessionRoleImmersiveSpaceApplication"
  private static let interaction: GCEventInteraction = {
    let interaction = GCEventInteraction()
    interaction.handledEventTypes = .gamepad
    interaction.receivesEventsInView = false
    return interaction
  }()

  static func install() {
    guard let rootView = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .first(where: { $0.session.role.rawValue == immersiveSceneRole })?
      .windows
      .first?
      .rootViewController?
      .view,
      interaction.view !== rootView else {
      return
    }
    interaction.view?.removeInteraction(interaction)
    rootView.addInteraction(interaction)
  }
}

enum VisionVolumeRendererBootstrap {
  @MainActor
  static func run(layerRenderer: LayerRenderer,
                  session: VisionBorgVRSession,
                  speechGesture: VisionSpeechGesture.Handler?) async {

    let runtimeAppModel = session.runtimeState
    let storedAppModel = session.settingsState
    let sharedAppModel = session.visualizationState

    SpatialControllerEventRouting.install()

    guard case .opening(let activeDataset, let requestID) = runtimeAppModel.datasetSessionState else { return }
    func isCurrent() -> Bool {
      guard case .opening(_, let currentID) = runtimeAppModel.datasetSessionState else { return false }
      return currentID == requestID && !Task.isCancelled
    }

    // Acquire dataset (local vs remote)
    var dataset: BORGVRDatasetProtocol
    do {
      switch activeDataset.source {
        case .local, .builtIn:
          dataset = try BORGVRFileData(filename: activeDataset.identifier)

        case .remote(let address, let port, let password):
          let primaryOrigin = DatasetOrigin(address: address, port: port, password: password)
          let datasetID = activeDataset.identifier
          let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
          let cache = storedAppModel.makeLocalCopy && UUID(uuidString: datasetID) != nil
            ? documents?.appendingPathComponent("\(datasetID).data").path : nil
          runtimeAppModel.setDatasetBufferingPhase(.connecting, requestID: requestID)
          let remote = try await InteractiveRemoteDatasetOpen(origin: primaryOrigin, datasetID: datasetID,
            timeout: storedAppModel.timeout, cacheFilename: cache, logger: runtimeAppModel.logger,
            originProvider: {
              DatasetOriginCatalog.deduplicated([primaryOrigin] + DatasetOriginCatalog.shared.origins(for: datasetID))
            }).open {
              runtimeAppModel.setDatasetBufferingPhase(.openingRemote, requestID: requestID)
            }
          guard isCurrent() else { remote.stop(); return }
          dataset = remote
      }
      try dataset.getMetadata().requireUnsignedProcessing()
    } catch {
      guard isCurrent() else { return }
      runtimeAppModel.datasetStreaming.track(nil)
      runtimeAppModel.datasetCacheFailure = error as? RemoteCacheMappingFailure
      runtimeAppModel.logger.error("Failed to load dataset: \(error.localizedDescription)")
      runtimeAppModel.requestDatasetClose(
        destination: runtimeAppModel.groupSessionHost
          ? .datasetSelection
          : .sharePlayWaiting(.datasetSource)
      )
      return
    }

    runtimeAppModel.datasetStreaming.track(dataset)

    let editDatasetURL: URL?
    switch activeDataset.source {
      case .builtIn: editDatasetURL = nil
      case .local: editDatasetURL = URL(fileURLWithPath: activeDataset.identifier)
      case .remote:
        editDatasetURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
          .appendingPathComponent("\(activeDataset.identifier).data")
    }
    if dataset.getMetadata().channelInterpretation.colorInterpretation != .rgb {
      dataset = runtimeAppModel.volumeBrush.open(dataset, datasetURL: editDatasetURL, logger: runtimeAppModel.logger)
    }
    runtimeAppModel.activeDatasetInfo = RuntimeAppModel.DatasetInfo(meta: dataset.getMetadata())

    // Timer setup
    let timer = GPUFrameTimer()
    runtimeAppModel.timer = timer
    runtimeAppModel.atlasPagingModel.reset()

    // Reset rendering parameters and optionally autoload TF/Transform
    session.mutate(source: .stateRestore, domain: .visualization) {
      sharedAppModel.reset()
      runtimeAppModel.selectedTransferFunctionChannel = 0

      let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
      let autoURL = documentsDirectory.appendingPathComponent(activeDataset.uniqueId)

      // Update value ranges before loading transfer functions so TFs with non-default
      // sample counts keep the active dataset normalization.
      sharedAppModel.updateRanges(minValue: dataset.getMetadata().minValue,
                                  maxValue: dataset.getMetadata().maxValue,
                                  rangeMax: dataset.getMetadata().rangeMax,
                                  componentCount: dataset.getMetadata().componentCount,
                                  componentRanges: dataset.getMetadata().componentRanges)

      if runtimeAppModel.automaticallyLoadsDatasetState, storedAppModel.autoloadTF,
         dataset.getMetadata().channelInterpretation == .independentChannels {
        let fileURL = URL(
          fileURLWithPath: autoURL.deletingPathExtension().path() + ".tf1d"
        )
        _ = try? sharedAppModel.loadDatasetTransferFunctions(from: fileURL)
        sharedAppModel.synchronize(kind: .full)
      }
      if runtimeAppModel.automaticallyLoadsDatasetState, let datasetInfo = runtimeAppModel.activeDatasetInfo {
        sharedAppModel.loadAutomaticallyManagedDatasetState(
          datasetID: activeDataset.uniqueId,
          physicalExtent: datasetInfo.physicalExtentMeters,
          storedAppModel: storedAppModel,
          brush: runtimeAppModel.volumeBrush,
          logger: runtimeAppModel.logger
        )
      }

      if runtimeAppModel.automaticallyLoadsDatasetState, runtimeAppModel.groupSessionHost,
         dataset.getMetadata().channelInterpretation == .independentChannels,
         !storedAppModel.interfaceVisibility.renderModeIDs.contains(sharedAppModel.renderMode.rawValue),
         let first = storedAppModel.interfaceVisibility.renderModeIDs.first, let mode = RenderMode(rawValue: first) {
        sharedAppModel.renderMode = mode
      }
    }

    sharedAppModel.datasetRendererDidLoad()

    let performControllerFaceButton: @MainActor (
      SpatialControllerFaceButton,
      BorgSpatialInputChirality
    ) -> Void = { button, chirality in
      SpatialControllerShortcutHandler.perform(
        storedAppModel.controllerAction(for: button, chirality: chirality),
        for: chirality,
        session: session,
        runtimeAppModel: runtimeAppModel,
        sharedAppModel: sharedAppModel,
        storedAppModel: storedAppModel
      )
    }
    let immersiveInteraction = ImmersiveInteraction(
      session: session,
      volumeBrushContext: runtimeAppModel.volumeBrush.context,
      sharedAppModel: sharedAppModel,
      storedAppModel: storedAppModel,
      performControllerFaceButton: performControllerFaceButton
    )

    // Start renderer
    VisionVolumeRenderer.startRenderLoop(
      layerRenderer,
      session: session,
      timer: timer,
      dataset: dataset,
      datasetID: activeDataset.uniqueId,
      immersiveInteraction: immersiveInteraction,
      speechGesture: speechGesture,
      logger: runtimeAppModel.logger
    )

    // Hook up spatial interactions
    layerRenderer.onSpatialEvent = { events in
      immersiveInteraction.handleSpatialEvents(
        events,
        runtimeAppModel.interactionMode,
        transferChannel: runtimeAppModel.selectedTransferFunctionChannel,
        datasetInfo: runtimeAppModel.activeDatasetInfo
      )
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
