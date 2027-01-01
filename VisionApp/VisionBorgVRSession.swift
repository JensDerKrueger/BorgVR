import RealityKit
import simd

typealias VisionBorgVRSession = BorgVRSession<SharedAppModel, RuntimeAppModel, StoredAppModel>

extension BorgVRSession where VisualizationState == SharedAppModel,
                              RuntimeState == RuntimeAppModel,
                              SettingsState == StoredAppModel {
  @discardableResult
  func focus(on point: SIMD3<Float>, zoom: Float = 2, source: BorgVRCommandSource) throws -> Bool {
    guard let extent = runtimeState.activeDatasetInfo?.volumeScale,
          let view = runtimeState.mcpRenderBridge.focusView else { return false }
    // Work in the shared anchor's coordinate system, not the headset's world space.
    let inverseAnchor = visualizationState.originFromWorldAnchorMatrix.inverse
    let eye4 = inverseAnchor * SIMD4(view.eye, 1)
    let forward4 = inverseAnchor * SIMD4(view.forward, 0)
    let eye = SIMD3(eye4.x, eye4.y, eye4.z)
    let forward = simd_normalize(SIMD3(forward4.x, forward4.y, forward4.z))
    var transform = currentSnapshot().transform
    let hit = transform.translation + transform.offset(of: point, extent: extent)
    let distance = simd_distance(eye, hit)
    guard distance.isFinite, distance > 0, forward.x.isFinite else { return false }
    transform.scale *= zoom
    transform.translation = eye + forward * distance - transform.offset(of: point, extent: extent)
    try perform(.setTransform(transform), source: source)
    return true
  }

  static func vision(
    sharedAppModel: SharedAppModel,
    runtimeAppModel: RuntimeAppModel,
    storedAppModel: StoredAppModel
  ) -> VisionBorgVRSession {
    let session = VisionBorgVRSession(
      visualizationState: sharedAppModel,
      runtimeState: runtimeAppModel,
      settingsState: storedAppModel,
      commandHandler: { command, _ in
        switch command {
          case .setRenderMode(let mode):
            sharedAppModel.renderMode = mode
            sharedAppModel.synchronize(kind: .stateOnly)
          case .setBrickVisualization(let enabled, let resident, let empty, let missing):
            guard enabled != nil || resident != nil || empty != nil || missing != nil else {
              throw BorgVRSessionCommandError.invalidRenderingOptions
            }
            if let enabled { sharedAppModel.brickVis = enabled }
            if let resident { sharedAppModel.brickVisResident = resident }
            if let empty { sharedAppModel.brickVisEmpty = empty }
            if let missing { sharedAppModel.brickVisMissing = missing }
            if enabled != nil { sharedAppModel.synchronize(kind: .stateOnly) }
          case .setRenderOptimizations(let subbrick, let adaptive, let epsilon):
            guard subbrick != nil || adaptive != nil || epsilon != nil,
                  epsilon.map({ $0.isFinite && (0...1).contains($0) }) ?? true else {
              throw BorgVRSessionCommandError.invalidRenderingOptions
            }
            if let subbrick { storedAppModel.subbrickSkipping = subbrick }
            if let adaptive { storedAppModel.opacityAdaptiveSampling = adaptive }
            if let epsilon { storedAppModel.alphaEpsilon = Double(epsilon) }
          case .setScreenProjection:
            throw BorgVRSessionCommandError.invalidRenderingOptions
          case .setBoundingBox(let visible):
            storedAppModel.showDatasetBoundingBox = visible
          case .setTransform(let snapshot):
            guard snapshot.rotation.x.isFinite, snapshot.rotation.y.isFinite,
                  snapshot.rotation.z.isFinite, snapshot.rotation.w.isFinite,
                  simd_length_squared(snapshot.rotation).isFinite,
                  simd_length_squared(snapshot.rotation) > 0.000_001 else {
              throw BorgVRSessionCommandError.invalidRotation
            }
            guard snapshot.scale.x.isFinite, snapshot.scale.y.isFinite, snapshot.scale.z.isFinite,
                  snapshot.translation.x.isFinite, snapshot.translation.y.isFinite, snapshot.translation.z.isFinite,
                  snapshot.scale.x > 0,
                  snapshot.scale.y > 0,
                  snapshot.scale.z > 0 else {
              throw BorgVRSessionCommandError.invalidScale
            }
            let transform = Transform(
              scale: snapshot.scale,
              rotation: simd_normalize(simd_quatf(vector: snapshot.rotation)),
              translation: snapshot.translation
            )
            sharedAppModel.modelTransform = transform
            sharedAppModel.lastModelTransform = transform
            sharedAppModel.synchronize(kind: .transformOnly)
          case .rotate(let axis, let degrees):
            guard simd_length_squared(axis) > 0.000_001 else {
              throw BorgVRSessionCommandError.invalidRotation
            }
            var transform = sharedAppModel.modelTransform
            let rotation = simd_quatf(
              angle: degrees * .pi / 180,
              axis: simd_normalize(axis)
            )
            transform.rotation = simd_normalize(rotation * transform.rotation)
            sharedAppModel.modelTransform = transform
            sharedAppModel.lastModelTransform = transform
            sharedAppModel.synchronize(kind: .transformOnly)
          case .setNormalizedIsoValue(let value):
            guard value.isFinite, (0...1).contains(value) else {
              throw BorgVRSessionCommandError.invalidIsoValue
            }
            sharedAppModel.normIsoValue = value
            sharedAppModel.synchronize(kind: .stateOnly)
          case .setClipping(let minimum, let maximum):
            guard validVisionClipping(minimum: minimum, maximum: maximum) else {
              throw BorgVRSessionCommandError.invalidClipping
            }
            sharedAppModel.clipMin = minimum
            sharedAppModel.clipMax = maximum
            sharedAppModel.lastTranslationClipping = .zero
            sharedAppModel.synchronize(kind: .stateOnly)
          case .setTransferFunction2D(let channel, let tf):
            guard sharedAppModel.activeTransferFunctions.indices.contains(channel) else {
              throw BorgVRSessionCommandError.invalidTransferFunction
            }
            sharedAppModel.transferFunctions2D[channel] = tf
            sharedAppModel.synchronize(kind: .full)
          case .setTransferFunction(let snapshot):
            guard sharedAppModel.transferFunctions.indices.contains(snapshot.channel),
                  sharedAppModel.transferFunctions[snapshot.channel].data.count ==
                    snapshot.samples.count else {
              throw BorgVRSessionCommandError.invalidTransferFunction
            }
            try sharedAppModel.transferFunctions[snapshot.channel].updateData(
              with: snapshot.samples, mixerRecipe: snapshot.mixerRecipe
            )
            sharedAppModel.synchronize(kind: .full)
          case .setBackground(let value):
            try value.validate()
            guard value.mode == "passthrough" else {
              throw BorgVRMCPCommandError.unsupported("visionOS uses passthrough, not a screen background.")
            }
          case .restoreDatasetViewState(let data):
            let state = try DatasetViewStateDocument.decode(from: data)
            guard state.datasetID == runtimeAppModel.activeDataset?.uniqueId else {
              throw DatasetViewStateDocumentError.invalidState
            }
            sharedAppModel.applyDatasetViewState(state)
            sharedAppModel.synchronize(kind: .full)
          case .setLighting(let direction, let ambient, let diffuse, let specular):
            try validateLighting(direction: direction, ambient: ambient, diffuse: diffuse, specular: specular)
            if let direction { sharedAppModel.lightDirection = simd_normalize(direction) }
            if let ambient { sharedAppModel.ambientLightColor = ambient }
            if let diffuse { sharedAppModel.diffuseLightColor = diffuse }
            if let specular { sharedAppModel.specularLightColor = specular }
            sharedAppModel.synchronize(kind: .stateOnly)
          case .setAnnotationVisibility(let objects, let measurements):
            guard objects != nil || measurements != nil else {
              throw BorgVRSessionCommandError.emptyAnnotationVisibility
            }
            if let objects { sharedAppModel.objectsHidden = !objects }
            if let measurements { sharedAppModel.measurementsHidden = !measurements }
          case .upsertObject(let object):
            switch object {
              case .marker(let state):
                let marker = try state.marker()
                if let index = sharedAppModel.volumeMarkers.firstIndex(where: {
                  $0.id == marker.id
                }) {
                  sharedAppModel.volumeMarkers[index] = marker
                } else {
                  sharedAppModel.volumeMarkers.append(marker)
                }
              case .mesh(let state):
                let asset = sharedAppModel.sceneMeshAssets[state.assetID]
                  ?? SceneMeshAssetCatalog.load(assetID: state.assetID)
                guard let asset else {
                  throw BorgVRSessionCommandError.meshAssetNotFound(state.assetID)
                }
                let instance = try state.instance(asset: asset)
                sharedAppModel.sceneMeshAssets[asset.id] = asset
                if let index = sharedAppModel.sceneMeshInstances.firstIndex(where: {
                  $0.id == instance.id
                }) {
                  sharedAppModel.sceneMeshInstances[index] = instance
                } else {
                  sharedAppModel.sceneMeshInstances.append(instance)
                }
            }
            sharedAppModel.synchronizeMarkers()
          case .removeObject(let id):
            let removedMarker = sharedAppModel.removeVolumeMarkers(withIDs: [id])
            let removedMesh = sharedAppModel.removeSceneMeshInstance(id: id)
            guard removedMarker || removedMesh else {
              throw BorgVRSessionCommandError.annotationNotFound
            }
            sharedAppModel.synchronizeMarkers()
          case .clearObjects:
            sharedAppModel.volumeMarkers.removeAll()
            sharedAppModel.sceneMeshInstances.removeAll()
            sharedAppModel.clearVolumeMarkerSelection()
            sharedAppModel.selectedSceneMeshInstanceID = nil
            sharedAppModel.synchronizeMarkers()
          case .upsertMeasurement(let state):
            let measurement = try state.measurement(
              physicalExtent: runtimeAppModel.activeDatasetInfo?.physicalExtentMeters
            )
            sharedAppModel.mutateVolumeMeasurements { measurements in
              if let index = measurements.firstIndex(where: { $0.id == measurement.id }) {
                measurements[index] = measurement
              } else {
                measurements.append(measurement)
              }
            }
          case .removeMeasurement(let id):
            let removed = sharedAppModel.mutateVolumeMeasurements { measurements in
              let oldCount = measurements.count
              measurements.removeAll { $0.id == id }
              return measurements.count != oldCount
            }
            guard removed else { throw BorgVRSessionCommandError.annotationNotFound }
            if sharedAppModel.selectedVolumeMeasurementID == id {
              sharedAppModel.clearVolumeMeasurementSelection()
            }
          case .clearMeasurements:
            _ = sharedAppModel.removeAllVolumeMeasurements()
          case .reset(let scope):
            switch scope {
              case .all:
                sharedAppModel.resetModel()
                sharedAppModel.resetClipBoundsToVolume()
                for transferFunction in sharedAppModel.transferFunctions {
                  transferFunction.reset()
                }
                sharedAppModel.transferFunctions2D = Array(repeating: .initial, count: sharedAppModel.transferFunctions.count)
                sharedAppModel.resetIsoValue()
                sharedAppModel.renderMode = .transferFunction1D
                sharedAppModel.brickVis = false
                applyVisionDefaultLighting(to: sharedAppModel)
                sharedAppModel.synchronize(kind: .full)
              case .transform:
                sharedAppModel.resetModel()
                sharedAppModel.synchronize(kind: .transformOnly)
              case .clipping:
                sharedAppModel.resetClipBoundsToVolume()
                sharedAppModel.synchronize(kind: .stateOnly)
              case .transferFunction:
                let channel = runtimeAppModel.selectedTransferFunctionChannel
                if sharedAppModel.renderMode.is2D {
                  sharedAppModel.transferFunctions2D[channel] = .initial
                } else {
                  sharedAppModel.transferFunction(channel: channel).reset()
                }
                sharedAppModel.synchronize(kind: .full)
              case .lighting:
                applyVisionDefaultLighting(to: sharedAppModel)
                sharedAppModel.synchronize(kind: .stateOnly)
            }
          case .mutation:
            break
          case .setSettings(let data):
            try storedAppModel.settingsStore().importRecording(data)
          case .setInteractionMode(let value):
            guard let mode = RuntimeAppModel.InteractionMode(rawValue: value) else {
              throw BorgVRSessionCommandError.invalidRenderingOptions
            }
            runtimeAppModel.interactionMode = mode
          case .selectTransferFunctionChannel(let channel):
            guard (0..<sharedAppModel.componentCount).contains(channel) else {
              throw BorgVRSessionCommandError.invalidTransferFunction
            }
            runtimeAppModel.selectedTransferFunctionChannel = channel
          case .setTransferEditing(let red, let green, let blue, let opacity):
            runtimeAppModel.transferEditState.red = red
            runtimeAppModel.transferEditState.green = green
            runtimeAppModel.transferEditState.blue = blue
            runtimeAppModel.transferEditState.opacity = opacity
          case .action(let action):
            switch action {
              case .purgeAtlas: sharedAppModel.purgeAtlas = true
              case .captureRotation: runtimeAppModel.rotationCaptureRequestID &+= 1
              default:
                throw BorgVRMCPCommandError.unsupported("This action requires the asynchronous command executor.")
            }
        }
      },
      snapshotProvider: {
        let transform = sharedAppModel.modelTransform
        let measurements = sharedAppModel.volumeMeasurementsSnapshot()
        let transferFunctions = sharedAppModel.activeTransferFunctions.enumerated().map {
          channel, transferFunction in
          BorgVRTransferFunctionSnapshot(
            channel: channel,
            samples: transferFunction.data,
            revision: transferFunction.revision
          )
        }
        let visualization = BorgVRVisualizationSnapshot(
          transform: BorgVRTransformSnapshot(
            rotation: transform.rotation.vector,
            translation: transform.translation,
            scale: transform.scale
          ),
          clipMinimum: sharedAppModel.clipMin,
          clipMaximum: sharedAppModel.clipMax,
          normalizedIsoValue: sharedAppModel.normIsoValue,
          isoValue: sharedAppModel.isoValue,
          renderMode: sharedAppModel.renderMode,
          brickVisualization: sharedAppModel.brickVis,
          brickVisualizationMask: sharedAppModel.brickVisualizationMask,
          transferBiases: sharedAppModel.transferBiases,
          lighting: BorgVRLightingSnapshot(
            direction: sharedAppModel.lightDirection,
            ambient: sharedAppModel.ambientLightColor,
            diffuse: sharedAppModel.diffuseLightColor,
            specular: sharedAppModel.specularLightColor
          ),
          objectsVisible: !sharedAppModel.objectsHidden,
          measurementsVisible: !sharedAppModel.measurementsHidden,
          objectCount: sharedAppModel.volumeMarkers.count + sharedAppModel.sceneMeshInstances.count,
          measurementCount: measurements.count,
          transferFunctionRevisions: sharedAppModel.activeTransferFunctions.map(\.revision)
        )
        let maximumExtent: Float
        if let dataset = runtimeAppModel.activeDatasetInfo {
          let extent = dataset.physicalExtentMeters
          maximumExtent = max(extent.x, max(extent.y, extent.z))
        } else {
          maximumExtent = 1
        }
        return BorgVRFrameSnapshot(
          visualization: visualization,
          transferFunctions: transferFunctions,
          transferFunctions2D: Array(sharedAppModel.transferFunctions2D.prefix(transferFunctions.count)),
          annotations: BorgVRRenderAnnotationsSnapshot(
            markers: sharedAppModel.volumeMarkers,
            meshAssets: sharedAppModel.sceneMeshAssets,
            meshInstances: sharedAppModel.sceneMeshInstances,
            measurements: measurements,
            remoteSpatialPreviews: sharedAppModel.remoteSpatialPreviews,
            selectedMarkerIDs: sharedAppModel.selectedVolumeMarkerIDs,
            selectedMeasurementID: sharedAppModel.selectedVolumeMeasurementID,
            selectedMeasurementPointID: sharedAppModel.selectedVolumeMeasurementPointID,
            datasetMaximumExtentMeters: maximumExtent,
            localToolColor: sharedAppModel.defaultVolumeStrokeColor
          ),
          spatialViews: BorgVRSpatialViewsSnapshot(
            participants: sharedAppModel.sharePlayParticipants,
            sharedView: sharedAppModel.screenSharePlayViewState,
            detachedViews: sharedAppModel.detachedScreenSharePlayViewStates,
            namesVisible: sharedAppModel.screenViewNamesVisible,
            interactionActive: sharedAppModel.screenViewInteractionActive
          ),
          settings: BorgVRRenderSettingsSnapshot(
            sampleJitter: storedAppModel.sampleJitter,
            blueNoiseJitter: storedAppModel.blueNoiseJitter,
            lodBlending: runtimeAppModel.lodBlending,
            alphaEpsilon: Float(storedAppModel.alphaEpsilon),
            subbrickSkipping: storedAppModel.subbrickSkipping,
            opacityAdaptiveSampling: storedAppModel.opacityAdaptiveSampling,
            purgeAtlas: sharedAppModel.purgeAtlas,
            rotationCaptureRequestID: runtimeAppModel.rotationCaptureRequestID,
            showDatasetBoundingBox: storedAppModel.showDatasetBoundingBox,
            foveationSamplingStrength: storedAppModel.foveationSamplingStrength.isFinite
              ? Float(min(4, max(0, storedAppModel.foveationSamplingStrength))) : 1,
            peripheralFilter: storedAppModel.peripheralFilter
          )
        )
      },
      annotationSnapshotProvider: {
        BorgVRAnnotationSnapshot(
          markers: sharedAppModel.volumeMarkers,
          meshInstances: sharedAppModel.sceneMeshInstances,
          measurements: sharedAppModel.volumeMeasurementsSnapshot()
        )
      },
      transferFunctionSnapshotProvider: {
        sharedAppModel.activeTransferFunctions.enumerated().map { channel, transferFunction in
          BorgVRTransferFunctionSnapshot(
            channel: channel,
            samples: transferFunction.data,
            revision: transferFunction.revision
          )
        }
      }
    )
    runtimeAppModel.commandExecutor = session
    runtimeAppModel.volumeBrush.installCommandExecutor(session)
    session.configureActionRecording(prepare: { runtimeAppModel.volumeBrush.beginRecordingPreparation() },
      baseline: {
        let dataset = runtimeAppModel.activeDataset.map { BorgVRRecordedAction.openDataset($0.uniqueId) }
        return try await (dataset.map { [$0] } ?? []) + runtimeAppModel.volumeBrush.recordingBaseline()
      },
      finish: { runtimeAppModel.volumeBrush.finishRecordingPreparation() })
    session.configureSettingsRecording { try storedAppModel.settingsStore().exportForRecording() }
    session.configureInterfaceRecording {
      let editing = runtimeAppModel.transferEditState
      return [.setInteractionMode(runtimeAppModel.interactionMode.rawValue),
        .selectTransferFunctionChannel(runtimeAppModel.selectedTransferFunctionChannel),
        .setTransferEditing(red: editing.red, green: editing.green, blue: editing.blue, opacity: editing.opacity)]
    }
    session.trackRenderSnapshotChanges(from: [storedAppModel.objectWillChange])
    session.trackObservedRenderSnapshotChanges()
    return session
  }
}

private func validVisionClipping(minimum: SIMD3<Float>, maximum: SIMD3<Float>) -> Bool {
  minimum.x >= 0 && minimum.y >= 0 && minimum.z >= 0 &&
    maximum.x <= 1 && maximum.y <= 1 && maximum.z <= 1 &&
    minimum.x <= maximum.x && minimum.y <= maximum.y && minimum.z <= maximum.z
}

private func applyVisionDefaultLighting(to state: SharedAppModel) {
  let lighting = BorgVRLightingState.default
  state.lightDirection = lighting.direction
  state.ambientLightColor = lighting.ambientColor
  state.diffuseLightColor = lighting.diffuseColor
  state.specularLightColor = lighting.specularColor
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
