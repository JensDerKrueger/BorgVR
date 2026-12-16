import SwiftUI

@MainActor
struct KnowledgeScriptView: View {
  @ObservedObject var session: KnowledgeEditorSession
  let scripts: [KnowledgeScript]
  @Binding var selected: String?
  let running: String?
  @State private var editing = false
  @State private var confirmingReset = false
  @State private var confirmingDelete = false

  private var addButton: some View {
    IdentifierButton(title: "New script", icon: "plus", iconOnly: true) { name, _ in
      try create(name, source: "")
    }
  }

  private var current: KnowledgeScript? {
    scripts.first { $0.id == selected } ?? scripts.first { $0.id == running } ?? scripts.first
  }

  var body: some View {
    if let script = current {
      VStack(spacing: 0) {
        HStack(spacing: 10) {
          if scripts.count > 1 {
            Menu {
              ForEach(scripts) { item in
                Button(item.name) { selected = item.id }
              }
            } label: { Text(verbatim: script.name).lineLimit(1) }
          } else {
            Label(script.name, systemImage: "doc.text").lineLimit(1).truncationMode(.middle)
          }
          Spacer(minLength: 0)
          addButton
          IdentifierButton(title: "Duplicate script", icon: "plus.square.on.square",
                           initial: String(script.name.dropLast(4)) + "-copy.gsc", iconOnly: true) { name, _ in
            try create(name, source: script.text)
          }
          if script.original == nil && references(script).isEmpty {
            Button { confirmingDelete = true } label: { Image(systemName: "trash") }
              .help(ke("Delete"))
              .accessibilityLabel(ke("Delete"))
          }
          if script.source != nil, script.original != nil {
            Button { confirmingReset = true } label: { Image(systemName: "arrow.counterclockwise") }
              .help(ke("Restore bundled script"))
              .accessibilityLabel(ke("Restore bundled script"))
          }
          if editing {
            Button(ke("Done")) { editing = false }
          } else {
            Button { editing = true } label: { Image(systemName: "pencil") }
              .help(ke("Edit script"))
              .accessibilityLabel(ke("Edit script"))
          }
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 8)
        if !references(script).isEmpty {
          Text(verbatim: references(script).joined(separator: ", "))
            .font(.caption.monospaced()).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.bottom, 6)
        }
        Divider()
        if editing {
          TextEditor(text: Binding(get: { script.text }, set: { update(script, source: $0) }))
            .font(.system(.body, design: .monospaced))
            .autocorrectionDisabled()
            #if !os(macOS)
            .textInputAutocapitalization(.never)
            #endif
            .padding(8)
        } else if script.source == nil && script.original == nil {
          ContentUnavailableView(ke("Script not found"), systemImage: "doc.questionmark")
        } else {
          ScriptListing(source: script.text, cursor: session.cursor, running: script.id == running)
            .id(script.id)
        }
      }
      .onChange(of: script.id) { editing = script.text.isEmpty && script.source != nil }
      .onChange(of: session.hasDraft) { if !session.hasDraft { editing = false } }
      .onChange(of: running) { if running != nil && !session.hasDraft { editing = false } }
      .confirmationDialog(ke("Delete selected item?"), isPresented: $confirmingDelete) {
        Button(ke("Delete"), role: .destructive) {
          session.edit { $0.removeScript(script.name) }
          selected = nil
        }
        Button(ke("Cancel"), role: .cancel) {}
      }
      .confirmationDialog(ke("Restore bundled script?"), isPresented: $confirmingReset) {
        Button(ke("Restore bundled script"), role: .destructive) {
          update(script, source: nil)
          editing = false
        }
        Button(ke("Cancel"), role: .cancel) {}
      }
    } else {
      ContentUnavailableView {
        Label(ke("No GSC scripts"), systemImage: "doc.text")
      } actions: { addButton }
    }
  }

  private func references(_ script: KnowledgeScript) -> [String] {
    session.document?.scriptReferences.filter { $0.value == script.name }.keys.sorted() ?? []
  }

  private func create(_ name: String, source: String) throws {
    try session.edit { selected = try $0.addScript(name, source: source) }
    editing = source.isEmpty
  }

  private func update(_ script: KnowledgeScript, source: String?) {
    session.edit { document in
      guard let index = document.scripts.firstIndex(where: { $0.id == script.id }) else { return }
      document.scripts[index].source = source == script.original ? nil : source
    }
  }
}

@MainActor
private struct ScriptListing: View {
  let lines: [String]
  let cursor: KnowledgeScriptCursor
  let running: Bool

  init(source: String, cursor: KnowledgeScriptCursor, running: Bool) {
    lines = source.components(separatedBy: .newlines)
    self.cursor = cursor
    self.running = running
  }

  var body: some View {
    let active = running ? cursor.line : nil
    GeometryReader { area in
      ScrollViewReader { reader in
        ScrollView([.horizontal, .vertical]) {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { index in
              let current = index + 1 == active
              HStack(spacing: 8) {
                Image(systemName: "arrowtriangle.right.fill")
                  .font(.caption2).foregroundStyle(.teal).opacity(current ? 1 : 0)
                  .accessibilityHidden(true)
                Text(verbatim: String(index + 1))
                  .foregroundStyle(current ? Color.teal : .secondary)
                  .frame(minWidth: 32, alignment: .trailing)
                Text(verbatim: lines[index])
                  .foregroundStyle(lines[index].drop(while: { $0.isWhitespace }).first == "#" ? Color.secondary : .primary)
                  .fixedSize()
              }
              .padding(.horizontal, 8).padding(.vertical, 3)
              .frame(minWidth: area.size.width, alignment: .leading)
              .background(current ? Color.teal.opacity(0.18) : Color.clear)
              .accessibilityAddTraits(current ? .isSelected : [])
            }
          }
          .font(.system(.callout, design: .monospaced))
          .textSelection(.enabled)
          .padding(.vertical, 6)
        }
        .onChange(of: active, initial: true) { _, line in
          if let line { reader.scrollTo(line - 1) }
        }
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
