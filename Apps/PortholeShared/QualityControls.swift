// SPDX-License-Identifier: Apache-2.0
// Picture quality: the menu, and the suggestion when the connection changes.

import PortholeCore
import SwiftUI

struct QualityMenuItems: View {
    @ObservedObject var model: SessionModel
    @AppStorage(SessionModel.suggestKey) private var suggest = true

    var body: some View {
        Picker("Quality", selection: Binding(get: { model.quality }, set: { model.setQuality($0) })) {
            ForEach(QualityLevel.allCases.reversed()) { Text($0.title).tag($0) }
        }
        .pickerStyle(.inline)
        Toggle("Suggest changes", isOn: $suggest)
    }
}

struct QualitySuggestion: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        if model.state == .connected, let level = model.suggestion {
            let lowering = level == model.quality.lower
            HStack(spacing: 10) {
                Image(systemName: lowering ? "tortoise.fill" : "hare.fill")
                    .foregroundStyle(lowering ? .orange : .green)
                    .accessibilityHidden(true)
                Text(lowering ? String(localized: "Slow connection. Lower the quality?") : String(localized: "Fast connection. Raise the quality?"))
                    .font(.footnote.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(level.title) { model.setQuality(level) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .accessibilityLabel("Change quality to \(level.title)")
                Button { model.dismissSuggestion() } label: { Image(systemName: "xmark").padding(6).contentShape(Rectangle()) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Not now")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 14, style: .continuous))     // white text over any window
            .foregroundStyle(.white)
            .frame(maxWidth: 430)
            .padding(.horizontal, 12)
            .transition(.opacity)
        }
    }
}
