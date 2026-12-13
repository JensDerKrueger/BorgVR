import SwiftUI
import UniformTypeIdentifiers

private struct PanelPresetDocument: FileDocument {
  static let readableContentTypes: [UTType] = [.json]
  let data: Data
  init(data: Data) { self.data = data }
  init(configuration: ReadConfiguration) throws {
    guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
    self.data = data
  }
  func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
    FileWrapper(regularFileWithContents: data)
  }
}

private struct PanelParameterControls<Value: Codable>: ViewModifier {
  @EnvironmentObject private var session: ScreenBorgVRSession
  let kind: String
  let reset: PanelAction
  let snapshot: () -> Value
  let apply: (Value) throws -> Void
  @State private var imports = false
  @State private var exports = false
  @State private var document: PanelPresetDocument?
  @State private var error: Error?

  func body(content: Content) -> some View {
    content
      .panelActions(.standard(reset: reset,
        load: .button("load", icon: "folder", text: String(localized: "Load...")) { imports = true },
        save: .button("save", icon: "square.and.arrow.down", text: String(localized: "Save...")) { save() }))
      .fileImporter(isPresented: $imports, allowedContentTypes: [.json]) { result in
        do {
          let url = try result.get()
          let accessed = url.startAccessingSecurityScopedResource()
          defer { if accessed { url.stopAccessingSecurityScopedResource() } }
          try apply(PanelParameterStorage.load(Value.self, kind: kind, from: url))
        } catch { self.error = error }
      }
      .fileExporter(isPresented: $exports, document: document, contentType: .json,
        defaultFilename: "\(kind).json") { result in
          do {
            let url = try result.get()
            try session.performFileAction(outputs: [url]) {}
          } catch { self.error = error }
        }
      .alert("Panel File Error", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
        Button("OK", role: .cancel) {}
      } message: { Text(error?.localizedDescription ?? "") }
  }

  private func save() {
    do {
      document = PanelPresetDocument(data: try PanelParameterStorage.encode(snapshot(), kind: kind))
      exports = true
    } catch { self.error = error }
  }
}

extension View {
  func panelParameters<Value: Codable>(kind: String, reset: PanelAction,
    snapshot: @escaping () -> Value, apply: @escaping (Value) throws -> Void) -> some View {
    modifier(PanelParameterControls(kind: kind, reset: reset, snapshot: snapshot, apply: apply))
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
