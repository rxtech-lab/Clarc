# Agent features

RxAgentSDK exports `RxAgentManagement` for `AgentInterface`, `AgentOperations`, `AgentCapacity` and `AgentAvatar`, and `AgentManagementUI` for the renderer and action list. RxCode currently vendors these two modules and their tests in Packages because RxAgentSDK 1.6.1 predates them. When upgrading to a version that exports both, remove the three vendored targets and their source directories, keep the RxAgentSDK product in RxCodeChatKit and update both dependency pins together.

## Adding a provider

Implement `AgentInterface` with a stable provider, account and agent key, an avatar source, advertised capacities and typed feature handlers. Register only operations the current host can perform. The default methods dispatch to the registered handlers. A disabled operation stays visible. An unregistered or unadvertised operation stays hidden. Rebuild the value when the profile, permissions, connection or session changes. The host owns navigation, confirmation, credentials and lifecycle.

`AgentAvatarSource` supplies a pose-specific portrait, frames or atlas, with a symbol or initials fallback. Change its revision when the artwork changes. The renderer cancels stale requests and respects Reduce Motion.

## Transport

The Flowcy profile formatter supplies `capacities` on each cloud contact, including profile updates. Mac agents send the same field in the paired hub snapshot. Identifiers match the Swift raw values. A missing field selects legacy actions, an empty list enables no advertised features, and clients ignore unknown values. Device policy, active call availability and backend authorization still apply.

The client reserves `remoteDesktop` and `voiceChat` for future Flowcy sessions. Both stay out of the server list until Flowcy can issue a short-lived single-use HTTPS URL on its own origin. The client uses authenticated POST `/api/v1/agent/cloud/agents/{agentId}/sessions` with `{"version":"1","feature":"voiceChat"}` or `remoteDesktop` as the feature. A successful response has a `url` field. The system browser opens the session, which must enforce access and revocation on the server. Paired Mac viewing and calls continue using the native transports.
