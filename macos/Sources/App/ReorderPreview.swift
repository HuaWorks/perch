import SwiftUI

/// Compact drag image so the pointer and the destination remain visible on a narrow panel.
struct ReorderPreview: View {
    let title: String
    let icon: Image

    var body: some View {
        HStack(spacing: 8) {
            icon.resizable().scaledToFit().frame(width: 18, height: 18)
            Text(title).font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(Capsule().fill(Color(red: 0.14, green: 0.18, blue: 0.22)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.23)))
        .fixedSize()
    }
}
