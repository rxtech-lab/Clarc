import AppKit
import Foundation
import Observation
import os
import RxAuthSwift
import RxCodeCore
import RxCodeExtensionBuild
import RxCodeExtensionDistribution
import RxCodeExtensionSDK

typealias ExtensionCatalogItem = CatalogExtensionRelease

@MainActor @Observable final class ExtensionCatalogController {
    static let shared = ExtensionCatalogController()
    private var catalogReleases: [ExtensionCatalogItem] = []
    private var catalogAccountID: String?
    var available: [ExtensionCatalogItem] {
        catalogAccountID == appState?.rxUser?.id ? catalogReleases : []
    }
    private(set) var installed: [String: InstalledExtensionMetadata] = [:]
    private(set) var disabledIDs = Set<String>()
    private(set) var unknownSigningKeyUpdates = Set<String>()
    private(set) var revocationsRefreshedAt: Date?
    private(set) var needsSystemEnablement = Set<String>()
    var enablementRequested = false
    @ObservationIgnored private var backgroundInstalls = Set<String>()
    @ObservationIgnored private var preparedSeeds = Set<String>()
    @ObservationIgnored private var sceneActivations: [URL: [String: Task<Void, Error>]] = [:]
    @ObservationIgnored private var usageActivations: [URL: [String: Task<Void, Error>]] = [:]
    @ObservationIgnored private var adapterActivations: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private var adapterSeeds: [String: Task<Void, Error>] = [:]

    @ObservationIgnored private var service: ExtensionCatalogService?
    @ObservationIgnored private var starting: Task<ExtensionCatalogService, Error>?
    @ObservationIgnored private var policy: ExtensionRevocationStore?
    @ObservationIgnored private var installationWorkspace: [String: URL] = [:]
    @ObservationIgnored private var refreshing: Task<Void, Error>?
    @ObservationIgnored private let usageStates = NSHashTable<AppState>.weakObjects()
    @ObservationIgnored weak var appState: AppState? {
        didSet { if let appState { usageStates.add(appState) } }
    }
    private let logger = Logger(subsystem: "app.rxlab.flowcy.code", category: "Extensions")

    private func initialize() async throws -> ExtensionCatalogService {
        guard ExtensionPluginAPI.v2Enabled else { throw ExtensionVerificationError.unknownKey }
        if let service { return service }
        if let starting { return try await starting.value }
        let task = Task { try await makeService() }
        starting = task
        defer { starting = nil }
        let initialized = try await task.value
        service = initialized
        return initialized
    }

    private func makeService() async throws -> ExtensionCatalogService {
        let support = AppSupport.bundleScopedURL
        let productionFile = support.appending(path: "extension-revocations.json")
        let primaryPolicy: ExtensionRevocationStore
        let authenticatedCatalog = FlowcyExtensionCatalog { [weak self] forceRefresh in
            await self?.catalogAccessToken(forceRefresh: forceRefresh)
        }
        let remote: FlowcyExtensionCatalog
        var catalogKeys = ExtensionTrust.rxlabPublicKeys
        let bundledPolicy: BundledExtensionPolicy?
        #if DEBUG
        let developmentPolicy = try ExtensionRevocationStore(file: support.appending(path: "DebugExtensions/extension-revocations.json"),
                                                             publicKey: ExtensionTrust.debugRevocationKey)
        try await developmentPolicy.migrateSignedBaseline(from: productionFile)
        if let key = ExtensionTrust.revocationPublicKey {
            primaryPolicy = try ExtensionRevocationStore(file: productionFile, publicKey: key)
        } else {
            primaryPolicy = developmentPolicy
        }
        let override = UserDefaults.standard.string(forKey: "RxCodeExtensionCatalogURL").flatMap(URL.init(string:))
        let isFixtureCatalog = ["127.0.0.1", "localhost", "::1", "[::1]"].contains(override?.host?.lowercased() ?? "")
        if isFixtureCatalog { catalogKeys = ExtensionTrust.debugKeys }
        remote = override.map { FlowcyExtensionCatalog(testBaseURL: $0) } ?? authenticatedCatalog
        bundledPolicy = BundledExtensionPolicy(keyIDs: Set(ExtensionTrust.debugKeys.keys), store: developmentPolicy,
                                               useForCatalog: isFixtureCatalog)
        #else
        guard let key = ExtensionTrust.revocationPublicKey else { throw ExtensionVerificationError.unknownKey }
        primaryPolicy = try ExtensionRevocationStore(file: productionFile, publicKey: key)
        remote = authenticatedCatalog
        bundledPolicy = nil
        #endif
        let service = ExtensionCatalogService(support: support, keys: ExtensionTrust.verificationKeys,
            revocations: primaryPolicy, catalog: remote, developerIDSignedKeys: ExtensionTrust.developerIDSignedKeys,
            catalogKeys: catalogKeys, bundledPolicy: bundledPolicy, activate: { [weak self] release in
                guard let self else { throw CancellationError() }
                try await self.activateForInstall(release)
            }, deactivate: { release in
                await AgentExtensionRuntime.shared.closeSessions(bundleIdentifier: release.envelope.id + ".service")
                // LSRegisterURL registers an item. Launch Services' unregister operation is provided by lsregister.
                let utility = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
                try await Task.detached { _ = try ExtensionCompiler.run(utility, ["-u", release.container.path]) }.value
            }, blocked: { [weak self] id in
                await self?.blockUsageProvider(id)
            })
        self.policy = bundledPolicy?.useForCatalog == true ? bundledPolicy?.store : primaryPolicy
        if let base = Bundle.main.url(forResource: "revocations", withExtension: "json", subdirectory: "BundledExtensions") {
            do {
                let signature = try String(contentsOf: base.appendingPathExtension("sig"), encoding: .utf8)
                try await service.seedBaseline(data: Data(contentsOf: base), signature: signature.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch {
                logger.error("Bundled revocation baseline rejected: \(error.localizedDescription, privacy: .public)")
            }
        }
        return service
    }

    private func catalogAccessToken(forceRefresh: Bool) async -> String? {
        guard let auth = appState?.rxAuth, auth.isAuthenticated, let accountID = auth.user?.id else { return nil }
        let token = await auth.accessToken(forceRefresh: forceRefresh)
        guard appState?.rxAuth === auth, auth.isAuthenticated, auth.user?.id == accountID else { return nil }
        return token
    }

    private func blockUsageProvider(_ id: String) async {
        AgentExtensionRuntime.shared.closeSessions(bundleIdentifier: id + ".service")
        for state in usageStates.allObjects {
            await state.markUsageExtension(id, manifest: installed[id]?.manifest, status: .blocked)
        }
    }

    func refresh() async throws {
        if let refreshing { return try await refreshing.value }
        let task = Task<Void, Error> {
            let service = try await initialize()
            do { try await service.refreshRevocations() } catch {
                logger.error("Revocation refresh failed: \(error.localizedDescription, privacy: .public)")
            }
            revocationsRefreshedAt = await policy?.lastRefreshed
            try await loadInstalled(from: service)
            let accountID = appState?.rxUser?.id
            let releases: [ExtensionCatalogItem]
            do {
                releases = try await service.available()
            } catch {
                catalogReleases = []
                throw error
            }
            guard accountID == appState?.rxUser?.id else { throw CancellationError() }
            catalogAccountID = accountID
            catalogReleases = releases
            for release in releases where installed[release.id] != nil && ExtensionTrust.verificationKeys[release.keyId] == nil {
                unknownSigningKeyUpdates.insert(release.id)
            }
            for release in releases where ExtensionTrust.verificationKeys[release.keyId] != nil {
                await updateReferencedProvider(release, service: service)
            }
        }
        refreshing = task
        defer { refreshing = nil }
        try await task.value
    }

    private func updateReferencedProvider(_ release: ExtensionCatalogItem, service: ExtensionCatalogService) async {
        guard installationWorkspace[release.id] == nil, !disabledIDs.contains(release.id),
              installed[release.id]?.version != release.version else { return }
        let roots = usageStates.allObjects.flatMap { state in
            state.usageDashboard.integrations.compactMap { integration -> URL? in
                let owner = usageMetadata(integration.pluginID)?.manifest?.id ?? BundledUsageExtensions.releaseID(for: integration.pluginID)
                return owner == release.id ? state.usageExtensionWorkspace(for: integration) : nil
            }
        }
        let isAdapter = installed[release.id]?.manifest?.contributes.modelAdapters?.isEmpty == false
        guard let root = isAdapter ? AppSupport.bundleScopedURL : roots.first else { return }
        // Finish the offline seed before looking for its replacement, including on first launch.
        guard preparedSeeds.contains(release.id) || installed[release.id] != nil else { return }
        installationWorkspace[release.id] = root
        backgroundInstalls.insert(release.id)
        defer {
            installationWorkspace[release.id] = nil
            backgroundInstalls.remove(release.id)
        }
        do {
            guard try await service.install(release, explicit: false) != nil else { return }
            preparedSeeds.insert(release.id)
            unknownSigningKeyUpdates.remove(release.id)
            try await loadInstalled(from: service)
            await refreshUsageForExtension(release.id)
        } catch { logger.debug("Extension update deferred: \(error.localizedDescription, privacy: .public)") }
    }

    private func loadInstalled(from service: ExtensionCatalogService) async throws {
        var items: [String: InstalledExtensionMetadata] = [:]
        var disabled = Set<String>()
        for release in try await service.installed() {
            let envelope = release.envelope
            if try await service.isDisabled(id: envelope.id) { disabled.insert(envelope.id) }
            guard let key = ExtensionTrust.verificationKeys[envelope.keyId] else { continue }
            // Verification labels are derived exclusively from local signature and binary checks.
            let blocked: Bool
            do { _ = try await service.verifiedForDisplay(id: envelope.id); blocked = false }
            catch ExtensionVerificationError.revoked { blocked = true }
            catch { logger.error("Cannot verify installed release: \(error.localizedDescription, privacy: .public)"); continue }
            let metadata = await Task.detached {
                let resources = release.container.appending(path: "Contents/Resources")
                let icon = resources.appending(path: "Icon.png")
                var item = InstalledExtensionMetadata(bundleIdentifier: envelope.id + ".service", name: release.manifest.name,
                    version: envelope.version, pluginAPIVersion: envelope.pluginApi,
                    readme: try? String(contentsOf: resources.appending(path: "README.md"), encoding: .utf8), readmeBaseURL: resources,
                    icon: FileManager.default.fileExists(atPath: icon.path) ? .image(icon) : .application(release.container),
                    containerURL: release.container, isDevelopment: false, manifest: release.manifest)
                item.verification = .init(keyId: envelope.keyId, fingerprint: ExtensionReleaseVerifier.digest(key),
                                          sha256: envelope.sha256, blocked: blocked, source: release.source.rawValue)
                return item
            }.value
            items[envelope.id] = metadata
        }
        installed = items
        disabledIDs = disabled
    }

    func install(_ item: ExtensionCatalogItem, workspace: URL) async throws {
        let service = try await initialize()
        guard installationWorkspace[item.id] == nil else { throw ExtensionCatalogService.InstallError.busy }
        installationWorkspace[item.id] = workspace
        defer { installationWorkspace[item.id] = nil }
        do { _ = try await service.install(item, explicit: true) }
        catch ExtensionVerificationError.unknownKey {
            unknownSigningKeyUpdates.insert(item.id)
            throw ExtensionVerificationError.unknownKey
        }
        preparedSeeds.insert(item.id)
        unknownSigningKeyUpdates.remove(item.id)
        try await loadInstalled(from: service)
        await refreshUsageForExtension(item.id)
    }

    func setEnabled(_ enabled: Bool, id: String, workspace: URL? = nil) async throws {
        let service = try await initialize()
        if enabled {
            let fallback = appState?.registeredWindows().compactMap { appState?.effectiveCwd(in: $0) }.first
            let isAdapter = installed[id]?.manifest?.contributes.modelAdapters?.isEmpty == false
            guard let root = isAdapter ? AppSupport.bundleScopedURL : workspace ?? fallback.map({ URL(filePath: $0) }) else {
                throw ExtensionBuildError("Open a project before enabling this extension.")
            }
            guard installationWorkspace[id] == nil else { throw ExtensionCatalogService.InstallError.busy }
            installationWorkspace[id] = root
        }
        defer { if enabled { installationWorkspace[id] = nil } }
        try await service.setEnabled(enabled, id: id)
        try await loadInstalled(from: service)
        if enabled { await refreshUsageForExtension(id) }
        else {
            for state in usageStates.allObjects { await state.markUsageExtension(id, manifest: installed[id]?.manifest, status: .enable) }
        }
    }

    func uninstall(_ id: String) async throws {
        let service = try await initialize()
        let manifest = installed[id]?.manifest
        try await service.uninstall(id: id)
        for state in usageStates.allObjects { await state.markUsageExtension(id, manifest: manifest, status: .install) }
        unknownSigningKeyUpdates.remove(id)
        needsSystemEnablement.remove(id)
        try await loadInstalled(from: service)
    }

    func loadInstalledMetadata() async throws {
        let service = try await initialize()
        try await loadInstalled(from: service)
    }

    func openScene(_ scene: String, item: InstalledExtensionMetadata, workspace: URL, state: AppState) async throws {
        guard item.verification != nil, let manifest = item.manifest, manifest.contributes.sceneIDs.contains(scene) else {
            throw UsageExtensionStatus.unavailable
        }
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        let id = manifest.id
        if let pending = sceneActivations[root]?[id] { return try await pending.value }
        let job = Task {
            let service = try await initialize()
            let verified = try await service.verifiedForActivation(id: id)
            guard verified.manifest.contributes.sceneIDs.contains(scene) else { throw UsageExtensionStatus.unavailable }
            if let panel = AgentExtensionRuntime.shared.panels.first(where: {
                $0.bundleIdentifier == item.bundleIdentifier && $0.workspace.path == root.path
            }) {
                try await panel.revalidate?()
                return
            }
            // The visible scene reviews high-risk permissions once it has connected.
            try await activate(verified, workspace: root, interactive: false, sceneState: state)
        }
        sceneActivations[root, default: [:]][id] = job
        defer {
            sceneActivations[root]?[id] = nil
            if sceneActivations[root]?.isEmpty == true { sceneActivations[root] = nil }
        }
        try await job.value
    }

    private func activateForInstall(_ release: InstalledRelease) async throws {
        if release.manifest.contributes.modelAdapters?.isEmpty == false {
            do {
                try await activate(release, workspace: AppSupport.bundleScopedURL, interactive: false, modelAdapterOnly: true)
            } catch ExtensionCatalogService.InstallError.disabled where needsSystemEnablement.contains(release.envelope.id) {
                // A verified adapter still needs the user's system approval.
            }
            return
        }
        guard let workspace = installationWorkspace[release.envelope.id] else { throw ExtensionCatalogService.InstallError.missingRelease }
        do {
            try await activate(release, workspace: workspace, interactive: !backgroundInstalls.contains(release.envelope.id))
        } catch ExtensionCatalogService.InstallError.disabled where needsSystemEnablement.contains(release.envelope.id) {
            // macOS registered the verified bundle. Leave it installed until the user enables it.
        }
    }

    private func activate(
        _ release: InstalledRelease, workspace: URL, interactive: Bool, sceneState: AppState? = nil, modelAdapterOnly: Bool = false
    ) async throws {
        guard let service else { throw ExtensionCatalogService.InstallError.missingRelease }
        let id = release.envelope.id
        let checked = try await service.verifiedForActivation(id: id)
        guard checked.envelope == release.envelope else { throw ExtensionVerificationError.codeHashMismatch }
        let generation = try await sourceGeneration(release)
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let expectedHash = try checked.envelope.architectureHashes()[architecture]
        let state = modelAdapterOnly ? nil : sceneState ?? usageStates.allObjects.first { state in
            state.usageDashboard.integrations.contains { integration in
                release.manifest.contributes.usageProviders?.contains(where: { $0.pluginID == integration.pluginID }) == true &&
                    state.usageExtensionWorkspace(for: integration)?.standardizedFileURL.path == workspace.standardizedFileURL.path
            }
        } ?? appState
        try await AgentExtensionRuntime.shared.reload(workspace: workspace, bundleIdentifier: id + ".service",
            container: release.container, generation: generation, usesManifest: true, distributed: true,
            requiresDeveloperID: ExtensionTrust.developerIDSignedKeys.contains(release.envelope.keyId),
            reviewPermissions: interactive, appState: state, expectedCodeHash: expectedHash,
            modelAdapterOnly: modelAdapterOnly, revalidate: {
                let current = try await service.verifiedForActivation(id: id)
                guard current.envelope == checked.envelope else { throw ExtensionVerificationError.codeHashMismatch }
            }, requestEnablement: { enabled in
                self.needsSystemEnablement.insert(id)
                guard interactive, !self.enablementRequested else { throw ExtensionCatalogService.InstallError.disabled }
                self.enablementRequested = true
                defer { self.enablementRequested = false }
                while !enabled() {
                    guard self.enablementRequested else { throw CancellationError() }
                    try await Task.sleep(for: .milliseconds(250))
                }
            })
        needsSystemEnablement.remove(id)
    }

    private func sourceGeneration(_ release: InstalledRelease) async throws -> String {
        try await Task.detached {
            let data = try Data(contentsOf: release.container.appending(path: "Contents/Info.plist"))
            guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let digest = info["RxCodeSourceDigest"] as? String else { throw ExtensionVerificationError.invalidPayload }
            return digest
        }.value
    }

    func refreshUsageForExtension(_ id: String) async {
        guard installed[id]?.manifest?.contributes.usageProviders?.isEmpty == false else { return }
        for state in usageStates.allObjects { await state.refreshUsageForExtension(id) }
    }

    func usageMetadata(_ pluginID: String) -> InstalledExtensionMetadata? {
        installed.values.first { item in
            item.manifest?.contributes.usageProviders?.contains { $0.pluginID == pluginID } == true
        }
    }

    func installedUsagePanel(pluginID: String, workspace: URL) -> ActivatedExtension? {
        let root = workspace.standardizedFileURL.resolvingSymlinksInPath()
        let panels = AgentExtensionRuntime.shared.panels.filter { $0.workspace == root }
        if let item = usageMetadata(pluginID), let id = item.manifest?.id {
            guard item.verification?.blocked == false, !disabledIDs.contains(id) else { return nil }
            return panels.first { $0.bundleIdentifier == item.bundleIdentifier }
        }
        // Reserved first-party IDs never select a development copy for a saved integration.
        guard !AppState.usagePluginIDs.contains(pluginID) else { return nil }
        let development = panels.filter { panel in
            panel.revalidate == nil && panel.manifest.contributes.usageProviders?.contains { $0.pluginID == pluginID } == true
        }
        return development.count == 1 ? development.first : nil
    }

    func seedUsage(_ pluginID: String, workspace: URL, explicit: Bool = false) async throws {
        let id = BundledUsageExtensions.releaseID(for: pluginID)
        guard explicit || !preparedSeeds.contains(id) else { return }
        let service = try await initialize()
        guard installationWorkspace[id] == nil else { throw ExtensionCatalogService.InstallError.busy }
        installationWorkspace[id] = workspace
        if !explicit { backgroundInstalls.insert(id) }
        defer {
            installationWorkspace[id] = nil
            backgroundInstalls.remove(id)
        }
        if let root = Bundle.main.resourceURL {
            let resources = BundledUsageExtensions(directory: root.appending(path: "BundledExtensions"))
            do { _ = try await service.seedUsageProvider(pluginID, from: resources, explicit: explicit) }
            catch ExtensionVerificationError.revoked where !explicit {
                // Keep any newer installed replacement and allow catalog recovery of a revoked seed.
                logger.notice("Bundled usage extension is revoked: \(id, privacy: .public)")
            }
        }
        try await loadInstalled(from: service)
        preparedSeeds.insert(id)
    }

    func usagePanel(pluginID: String, workspace: URL) async throws -> ActivatedExtension {
        if let panel = installedUsagePanel(pluginID: pluginID, workspace: workspace),
           panel.revalidate == nil || preparedSeeds.contains(panel.manifest.id) { return panel }
        if let job = usageActivations[workspace]?[pluginID] { try await job.value }
        else {
            let job = Task {
                try await seedUsage(pluginID, workspace: workspace)
                guard let item = usageMetadata(pluginID), let id = item.manifest?.id else { throw UsageExtensionStatus.install }
                if item.verification?.blocked == true { throw UsageExtensionStatus.blocked }
                if disabledIDs.contains(id) { throw UsageExtensionStatus.enable }
                guard installedUsagePanel(pluginID: pluginID, workspace: workspace) == nil else { return }
                let service = try await initialize()
                let release = try await service.verifiedForActivation(id: id)
                try await activate(release, workspace: workspace, interactive: false)
            }
            usageActivations[workspace, default: [:]][pluginID] = job
            defer {
                usageActivations[workspace]?[pluginID] = nil
                if usageActivations[workspace]?.isEmpty == true { usageActivations[workspace] = nil }
            }
            try await job.value
        }
        guard let panel = installedUsagePanel(pluginID: pluginID, workspace: workspace) else { throw UsageExtensionStatus.unavailable }
        return panel
    }
}

extension ExtensionCatalogController {
    func modelAdapter(
        for request: ModelAdapterRequest, bundledPluginID: String
    ) async throws -> (response: ModelAdapterResponse, release: String) {
        guard ExtensionPluginAPI.v2Enabled else { throw ModelAdapterActivationError.featureDisabled }
        #if !DEBUG
        guard ExtensionProductionTrust.bundled?.appleSigning == .developerID else {
            throw ModelAdapterActivationError.unverified
        }
        #endif
        let service = try await initialize()
        let bundledID = BundledUsageExtensions.releaseID(for: bundledPluginID)
        try await prepareBundledModelAdapter(bundledPluginID, id: bundledID, service: service)

        try await loadInstalled(from: service)
        let matches: [(id: String, rank: Int, enabled: Bool)] = installed.values.compactMap { item in
            guard let manifest = item.manifest,
                  let rank = manifest.contributes.modelAdapters?.compactMap({ $0.specificity(for: request) }).max() else { return nil }
            return (manifest.id, rank, !disabledIDs.contains(manifest.id) && item.verification?.blocked != true)
        }
        let enabled = matches.filter(\.enabled)
        let candidates = enabled.isEmpty ? matches : enabled
        guard let highest = candidates.map(\.rank).max() else {
            if try await service.isDisabled(id: bundledID) { throw ModelAdapterActivationError.disabled }
            if installed[bundledID] != nil { throw ModelAdapterActivationError.incompatible }
            throw ModelAdapterActivationError.missing
        }
        let winners = candidates.filter { $0.rank == highest }.map(\.id).sorted()
        guard winners.count == 1, let id = winners.first else { throw ModelAdapterActivationError.tied(winners) }

        do {
            let release = try await service.verifiedForActivation(id: id)
            let generation = try await sourceGeneration(release)
            let root = AppSupport.bundleScopedURL
            let bundleID = id + ".service"
            if !AgentExtensionRuntime.shared.hasModelAdapter(workspace: root, bundleIdentifier: bundleID, generation: generation) {
                if let task = adapterActivations[id] {
                    try await task.value
                } else {
                    let task = Task { try await activate(release, workspace: root, interactive: false, modelAdapterOnly: true) }
                    adapterActivations[id] = task
                    defer { adapterActivations[id] = nil }
                    try await task.value
                }
            }
            try Task.checkCancellation()
            let rules = try await AgentExtensionRuntime.shared.resolveModelAdapter(request, workspace: root,
                                                                                  bundleIdentifier: bundleID, generation: generation)
            let current = try await service.verifiedForActivation(id: id)
            guard current.envelope == release.envelope else { throw ModelAdapterActivationError.incompatible }
            return (rules, "\(id)@\(release.envelope.version):\(generation)")
        } catch ExtensionVerificationError.revoked {
            throw ModelAdapterActivationError.revoked
        } catch ExtensionCatalogService.InstallError.disabled {
            throw needsSystemEnablement.contains(id) ? ModelAdapterActivationError.systemApproval : ModelAdapterActivationError.disabled
        } catch ExtensionCallError.timeout {
            throw ModelAdapterActivationError.timedOut
        } catch ExtensionCallError.extensionBlocked {
            throw ModelAdapterActivationError.systemApproval
        } catch ExtensionCallError.invalidRequest {
            throw ModelAdapterActivationError.incompatible
        }
    }

    private func prepareBundledModelAdapter(_ pluginID: String, id: String, service: ExtensionCatalogService) async throws {
        guard !preparedSeeds.contains(id), let root = Bundle.main.resourceURL else { return }
        if let task = adapterSeeds[id] {
            try await task.value
            return
        }
        let task = Task {
            let resources = BundledUsageExtensions(directory: root.appending(path: "BundledExtensions"))
            do {
                _ = try await service.seedUsageProvider(pluginID, from: resources)
            } catch ExtensionVerificationError.revoked {
                guard (try? await service.verifiedForActivation(id: id)) != nil else {
                    throw ModelAdapterActivationError.revoked
                }
            }
            preparedSeeds.insert(id)
        }
        adapterSeeds[id] = task
        defer { adapterSeeds[id] = nil }
        try await task.value
    }
}

enum ModelAdapterActivationError: LocalizedError {
    case featureDisabled, unverified, missing, incompatible, disabled, systemApproval, revoked, timedOut
    case tied([String])

    var errorDescription: String? {
        switch self {
        case .featureDisabled: "Enable the Extension API in this test build, then reopen Video Studio."
        case .unverified: "This app has no Developer ID adapter signing trust configured. Install a signed RxCode build with the production trust keys."
        case .missing: "Install the signed video model adapter from Settings → Extensions, then generate again."
        case .incompatible: "Update the model adapter from Settings → Extensions to a version compatible with this checkpoint and engine."
        case .disabled: "Enable the model adapter in Settings → Extensions, then generate again."
        case .systemApproval: "Enable the model adapter in System Settings → General → Login Items & Extensions, then generate again."
        case .revoked: "Install an updated model adapter from Settings → Extensions. The current signature has been revoked."
        case .timedOut: "The model adapter timed out. Check that it is enabled in Settings → Extensions, then try again."
        case .tied(let ids): "Multiple model adapters match this checkpoint. Disable the duplicate in Settings → Extensions: \(ids.joined(separator: ", "))."
        }
    }
}
