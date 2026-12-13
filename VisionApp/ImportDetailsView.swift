import SwiftUI
import UniformTypeIdentifiers

struct ImportDetailsView: View {
  @Environment(RuntimeAppModel.self) private var runtimeAppModel
  @Environment(\.dismiss) private var dismiss
  @State private var text = ""
  @State private var isExporting = false
  @State private var exportError: String?

  private var logger: GUILogger { runtimeAppModel.importLogger }

  var body: some View {
    VStack(spacing: 16) {
      Text(String(localized: "Live Details", table: "ImportMessages"))
        .font(.title2.bold())
      TextEditor(text: $text)
        .font(.system(.body, design: .monospaced))
        .scrollContentBackground(.hidden)
      HStack(spacing: 16) {
        Button { logger.clear() } label: {
          Label("converter_clear_output", systemImage: "eraser")
        }
        Button { isExporting = true } label: {
          Label("converter_export_output", systemImage: "square.and.arrow.up")
        }
        Spacer()
        Button { dismiss() } label: { Label("Done", systemImage: "checkmark") }
      }
    }
    .padding(24)
    .frame(minWidth: 700, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
    .onAppear { logger.setLogBinding($text) }
    .fileExporter(isPresented: $isExporting, document: TextFileDocument(text: text),
      contentType: .plainText,
      defaultFilename: String(localized: "converter_default_export_filename")) { result in
      switch result {
        case .success(let url):
          logger.info(String(format: String(localized: "converter_log_saved_to_url"), url.path))
        case .failure(let error):
          let message = String(format: String(localized: "converter_failed_to_save_log"), error.localizedDescription)
          logger.error(message)
          exportError = message
      }
    }
    .alert("Error", isPresented: Binding(get: { exportError != nil },
      set: { if !$0 { exportError = nil } })) {
      Button("OK", role: .cancel) {}
    } message: { Text(exportError ?? "") }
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
