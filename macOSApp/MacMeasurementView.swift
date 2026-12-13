import SwiftUI
import UniformTypeIdentifiers

struct MacMeasurementView: View {
  @EnvironmentObject private var session: ScreenBorgVRSession
  @EnvironmentObject private var appModel: AppModel
  @EnvironmentObject private var sharePlay: SharePlayCoordinator

  @State private var importsMeasurements = false
  @State private var exportsMeasurements = false
  @State private var pendingMeasurements: [VolumeMeasurement] = []
  @State private var loadChoice = false
  @State private var datasetWarning = false
  @State private var deleteAllConfirmation = false
  @State private var fileError: Error?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Picker("measurement_kind_picker", selection: $appModel.measurementKind) {
        Label("measurement_kind_length", systemImage: "ruler").tag(VolumeMeasurementKind.length)
        Label("measurement_kind_area", systemImage: "triangle").tag(VolumeMeasurementKind.area)
        Label("measurement_kind_volume", systemImage: "cube").tag(VolumeMeasurementKind.volume)
      }
      .pickerStyle(.segmented)

      Toggle("Project onto Volume", isOn: $appModel.projectMeasurementsOntoVolume)

      Toggle("Hide Measurements", isOn: $appModel.measurementsHidden)

      if let selectedMeasurement {
        Text(selectedMeasurement.formattedValue() ?? String(localized: "measurement_value_incomplete"))
          .font(.headline.monospacedDigit())
      }

      List(selection: selectionBinding) {
        ForEach(appModel.volumeMeasurements) { measurement in
          HStack {
            Image(systemName: imageName(for: measurement.kind))
            VStack(alignment: .leading, spacing: 2) {
              Text(measurement.name)
              Text(summary(for: measurement))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          .tag(measurement.id)
        }
      }
      .overlay {
        if appModel.volumeMeasurements.isEmpty {
          ContentUnavailableView(
            "measurement_empty_title",
            systemImage: "ruler",
            description: Text("measurement_empty_description")
          )
        }
      }

      if let measurement = selectedMeasurement {
        TextField("measurement_name_field", text: nameBinding(for: measurement.id))

        ScrollView(.horizontal) {
          HStack {
            ForEach(Array(measurement.points.enumerated()), id: \.element.id) { index, point in
              Button(String(format: String(localized: "measurement_point_format"), index + 1)) {
                appModel.selectedVolumeMeasurementPointID = point.id
                appModel.interactionMode = .measurement
              }
              .buttonStyle(ScreenControlButtonStyle(accent: .green,
                isSelected: appModel.selectedVolumeMeasurementPointID == point.id))
            }
          }
        }

      }

    }
    .panelActions(panelConfiguration)
    .screenControlButtons()
    .fileImporter(
      isPresented: $importsMeasurements,
      allowedContentTypes: [.borgVRMeasurement],
      allowsMultipleSelection: false,
      onCompletion: load
    )
    .fileExporter(
      isPresented: $exportsMeasurements,
      document: VolumeMeasurementDocument(
        datasetID: datasetID,
        measurements: appModel.volumeMeasurements
      ),
      contentType: .borgVRMeasurement,
      defaultFilename: BorgVRMeasurementFormat.defaultFilename
    ) { result in
      do {
        try VolumeMeasurementExportRecovery.finish(
          result,
          datasetID: datasetID,
          measurements: appModel.volumeMeasurements
        )
        try session.captureFileExport(result)
      } catch {
        fileError = error
      }
    }
    .fileDialogDefaultDirectory(
      DatasetStateStorage.measurementDirectoryURL(logger: appModel.logger)
    )
    .confirmationDialog("measurement_dataset_mismatch_title", isPresented: $datasetWarning) {
      Button("measurement_dataset_mismatch_load") { continueLoading() }
      Button("Cancel", role: .cancel) { pendingMeasurements = [] }
    } message: {
      Text("measurement_dataset_mismatch_message")
    }
    .confirmationDialog("measurement_load_merge_title", isPresented: $loadChoice) {
      Button("measurement_load_replace_button", role: .destructive) { applyPending(replacing: true) }
      Button("measurement_load_add_button") { applyPending(replacing: false) }
      Button("Cancel", role: .cancel) { pendingMeasurements = [] }
    } message: {
      Text("measurement_load_merge_message")
    }
    .alert("measurement_delete_all_confirmation_title", isPresented: $deleteAllConfirmation) {
      Button("measurement_delete_all_confirmation_delete", role: .destructive) {
        if appModel.removeAllVolumeMeasurements() { synchronize() }
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("measurement_delete_all_confirmation_message")
    }
    .alert("measurement_file_error_title", isPresented: Binding(
      get: { fileError != nil },
      set: { if !$0 { fileError = nil } }
    )) {
      Button("OK", role: .cancel) {}
    } message: {
      Text(fileError?.localizedDescription ?? "")
    }
  }

  private var panelConfiguration: PanelWindowConfiguration {
    .standard(
      reset: .button("reset", icon: "arrow.counterclockwise", text: String(localized: "measurement_delete_all_button"),
        enabled: !appModel.volumeMeasurements.isEmpty) { deleteAllConfirmation = true },
      load: .button("load", icon: "folder", text: String(localized: "measurement_load_button")) { importsMeasurements = true },
      save: .button("save", icon: "square.and.arrow.down", text: String(localized: "measurement_save_button"),
        enabled: !appModel.volumeMeasurements.isEmpty && datasetID != nil) { exportsMeasurements = true },
      additional: [
        .button("new", icon: "plus", text: String(localized: "measurement_new_button")) {
          _ = appModel.createVolumeMeasurement()
          appModel.interactionMode = .measurement
          synchronize()
        },
        .button("delete-point", icon: "minus.circle", text: String(localized: "measurement_delete_point_button"),
          enabled: appModel.selectedVolumeMeasurementPointID != nil) {
            if appModel.removeSelectedVolumeMeasurementPoint() { synchronize() }
          },
        .button("delete-measurement", icon: "trash", text: String(localized: "measurement_delete_button"),
          enabled: selectedMeasurement != nil) {
            if appModel.removeSelectedVolumeMeasurement() { synchronize() }
          }
      ])
  }

  private var datasetID: String? { appModel.activeDataset?.uniqueId }
  private var extent: SIMD3<Float>? { appModel.activeDatasetMetadata?.physicalExtentMeters }
  private var selectedMeasurement: VolumeMeasurement? {
    guard let id = appModel.selectedVolumeMeasurementID else { return nil }
    return appModel.volumeMeasurements.first { $0.id == id }
  }

  private var selectionBinding: Binding<UUID?> {
    Binding(
      get: { appModel.selectedVolumeMeasurementID },
      set: { id in
        appModel.selectedVolumeMeasurementID = id
        appModel.selectedVolumeMeasurementPointID = nil
        if let measurement = appModel.volumeMeasurements.first(where: { $0.id == id }) {
          appModel.measurementKind = measurement.kind
          appModel.interactionMode = .measurement
        }
      }
    )
  }

  private func nameBinding(for id: UUID) -> Binding<String> {
    Binding(
      get: { appModel.volumeMeasurements.first(where: { $0.id == id })?.name ?? "" },
      set: {
        appModel.renameVolumeMeasurement(id: id, to: $0)
        synchronize()
      }
    )
  }

  private func imageName(for kind: VolumeMeasurementKind) -> String {
    switch kind { case .length: "ruler"; case .area: "triangle"; case .volume: "cube" }
  }

  private func summary(for measurement: VolumeMeasurement) -> String {
    let points = String(
      format: String(localized: "measurement_point_count_format"),
      measurement.points.count
    )
    return measurement.formattedValue().map { "\($0) · \(points)" } ?? points
  }

  private func load(_ result: Result<[URL], Error>) {
    do {
      guard let url = try result.get().first, let extent else { return }
      let accessed = url.startAccessingSecurityScopedResource()
      defer { if accessed { url.stopAccessingSecurityScopedResource() } }
      let contents = try VolumeMeasurementDocument.decode(from: Data(contentsOf: url))
      pendingMeasurements = contents.measurements.map {
        VolumeMeasurement(
          id: $0.id,
          name: $0.name,
          kind: $0.kind,
          points: $0.points,
          physicalExtent: extent
        )
      }
      if let datasetID,
         contents.datasetID.caseInsensitiveCompare(datasetID) != .orderedSame {
        datasetWarning = true
      } else {
        continueLoading()
      }
    } catch { fileError = error }
  }

  private func continueLoading() {
    if appModel.volumeMeasurements.isEmpty { applyPending(replacing: true) }
    else { loadChoice = true }
  }

  private func applyPending(replacing: Bool) {
    if replacing {
      appModel.replaceVolumeMeasurements(pendingMeasurements)
    } else {
      appModel.volumeMeasurements.append(contentsOf: uniqueCopies(of: pendingMeasurements))
    }
    pendingMeasurements = []
    appModel.clearVolumeMeasurementSelection()
    synchronize()
  }

  private func uniqueCopies(of measurements: [VolumeMeasurement]) -> [VolumeMeasurement] {
    guard let extent else { return [] }
    var measurementIDs = Set(appModel.volumeMeasurements.map(\.id))
    var pointIDs = Set(appModel.volumeMeasurements.flatMap { $0.points.map(\.id) })
    return measurements.map { measurement in
      let id = measurementIDs.insert(measurement.id).inserted ? measurement.id : UUID()
      measurementIDs.insert(id)
      let points = measurement.points.map { point -> VolumeMeasurementPoint in
        let id = pointIDs.insert(point.id).inserted ? point.id : UUID()
        pointIDs.insert(id)
        return VolumeMeasurementPoint(id: id, position: point.position)
      }
      return VolumeMeasurement(
        id: id,
        name: measurement.name,
        kind: measurement.kind,
        points: points,
        physicalExtent: extent
      )
    }
  }

  private func synchronize() { sharePlay.synchronizeMeasurements() }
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
