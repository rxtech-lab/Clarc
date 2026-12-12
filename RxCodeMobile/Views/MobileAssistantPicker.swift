import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileAssistantPicker: View, Equatable {
    struct Item: Identifiable, Equatable {
        let id: UUID
        let name: String
        let symbol: String
        let colorHex: String
        let lookID: String?
        let activity: AgentActivitySnapshot
        let spritePNG: Data?
        let avatarPNG: Data?
    }

    let selectedID: UUID?
    let items: [Item]
    let desktopKey: String
    let onOpen: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selectedID == rhs.selectedID
            && lhs.items == rhs.items
            && lhs.desktopKey == rhs.desktopKey
    }

    var body: some View {
        let selectedItem = items.first { $0.id == selectedID }
        let name = selectedItem?.name ?? String(localized: "Flowcy")
        Button {
            MobileHaptics.buttonTap()
            onOpen()
        } label: {
            HStack(spacing: 6) {
                if let item = selectedItem {
                    MobileAgentAvatar(
                        symbol: item.symbol,
                        colorHex: item.colorHex,
                        picture: MobileAgentPictures.image(item.avatarPNG, agentID: item.id, host: desktopKey),
                        lookID: item.lookID,
                        sprite: MobileAgentPictures.image(item.spritePNG, agentID: item.id, host: desktopKey),
                        activity: item.activity,
                        size: 40
                    )
                    .clipShape(Circle())
                } else {
                    Image(systemName: "sparkles").foregroundStyle(.tint)
                }
                Text(name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Choose assistant")
        .accessibilityValue(name)
        .accessibilityIdentifier("assistant-picker")
    }
}

/// Switches between Flowcy and the Mac's agents. It's a sheet presented from
/// `MobileAssistantView` rather than a popover anchored in the toolbar:
/// new messages rebuild the navigation bar items, which tore down the
/// popover's anchor and re-presented it scrolled back to the top.
struct MobileAssistantPickerSheet: View, Equatable {
    let selectedID: UUID?
    let items: [MobileAssistantPicker.Item]
    let isPaired: Bool
    let desktopName: String
    let desktopKey: String
    let onSelect: (String) -> Void
    let onAction: () -> Void
    let onClose: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selectedID == rhs.selectedID
            && lhs.items == rhs.items
            && lhs.isPaired == rhs.isPaired
            && lhs.desktopName == rhs.desktopName
            && lhs.desktopKey == rhs.desktopKey
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    assistantRow(id: nil, name: String(localized: "Flowcy")) {
                        Image(systemName: "sparkles").foregroundStyle(.tint)
                    }
                }
                if !items.isEmpty {
                    Section {
                        ForEach(items) { item in
                            assistantRow(id: item.id, name: item.name) {
                                MobileAgentAvatar(
                                    symbol: item.symbol,
                                    colorHex: item.colorHex,
                                    picture: MobileAgentPictures.image(item.avatarPNG, agentID: item.id, host: desktopKey),
                                    lookID: item.lookID,
                                    sprite: MobileAgentPictures.image(item.spritePNG, agentID: item.id, host: desktopKey),
                                    activity: item.activity,
                                    size: 28
                                )
                            }
                        }
                    } header: {
                        Text(desktopName.isEmpty ? String(localized: "Agents") : desktopName)
                    }
                }
                Section {
                    Button {
                        MobileHaptics.buttonTap()
                        onAction()
                    } label: {
                        Label(isPaired ? "New Agent…" : "Connect a Mac to Use Agents",
                              systemImage: isPaired ? "plus" : "laptopcomputer")
                    }
                }
            }
            .accessibilityIdentifier("assistant-picker-list")
            .navigationTitle("Choose Assistant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        MobileHaptics.buttonTap()
                        onClose()
                    }
                }
            }
        }
    }

    private func assistantRow<Icon: View>(id: UUID?, name: String, @ViewBuilder icon: () -> Icon) -> some View {
        Button {
            onSelect(id?.uuidString ?? "")
        } label: {
            HStack(spacing: 8) {
                icon().frame(width: 28)
                Text(name).foregroundStyle(.primary)
                Spacer(minLength: 8)
                if selectedID == id {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selectedID == id ? .isSelected : [])
    }
}
