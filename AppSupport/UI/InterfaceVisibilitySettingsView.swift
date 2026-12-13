import SwiftUI

struct InterfaceVisibilitySettingsView: View {
  @Binding var visibility: InterfaceVisibility

  var body: some View {
    group("Visible rendering modes") {
      ForEach(RenderMode.allCases) { mode in
        Toggle(mode.description, isOn: Binding(
          get: { visibility.renderModeIDs.contains(mode.rawValue) },
          set: { visibility.setRenderMode(mode.rawValue, enabled: $0) }
        ))
        .disabled(visibility.renderModeIDs == [mode.rawValue])
      }
    }
    group("Interaction controls") {
      Toggle("Show reset buttons", isOn: $visibility.showsResets)
      ForEach(InterfaceVisibility.Interaction.allCases) { mode in
        Toggle(LocalizedStringKey(mode.title), isOn: Binding(
          get: { visibility.interactionModes.contains(mode) },
          set: { visibility.setInteraction(mode, enabled: $0) }
        ))
        .disabled(visibility.interactionModes == [mode])
      }
    }
    group("Panel buttons") {
      Toggle("Show panel button row", isOn: $visibility.showsPanels)
      ForEach(InterfaceVisibility.Panel.allCases) { panel in
        Toggle(LocalizedStringKey(panel.title), isOn: Binding(
          get: { visibility.panels & panel.bit != 0 },
          set: { visibility.setPanel(panel, enabled: $0) }
        ))
        .disabled(!visibility.showsPanels)
      }
    }
  }

  @ViewBuilder
  private func group<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
#if os(macOS)
    VStack(alignment: .leading, spacing: 14) {
      Divider().padding(.vertical, 8)
      Text(title).font(.headline)
      content()
    }
#else
    Section(title) { content() }
#endif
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
