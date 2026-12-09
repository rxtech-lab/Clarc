import RxCodeCore
import SwiftUI

/// Shared one-time platform picker sheet for first-time Design Studio creation.
struct DesignPlatformPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let mode: DesignCreationMode
    let onConfirm: (DesignPlatform) -> Void
    @State private var selected: DesignPlatform = .web

    private var modeSummary: String {
        switch mode {
        case .draftWithAgent:
            "Choose a platform once for this design. The agent will draft the first version for that platform."
        case .startFromScratch:
            "Choose a platform once for this design. Design Studio will open a blank starter for that platform."
        }
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(modeSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(spacing: 10) {
                    ForEach(DesignPlatform.allCases) { platform in
                        platformRow(platform)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle("Create a design")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { dismiss() }
                        .accessibilityIdentifier("design-platform-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selected.createButtonTitle) {
                        onConfirm(selected)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("design-platform-confirm")
                }
            }
        }
        .frame(minWidth: 460, idealWidth: 500, minHeight: 380, idealHeight: 410, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("design-platform-picker")
    }

    private func platformRow(_ platform: DesignPlatform) -> some View {
        let isSelected = selected == platform
        return Button {
            selected = platform
        } label: {
            HStack(spacing: 14) {
                Image(systemName: platform.systemImage)
                    .font(.title2)
                    .frame(width: 32)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)

                VStack(alignment: .leading, spacing: 3) {
                    Text(platform.displayName)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(platform.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary.opacity(0.5))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.18), lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("design-platform-\(platform.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
