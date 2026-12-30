import SwiftUI

struct IdentifierButton: View {
  let title: String
  let icon: String
  var initial = ""
  var iconOnly = false
  let accept: (String) throws -> Void

  @State private var shown = false
  @State private var text = ""
  @State private var error: String?

  var body: some View {
    Button {
      text = initial
      error = nil
      shown = true
    } label: {
      if iconOnly { Image(systemName: icon).frame(minWidth: 22, minHeight: 24) }
      else { Label(ke(title), systemImage: icon).lineLimit(1) }
    }
    .help(ke(title))
    .accessibilityLabel(ke(title))
    .popover(isPresented: $shown, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: 12) {
        Text(ke(title)).font(.headline)
        TextField(ke("Identifier"), text: $text).textFieldStyle(.roundedBorder).onSubmit(commit)
          #if os(iOS) || os(visionOS)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          #endif
        if let error { Text(verbatim: error).font(.caption).foregroundStyle(.red) }
        HStack {
          Button(ke("Cancel")) { shown = false }
          Spacer()
          Button(ke("Confirm"), action: commit).buttonStyle(.borderedProminent)
            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .padding(16)
      .frame(idealWidth: 300)
    }
  }

  private func commit() {
    do {
      try accept(text.trimmingCharacters(in: .whitespacesAndNewlines))
      shown = false
    } catch { self.error = error.localizedDescription }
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
