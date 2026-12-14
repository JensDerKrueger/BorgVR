import Foundation

/// Local UI preferences, deliberately independent of SharePlay and automation state.
struct InterfaceVisibility: Equatable {
  enum Interaction: String, CaseIterable, Identifiable {
    case model, clipping, transferEditing, drawing, objectPlacement, measurement, volumeEditing
    var id: String { rawValue }
    var bit: Int { 1 << Self.allCases.firstIndex(of: self)! }
    var title: String {
      switch self {
        case .model: "Model"
        case .clipping: "Clipping"
        case .transferEditing: "Transfer"
        case .drawing: "Draw"
        case .objectPlacement: "Place"
        case .measurement: "measurement_window_title"
        case .volumeEditing: "Edit Volume"
      }
    }
    var icon: String {
      switch self {
        case .model: "move.3d"
        case .clipping: "viewfinder"
        case .transferEditing: "slider.horizontal.3"
        case .drawing: "scribble"
        case .objectPlacement: "cube"
        case .measurement: "ruler"
        case .volumeEditing: "eraser"
      }
    }
  }

  enum Panel: Int, CaseIterable, Identifiable {
    case lighting, transfer, objects, measurements, brush
    var id: Int { rawValue }
    var bit: Int { 1 << rawValue }
    var title: String {
      switch self {
        case .lighting: "Lighting"
        case .transfer: "Transfer / Isovalue Editor"
        case .objects: "Objects"
        case .measurements: "measurement_window_title"
        case .brush: "Brush"
      }
    }
  }

  static let defaultRenderModes = 0b00111 // 1D, 1D with lighting, isovalue
  static let allRenderModes = 0b11111
  static let allInteractions = 127
  static let allPanels = 31
  var renderModes = defaultRenderModes
  var interactions = allInteractions
  var panels = allPanels
  var showsResets = true
  var showsPanels = true
  var uses2DTransferFunction = false

  var renderModeIDs: [UInt8] {
    let mask = renderModes & Self.allRenderModes
    return (0..<5).filter { (mask == 0 ? 1 : mask) & (1 << $0) != 0 }.map(UInt8.init)
  }
  /// A shared active mode is visible for context, without becoming a local choice.
  func displayedRenderModeIDs(active: UInt8, inSharePlay: Bool) -> [UInt8] {
    let allowed = renderModeIDs
    guard inSharePlay, active < 5, !allowed.contains(active) else { return allowed }
    return (allowed + [active]).sorted()
  }
  var interactionModes: [Interaction] {
    var mask = interactions & Self.allInteractions
    if uses2DTransferFunction { mask &= ~Interaction.transferEditing.bit }
    return Interaction.allCases.filter { (mask == 0 ? 1 : mask) & $0.bit != 0 }
  }
  func allowsInteraction(_ rawValue: String) -> Bool {
    interactionModes.contains { $0.rawValue == rawValue }
  }
  func showsPanel(_ panel: Panel) -> Bool { showsPanels && panels & panel.bit != 0 }
  /// Screen clients have no independent stylus/controller modes that need these panels.
  func showsScreenPanel(_ panel: Panel) -> Bool {
    guard showsPanel(panel) else { return false }
    switch panel {
      case .lighting: return true
      // The editor is still available when only the on-volume gesture is disabled.
      case .transfer: return interactions & Interaction.transferEditing.bit != 0
      case .objects: return interactionModes.contains(.drawing) || interactionModes.contains(.objectPlacement)
      case .measurements: return interactionModes.contains(.measurement)
      case .brush: return interactionModes.contains(.volumeEditing)
    }
  }
  var hasPanels: Bool { showsPanels && panels & Self.allPanels != 0 }
  var hasScreenPanels: Bool { Panel.allCases.contains(where: showsScreenPanel) }
  var isCustomized: Bool { self != Self(uses2DTransferFunction: uses2DTransferFunction) }

  /// Dataset-specific controls are hidden without changing the saved UI preferences.
  func forDataset(supportsTransferFunctions: Bool, uses2DTransferFunction: Bool = false) -> Self {
    var result = self
    result.uses2DTransferFunction = uses2DTransferFunction
    guard !supportsTransferFunctions else { return result }
    result.interactions = interactionModes.reduce(0) { $0 | $1.bit } & ~Interaction.transferEditing.bit
    if result.interactions == 0 { result.interactions = Interaction.model.bit }
    result.panels &= ~(Panel.lighting.bit | Panel.transfer.bit)
    return result
  }

  mutating func setRenderMode(_ id: UInt8, enabled: Bool) {
    guard id < 5 else { return }
    let bit = 1 << Int(id)
    let mask = renderModeIDs.reduce(0) { $0 | (1 << Int($1)) }
    let updated = enabled ? mask | bit : mask & ~bit
    if updated != 0 { renderModes = updated }
  }
  mutating func setInteraction(_ mode: Interaction, enabled: Bool) {
    let mask = interactionModes.reduce(0) { $0 | $1.bit }
    let updated = enabled ? mask | mode.bit : mask & ~mode.bit
    if updated != 0 { interactions = updated }
  }
  mutating func setPanel(_ panel: Panel, enabled: Bool) {
    panels = enabled ? panels | panel.bit : panels & ~panel.bit
  }
}

protocol InterfaceVisibilitySettings: AnyObject {
  var uiRenderModes: Int { get set }
  var uiInteractionModes: Int { get set }
  var uiPanelButtons: Int { get set }
  var showModeResetButtons: Bool { get set }
  var showPanelButtons: Bool { get set }
}

extension InterfaceVisibilitySettings {
  var interfaceVisibility: InterfaceVisibility {
    get {
      InterfaceVisibility(renderModes: uiRenderModes, interactions: uiInteractionModes,
        panels: uiPanelButtons, showsResets: showModeResetButtons, showsPanels: showPanelButtons)
    }
    set {
      uiRenderModes = newValue.renderModes
      uiInteractionModes = newValue.interactions
      uiPanelButtons = newValue.panels
      showModeResetButtons = newValue.showsResets
      showPanelButtons = newValue.showsPanels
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
