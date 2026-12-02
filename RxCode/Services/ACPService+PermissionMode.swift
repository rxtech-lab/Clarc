import Foundation
import RxCodeCore
import os

// MARK: - Native Auto Mode

extension ACPService {

    /// How an ACP agent exposes its session mode, discovered from `session/new`.
    /// Newer agents publish a `SessionConfigOption` with `category: "mode"`;
    /// older ones publish `modes: {currentModeId, availableModes}`.
    struct ModeSelector: Sendable, Equatable {
        enum Transport: Sendable, Equatable {
            /// `session/set_mode` with `modeId`.
            case sessionMode
            /// `session/set_config_option` with this `configId`.
            case configOption(id: String)
        }

        let transport: Transport
        /// The agent's own auto mode, if it has one.
        let autoModeId: String?
        /// The mode the agent started in. Restored when RxCode leaves Auto.
        let baselineModeId: String?
        var currentModeId: String?

        var isAutoActive: Bool {
            autoModeId != nil && currentModeId == autoModeId
        }
    }

    /// True for the mode an agent names "auto" (Claude's classifier mode, codex-acp's
    /// workspace-write preset). Matches the id or the display name.
    nonisolated static func isAutoMode(id: String?, name: String?) -> Bool {
        id?.lowercased() == "auto" || name?.lowercased() == "auto"
    }

    nonisolated static func parseModeSelector(from result: JSONValue) -> ModeSelector? {
        let object = result.objectValue ?? [:]
        if let configOptions = object["configOptions"]?.arrayValue {
            for option in configOptions {
                guard let obj = option.objectValue,
                      obj["category"]?.stringValue == "mode",
                      obj["type"]?.stringValue == "select",
                      let configId = obj["id"]?.stringValue,
                      let values = obj["options"]?.arrayValue
                else { continue }
                let flattened = values.flatMap { entry -> [[String: JSONValue]] in
                    guard let entryObj = entry.objectValue else { return [] }
                    if let group = entryObj["options"]?.arrayValue { return group.compactMap(\.objectValue) }
                    return [entryObj]
                }
                let auto = flattened.first {
                    isAutoMode(id: $0["value"]?.stringValue, name: $0["name"]?.stringValue)
                }?["value"]?.stringValue
                let current = obj["currentValue"]?.stringValue
                return ModeSelector(transport: .configOption(id: configId), autoModeId: auto,
                                    baselineModeId: current, currentModeId: current)
            }
        }
        if let modes = object["modes"]?.objectValue,
           let available = modes["availableModes"]?.arrayValue {
            let auto = available.compactMap(\.objectValue).first {
                isAutoMode(id: $0["id"]?.stringValue, name: $0["name"]?.stringValue)
            }?["id"]?.stringValue
            let current = modes["currentModeId"]?.stringValue
            return ModeSelector(transport: .sessionMode, autoModeId: auto,
                                baselineModeId: current, currentModeId: current)
        }
        return nil
    }

    /// The mode the agent should be in for `permissionMode`: its own auto mode when
    /// RxCode is in Auto, otherwise the mode it started in.
    nonisolated static func targetModeId(for permissionMode: PermissionMode, selector: ModeSelector) -> String? {
        if permissionMode == .auto, let auto = selector.autoModeId { return auto }
        return selector.baselineModeId
    }

    /// Switch the agent into (or out of) its native auto mode before a prompt.
    /// Best-effort: a failure is logged and the turn continues in the current mode,
    /// where RxCode prompts for any permission request.
    func applyPermissionMode(key: String, agentSessionId: String, permissionMode: PermissionMode) async {
        guard let selector = sessions[key]?.modeSelector,
              let target = Self.targetModeId(for: permissionMode, selector: selector),
              target != selector.currentModeId
        else { return }
        let method: String
        var params: [String: JSONValue] = ["sessionId": .string(agentSessionId)]
        switch selector.transport {
        case .sessionMode:
            method = "session/set_mode"
            params["modeId"] = .string(target)
        case .configOption(let id):
            method = "session/set_config_option"
            params["configId"] = .string(id)
            params["value"] = .string(target)
        }
        do {
            _ = try await sendRequest(key: key, method: method, params: params)
            mutateSession(key) { $0.modeSelector?.currentModeId = target }
            logger.info("[ACP] mode → \(target, privacy: .public) for permission \(permissionMode.rawValue, privacy: .public)")
        } catch {
            logger.warning("[ACP] \(method, privacy: .public) failed for mode \(target, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Track mode changes the agent makes itself (e.g. leaving plan mode).
    func recordAgentModeUpdate(key: String, update: [String: JSONValue]) {
        let modeId = update["currentModeId"]?.stringValue ?? update["modeId"]?.stringValue
        guard let modeId else { return }
        mutateSession(key) { $0.modeSelector?.currentModeId = modeId }
    }
}
