import SwiftUI

#if os(macOS) || os(iOS)
enum ScreenControlAppearance {
  static func datasetTitleColor(isStreaming: Bool, colorScheme: ColorScheme) -> Color {
    guard isStreaming else { return .primary }
    return colorScheme == .dark
      ? Color(red: 1, green: 0.45, blue: 0.4)
      : Color(red: 0.6, green: 0.08, blue: 0.08)
  }

  static var surface: Color {
    #if os(macOS)
    Color(nsColor: .controlBackgroundColor)
    #else
    Color(uiColor: .secondarySystemBackground)
    #endif
  }
}

struct ScreenControlButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled
  var accent: Color = .secondary
  var isSelected = false
  var showsAccent = false
  var horizontalPadding: CGFloat = 8
  var verticalPadding: CGFloat = 5
  var minimumHeight: CGFloat = 28

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(configuration.role == .destructive ? Color.red : .primary)
      .padding(.horizontal, horizontalPadding)
      .padding(.vertical, verticalPadding)
      .frame(minHeight: minimumHeight)
      .background {
        RoundedRectangle(cornerRadius: 6)
          .fill(ScreenControlAppearance.surface)
        RoundedRectangle(cornerRadius: 6)
          .fill(accent.opacity(isSelected ? 0.12 : 0))
      }
      .overlay {
        RoundedRectangle(cornerRadius: 6)
          .strokeBorder(isSelected ? accent : Color.primary.opacity(0.2), lineWidth: isSelected ? 2 : 1)
      }
      .overlay(alignment: .bottom) {
        if showsAccent {
          Capsule().fill(accent).frame(width: 18, height: 2).padding(.bottom, 3)
        }
      }
      .opacity(!isEnabled ? 0.45 : configuration.isPressed ? 0.7 : 1)
  }
}
#endif

extension View {
  @ViewBuilder
  func screenControlButtons() -> some View {
    #if os(macOS) || os(iOS)
    buttonStyle(ScreenControlButtonStyle())
    #else
    self
    #endif
  }

  @ViewBuilder
  func screenControlMenu() -> some View {
    #if os(macOS) || os(iOS)
    foregroundStyle(.primary)
      .tint(.primary)
      .buttonStyle(.plain)
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .background(ScreenControlAppearance.surface, in: RoundedRectangle(cornerRadius: 6))
      .overlay {
        RoundedRectangle(cornerRadius: 6)
          .strokeBorder(Color.primary.opacity(0.2), lineWidth: 1)
      }
    #else
    self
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
