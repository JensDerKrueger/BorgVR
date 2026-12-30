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
                  speechGesture: VisionSpeechGesture.Handler?) {

    let runtimeAppModel = session.runtimeState
    let storedAppModel = session.settingsState
    let sharedAppModel = session.visualizationState

    SpatialControllerEventRouting.install()

    guard let activeDataset = runtimeAppModel.activeDataset else {
      runtimeAppModel.requestDatasetClose(destination: .datasetSelection)
      return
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
          let manager = BORGVRRemoteDataManager(
            host: address,
            port: UInt16(port),
            authSecret: password,
            logger: runtimeAppModel.logger
          )
          try manager.connect(timeout: storedAppModel.timeout)

          if let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {

            // make sure runtimeAppModel.activeDataset is an actual UUID
            let fileURLString: String?
            if UUID(uuidString: activeDataset.identifier) != nil {
              fileURLString = documentsURL.appendingPathComponent("\(activeDataset.identifier).data").path
            } else {
              fileURLString = nil
            }

            dataset = try manager.openDataset(
              datasetID: datasetID,
              timeout: storedAppModel.timeout,
              localCacheFilename: storedAppModel.makeLocalCopy ? fileURLString : nil,
              originProvider: {
                DatasetOriginCatalog.deduplicated(
                  [primaryOrigin] + DatasetOriginCatalog.shared.origins(for: datasetID)
                )
              }
            )

          } else {
            dataset = try manager.openDataset(
              datasetID: datasetID,
              timeout: storedAppModel.timeout,
              originProvider: {
                DatasetOriginCatalog.deduplicated(
                  [primaryOrigin] + DatasetOriginCatalog.shared.origins(for: datasetID)
                )
              }
            )
          }
      }
      try dataset.getMetadata().requireUnsignedProcessing()
    } catch {
      runtimeAppModel.datasetStreaming.track(nil)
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

    let transferFunctionPanelInteractionState = TransferFunctionPanelInteractionState()
    runtimeAppModel.transferFunctionPanelInteractionState = transferFunctionPanelInteractionState
    transferFunctionPanelInteractionState.updateChannelMask(
      runtimeAppModel.transferEditState.channelMask
    )

    let toggleTransferFunctionChannel: @MainActor (Int) -> Void = { channelIndex in
      switch channelIndex {
        case 0:
          runtimeAppModel.transferEditState.red.toggle()
        case 1:
          runtimeAppModel.transferEditState.green.toggle()
        case 2:
          runtimeAppModel.transferEditState.blue.toggle()
        case 3:
          runtimeAppModel.transferEditState.opacity.toggle()
        default:
          break
      }
    }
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
      transferFunctionPanelInteractionState: transferFunctionPanelInteractionState,
      toggleTransferFunctionChannel: toggleTransferFunctionChannel,
      performControllerFaceButton: performControllerFaceButton
    )

    // Start renderer
    VisionVolumeRenderer.startRenderLoop(
      layerRenderer,
      session: session,
      timer: timer,
      dataset: dataset,
      datasetID: activeDataset.uniqueId,
      transferFunctionPanelInteractionState: transferFunctionPanelInteractionState,
      immersiveInteraction: immersiveInteraction,
      speechGesture: speechGesture,
      logger: runtimeAppModel.logger
    )

    // Hook up spatial interactions
    layerRenderer.onSpatialEvent = { events in
      transferFunctionPanelInteractionState.updateChannelMask(
        runtimeAppModel.transferEditState.channelMask
      )
      immersiveInteraction.handleSpatialEvents(
        events,
        runtimeAppModel.interactionMode,
        runtimeAppModel.transferEditState,
        datasetInfo: runtimeAppModel.activeDatasetInfo
      ) { channelIndex in
        toggleTransferFunctionChannel(channelIndex)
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
