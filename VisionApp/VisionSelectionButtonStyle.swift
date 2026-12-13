import SwiftUI

/// Keep selection, hit testing and the system gaze highlight on one shared shape.
struct VisionSelectionButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled

  var isSelected: Bool
  var tint: Color = .accentColor
  var cornerRadius: CGFloat = 8

  func makeBody(configuration: Configuration) -> some View {
    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    configuration.label
      .foregroundStyle(tint)
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(tint.opacity(configuration.isPressed ? 0.22 : (isSelected ? 0.14 : 0)), in: shape)
      .clipShape(shape)
      .contentShape([.interaction, .hoverEffect], shape)
      .hoverEffect(.highlight, isEnabled: isEnabled)
      .opacity(isEnabled ? 1 : 0.45)
      .accessibilityAddTraits(isSelected ? .isSelected : [])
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
