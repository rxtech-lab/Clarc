import AppKit
import RxCodeCore
import SwiftUI

struct CodingPlanImplementationModelPicker: View {
    @Environment(AppState.self) private var appState
    @Binding var model: AgentModel

    var body: some View {
        LabeledContent("Model") {
            ModelPopUp(model: $model, sections: appState.codingModelSections)
                .fixedSize()
        }
    }
}

private struct ModelPopUp: NSViewRepresentable {
    @Binding var model: AgentModel
    let sections: [AgentModelSection]

    func makeCoordinator() -> Coordinator { Coordinator(model: $model) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let coordinator = context.coordinator
        let menu = NSMenu()
        menu.delegate = coordinator
        let button = NSPopUpButton(
            popUpMenu: menu,
            target: coordinator,
            action: #selector(Coordinator.selectModel(_:))
        )
        button.setAccessibilityLabel(String(localized: "Model"))
        button.setAccessibilityIdentifier("coding-plan-implementation-model")
        coordinator.button = button
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.update(model: $model, sections: sections)
    }

    final class Coordinator: NSObject, NSMenuDelegate {
        weak var button: NSPopUpButton?
        private var model: Binding<AgentModel>
        private var sections: [AgentModelSection] = []
        private var displayedSections: [AgentModelSection]?
        private var displayedFallback: AgentModel?
        private var isTracking = false

        init(model: Binding<AgentModel>) { self.model = model }

        func update(model: Binding<AgentModel>, sections: [AgentModelSection]) {
            self.model = model
            self.sections = sections
            refresh()
        }

        func menuWillOpen(_ menu: NSMenu) { isTracking = true }

        func menuDidClose(_ menu: NSMenu) {
            isTracking = false
            // Let AppKit finish dispatching any selection before applying a catalog update.
            DispatchQueue.main.async { [weak self] in self?.refresh() }
        }

        @objc func selectModel(_ sender: NSPopUpButton) {
            guard let key = sender.selectedItem?.representedObject as? String else { return }
            if let choice = sections.lazy.flatMap(\.models).first(where: { $0.key == key }) {
                model.wrappedValue = choice
            }
        }

        private func refresh() {
            guard !isTracking, let button, let menu = button.menu else { return }
            let selected = model.wrappedValue
            let fallback = sections.contains { $0.models.contains { $0.key == selected.key } } ? nil : selected
            if displayedSections != sections || displayedFallback != fallback {
                menu.removeAllItems()
                if let fallback { menu.addItem(makeItem(fallback)) }
                for section in sections {
                    if menu.numberOfItems > 0 { menu.addItem(.separator()) }
                    menu.addItem(.sectionHeader(title: section.title))
                    for choice in section.models { menu.addItem(makeItem(choice)) }
                }
                displayedSections = sections
                displayedFallback = fallback
                button.invalidateIntrinsicContentSize()
            }

            if button.selectedItem?.representedObject as? String != selected.key {
                button.select(menu.items.first { $0.representedObject as? String == selected.key })
            }
        }

        private func makeItem(_ choice: AgentModel) -> NSMenuItem {
            let item = NSMenuItem(title: choice.displayName, action: nil, keyEquivalent: "")
            item.representedObject = choice.key
            return item
        }
    }
}
