import SwiftUI

/// Colors describe review states, never the workspace, its selection, or an available action.
enum WorkspaceTone: CaseIterable {
  case neutral, progress, positive, merged, attention, negative, pendingPublication

  private var colors: (lightInk: UInt32, lightFill: UInt32, darkInk: UInt32, darkFill: UInt32) {
    switch self {
    case .neutral: (0x485563, 0xEBEFF2, 0xCAD2DD, 0x29323D)
    case .progress: (0x114F85, 0xE3F0FE, 0xABD6FF, 0x133451)
    case .positive: (0x205B3C, 0xE2F3E8, 0xA0E2B8, 0x193C2C)
    case .merged: (0x5B398F, 0xF0E9FC, 0xD8BBFF, 0x392850)
    case .attention: (0x764509, 0xFFF0CC, 0xFFDB8F, 0x48340F)
    case .negative: (0x932A36, 0xFFE9E9, 0xFFB8BA, 0x50262F)
    case .pendingPublication: (0x402700, 0xFFD166, 0x392700, 0xE8B54C)
    }
  }

  /// Pending publication has dark ink in both appearances; always pair it with its amber fill.
  var ink: Color { Self.adaptive(light: colors.lightInk, dark: colors.darkInk) }
  var fill: Color { Self.adaptive(light: colors.lightFill, dark: colors.darkFill) }

  private static func adaptive(light: UInt32, dark: UInt32) -> Color {
    Color(
      nsColor: NSColor(name: nil) { appearance in
        let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(
          srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
          blue: CGFloat(rgb & 255) / 255, alpha: 1)
      })
  }
}

extension View {
  func workspaceBadge(_ tone: WorkspaceTone) -> some View {
    self.fontWeight(tone == .pendingPublication ? .bold : .medium)
      .foregroundStyle(tone.ink)
      .padding(.horizontal, 6).padding(.vertical, 2)
      .background(tone.fill, in: Capsule())
  }
}
