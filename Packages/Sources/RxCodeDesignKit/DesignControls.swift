import RxCodeCore
import SwiftUI

extension DesignNodeView {
    private func binding<T>(_ read: @escaping (JSONValue?) -> T, _ write: @escaping (T) -> JSONValue) -> Binding<T> {
        Binding(get: { read(node.stateKey.flatMap { runtime.state[$0] }) }, set: { value in
            if let key = node.stateKey { runtime.run([.setState(key, write(value))]) }
            runtime.run(node.actions)
        })
    }

    @ViewBuilder var controls: some View {
        let style = node.props["style"]?.stringValue
        switch node.kind {
        case .button:
            let button = Button(role: style == "destructive" ? .destructive : nil) {
                runtime.run(node.actions)
            } label: {
                if let symbol = node.props["symbol"]?.stringValue { Label(node.label, systemImage: symbol) }
                else { Text(node.label) }
            }
            #if os(macOS)
            if device != .mac { button.buttonStyle(QuickPhoneButton(style: style)) }
            else { nativeButton(button, style: style) }
            #else
            nativeButton(button, style: style)
            #endif
        case .toggle:
            let toggle = Toggle(node.label, isOn: binding({ $0?.boolValue ?? false }, JSONValue.bool))
            #if os(macOS)
            if device != .mac { toggle.toggleStyle(QuickPhoneSwitch()) }
            else { toggle.toggleStyle(.switch) }
            #else
            toggle.toggleStyle(.switch)
            #endif
        case .textField:
            let field = TextField(node.props["placeholder"]?.stringValue ?? node.label,
                                  text: binding({ $0?.stringValue ?? "" }, JSONValue.string))
            switch style {
            case "rounded": field.textFieldStyle(.roundedBorder)
            case "search":
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    field.textFieldStyle(.plain)
                }.padding(8).background(.quaternary, in: .rect(cornerRadius: 9))
            default: field.textFieldStyle(.plain)
            }
        case .picker:
            let options = (node.props["options"]?.arrayValue ?? []).compactMap(\.stringValue)
            let picker = Picker(node.label, selection: binding({ $0?.stringValue ?? options.first ?? "" }, JSONValue.string)) {
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            if style == "segmented" { picker.pickerStyle(.segmented) } else { picker.pickerStyle(.menu) }
        case .slider:
            let lower = node.props["min"]?.numberValue ?? 0
            let upper = max(lower + 0.001, node.props["max"]?.numberValue ?? 1)
            Slider(value: binding({ min(upper, max(lower, $0?.numberValue ?? lower)) }, JSONValue.number), in: lower...upper) { Text(node.label) }
        default: EmptyView()
        }
    }

    @ViewBuilder private func nativeButton<Content: View>(_ button: Content, style: String?) -> some View {
        switch style {
        case "bordered": button.buttonStyle(.bordered)
        case "borderedProminent": button.buttonStyle(.borderedProminent)
        case "plain": button.buttonStyle(.plain)
        default: button
        }
    }
}

#if os(macOS)
private struct QuickPhoneButton: ButtonStyle {
    let style: String?
    func makeBody(configuration: Configuration) -> some View {
        let tint: Color = style == "destructive" ? .red : .accentColor
        let filled = style == "borderedProminent"
        configuration.label
            .font(.system(size: 17, weight: filled ? .semibold : .regular))
            .padding(.horizontal, 12).frame(minHeight: 38)
            .foregroundStyle(filled ? .white : tint)
            .background(filled ? tint : style == "bordered" ? tint.opacity(0.13) : .clear, in: .rect(cornerRadius: 10))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private struct QuickPhoneSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 12)
            Capsule().fill(configuration.isOn ? Color.green : .secondary.opacity(0.36))
                .frame(width: 51, height: 31)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(.white).shadow(radius: 1, y: 1).padding(2)
                }
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}
#endif

