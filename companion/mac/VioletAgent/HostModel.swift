// The Mac identity, pairing room and shared services live for the lifetime of the app.
// Session callbacks always belong to the AgentModel created for that public key.
import AppKit
import CryptoKit
import Combine
import Foundation
import SwiftUI

final class HostModel: ObservableObject {
    @Published private(set) var tenants: [String: AgentModel] = [:]
    @Published private(set) var saved: Saved
    @Published var scanning = false
    @Published private(set) var showingCode: String?
    @Published private(set) var relayUp = false
    @Published private(set) var issue: String?
    @Published private(set) var localModels: [LocalModelEntry] = []
    @Published private(set) var modelInstallSnapshot = ModelInstallSnapshot()
    @Published private(set) var modelResourceSnapshot = ModelResourceSnapshot()
    @Published private(set) var modelActionMessage: String?
    @Published private(set) var installingInkling = false
    @Published private(set) var importingInkling = false
    @Published private(set) var hostDownloadingVoiceModels = false
    @Published private(set) var hostLocomoInstalling = false
    private(set) var emulatorActive = false
    var localModelsSummary: LocalModelsSummary { LocalModelsSummary(entries: localModels) }
    private var emulatorShieldCancellable: AnyCancellable?
    private var locomoStateObserver: NSObjectProtocol?
    private var appActiveObserver: NSObjectProtocol?
    private let activeFixtureMode = ModelInstallFixtureMode.fromEnvironment()
    private var modelInstaller: ModelInstallCoordinator!
    private var resourceMonitor: ModelResourceMonitor!
    private var modelsViewVisibleCount = 0
    var isModelsViewVisible: Bool { modelsViewVisibleCount > 0 }
    /// first-run setup: what was chosen, and what follows from it
    private var setup: Onboarding!
    /// The Mac's own hold on the local models: they start and stay up with no phone and no emulator.
    private(set) var macModels: HostLocalModels!
    var onboarding: Onboarding { setup }

    let support: URL
    let whatsNew: WhatsNewController
    let repo: URL
    let hasLocalCheckout: Bool
    let workspaceTemplate: URL
    let localCompanionDirectory: URL
    let voiceEnvironmentTarget: URL
    let codexHome: URL
    private(set) var identity: Curve25519.Signing.PrivateKey
    @Published private(set) var pairingKeysAvailable: Bool
    @Published private(set) var pairingError: String?
    @Published private(set) var pairingConnecting = false
    @Published private(set) var pairingCompletion: UUID?
    let appModel = AppModelService()
    /// the model chosen for ChatGPT and for Bro's tasks, and the lists behind both menus: one for the whole profile
    let modelChoices = ModelChoices()
    let buildServices = HostBuildServices()
    let promotionService: PromotionService
    let simulatorBuildCoordinator: SimulatorBuildCoordinator
    private(set) lazy var ownerOS = OwnerOSInstaller(
        promotions: promotionService, support: support, log: { [weak self] in self?.log($0) },
        link: { [weak self] in self?.tenants[$0]?.ownerOSLink })
    let phoneTwinSync: PhoneTwinSyncEngine
    var legacyWorkspaceOwner: String? { saved.legacyWorkspaceOwner }
    private let logLock = NSLock()
    private let emulatorContextLock = NSLock()
    private var emulatorContextSnapshot: (workspace: URL?, phoneKey: String?) = (nil, nil)
    private let previewDirtyLock = NSLock()
    private var cachedOSOverrideActive = false
    private var cachedLiveHotSwappedOSApps: Set<String> = []
    private var previewDirtyCancellables: Set<AnyCancellable> = []

    private var local: LocalCompanion?
    private var localPort: UInt16?
    private var pairingLink: PhoneLink?
    /// The last one that paired: it stays in the pairing room a while, for a phone our answer has not reached.
    private var settledLink: PhoneLink?
    private var invitationID: UUID?
    private var timer: Timer?
    private var modelDownload: AgentModel?
    private(set) var commandTarget: String?
    private var configuredCommands = false
    private var appLogin: CodexLogin?
    private var appBackends: [String: (AppModelService.Backend, String)] = [:]
    private let args = CommandLine.arguments
    private var commandInvitation: Invitation? {
        guard let i = args.firstIndex(of: "--pair"), i + 1 < args.count else { return nil }
        return Invitation(args[i + 1])
    }

    init() {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let env = ProcessInfo.processInfo.environment
        let explicitSupport = AgentIsolation.requestedSupportDirectory
        let profile = Store.profile
        support = explicitSupport ?? base.appendingPathComponent(profile.isEmpty ? "Violet Agent" : "Violet Agent \(profile)")
        whatsNew = WhatsNewController(support: support)
        codexHome = AgentIsolation.codexHome(support: support, environment: env, applicationSupportBase: base)
        let envRepo = (env["VIOLET_REPO"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let infoRepo = (Bundle.main.object(forInfoDictionaryKey: "VioletRepoPath") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundledRuntime = Bundle.main.resourceURL?.appendingPathComponent("violet-runtime", isDirectory: true)
        let homeRepo = fm.homeDirectoryForCurrentUser.appendingPathComponent("VioletOS", isDirectory: true)
        func hasAgentBuild(_ candidate: URL) -> Bool {
            fm.fileExists(atPath: candidate.appendingPathComponent("tools/agent_build.py").path)
        }
        if !envRepo.isEmpty, hasAgentBuild(URL(fileURLWithPath: envRepo).standardizedFileURL) {
            repo = URL(fileURLWithPath: envRepo).standardizedFileURL
            hasLocalCheckout = true
        } else if !infoRepo.isEmpty, hasAgentBuild(URL(fileURLWithPath: infoRepo).standardizedFileURL) {
            repo = URL(fileURLWithPath: infoRepo).standardizedFileURL
            hasLocalCheckout = true
        } else if let bundledRuntime, hasAgentBuild(bundledRuntime) {
            repo = bundledRuntime
            hasLocalCheckout = false
        } else if hasAgentBuild(homeRepo) {
            repo = homeRepo
            hasLocalCheckout = true
        } else {
            repo = bundledRuntime ?? support.appendingPathComponent("violet-runtime", isDirectory: true)
            hasLocalCheckout = false
        }
        workspaceTemplate = hasLocalCheckout
            ? repo.appendingPathComponent("build/agent-workspace-template", isDirectory: true)
            : support.appendingPathComponent("agent-workspace-template", isDirectory: true)
        let tcSupport = support
        let tcRepo = repo
        let tcHasLocalCheckout = hasLocalCheckout
        let tcWorkspaceTemplate = workspaceTemplate
        let tcStockRuntime = bundledRuntime.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }
        HermeticToolchain.configureSharedContext {
            HermeticToolchainContext(
                environment: ProcessInfo.processInfo.environment,
                bundleURL: Bundle.main.bundleURL,
                support: tcSupport,
                repo: tcRepo,
                hasLocalCheckout: tcHasLocalCheckout,
                stockRuntime: tcStockRuntime,
                workspaceTemplate: tcWorkspaceTemplate
            )
        }
        let isolatedCompanion = !hasLocalCheckout
            || BundledEmulatorSource.discover() != nil
            || AgentIsolation.isIsolated
        localCompanionDirectory = isolatedCompanion
            ? support.appendingPathComponent("local-companion", isDirectory: true)
            : repo.appendingPathComponent("build/local-companion", isDirectory: true)
        voiceEnvironmentTarget = (hasLocalCheckout && !AgentIsolation.isIsolated)
            ? repo.appendingPathComponent("build/voice-env", isDirectory: true)
            : support.appendingPathComponent("voice-env", isDirectory: true)
        let stored = Store.initial
        let initial = stored ?? Saved(seed: Curve25519.Signing.PrivateKey().rawRepresentation.hex, phones: [])
        promotionService = PromotionService(supportDirectory: support)
        simulatorBuildCoordinator = SimulatorBuildCoordinator(promotionService: promotionService)
        phoneTwinSync = PhoneTwinSyncEngine(supportDirectory: support)
        pairingKeysAvailable = stored != nil
        pairingError = stored == nil ? Store.lastError : nil
        identity = Store.identity(initial)
        saved = initial
        modelChoices.onChange = { [weak self] in
            guard let self else { return }
            self.objectWillChange.send()
            // the account or its list can change what goes with the next message, without anyone choosing
            for tenant in self.tenants.values { tenant.syncChatModel() }
        }
        modelChoices.onBroOffers = { [weak self] in self?.tenants.values.forEach { $0.retryBroRoute() } }
        modelChoices.onPick = { [weak self] provider in self?.modelPicked(provider) }
        modelChoices.fetchModels = { [weak self] done in self?.fetchChatGPTModels(done) ?? {} }
        modelChoices.fetchBro = { BroAgent.fetchTaskModels(refresh: $0, $1) }
        appModel.send = { [weak self] key, message in self?.tenants[key]?.sendModel(message) }
        appModel.phoneLog = { [weak self] key, message in self?.tenants[key]?.log(message) }
        appModel.log = { [weak self] in self?.log($0) }
        appModel.make = { [weak self] backend in
            switch backend {
            case .chat(let port):
                return ChatCompletionsAnswerer(port: port)
            case .codex:
                guard let self, let login = self.appLogin else { return nil }
                return CodexAnswerer(login: login, workspace: self.support.appendingPathComponent("app-model"),
                                     log: { [weak self] in self?.log($0) })
            }
        }
        appModel.onStateChange = { [weak self] in
            guard let self else { return }
            self.tenants.values.forEach { $0.refreshLocalModels() }
            self.refreshLocalModels()
        }
        emulatorShieldCancellable = Shield.shared.ui.$modelHealth.dropFirst().sink { [weak self] _ in
            self?.refreshLocalModels()
        }
        locomoStateObserver = NotificationCenter.default.addObserver(
            forName: LocomoPlugin.runningStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.tenants.values.forEach { $0.refreshLocalModels(notifyHost: false) }
            self.refreshLocalModels()
        }
        appActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.tenants.values.forEach { $0.refreshLocalModels(notifyHost: false) }
            self.refreshLocalModels()
        }
        let executor: any ModelInstallExecutor
        if let fixture = activeFixtureMode {
            let installed: Set<ModelInstallUnit> = {
                switch fixture {
                case .ready, .stopped: return [.inkling, .speechStack]
                case .failed, .resumable, .cancelled: return [.speechStack]
                case .idle, .downloading: return []
                }
            }()
            let resumable: Set<ModelInstallUnit> = (fixture == .failed || fixture == .resumable || fixture == .cancelled) ? [.inkling] : []
            executor = FixtureModelInstallExecutor(installedUnits: installed, resumableUnits: resumable)
        } else {
            executor = LiveModelInstallExecutor(config: .init(
                repo: repo,
                support: support,
                voiceEnvironmentTarget: voiceEnvironmentTarget,
                inklingAssetsDirectory: InklingAssetProbe.assetsDirectory()
            ))
        }
        modelInstaller = ModelInstallCoordinator(executor: executor)
        macModels = HostLocalModels(repo: repo, support: support)
        macModels.log = { [weak self] in self?.log($0) }
        macModels.phoneUsingSpeech = { [weak self] in
            self?.tenants.values.contains { $0.voiceReady || $0.voiceStarting } ?? false
        }
        VoiceChat.log = { [weak self] in self?.log("voice key: " + $0) }
        macModels.onChange = { [weak self] in
            guard let self else { return }
            // "Starting…" is said only while it is: the row says what came of it
            if self.modelActionMessage == MacLocalModels.startingInkling, !self.macModels.inklingStarting { self.modelActionMessage = nil }
            if self.modelActionMessage == MacLocalModels.startingSpeech, self.macModels.speech != .starting { self.modelActionMessage = nil }
            MacLiveVoice.prewarm(self)
            self.refreshLocalModels()
            self.objectWillChange.send()
        }
        modelInstaller.onChange = { [weak self] snapshot in
            guard let self else { return }
            self.modelInstallSnapshot = snapshot
            self.installingInkling = snapshot.activeUnit == .inkling || snapshot.queuedUnits.contains(.inkling)
            self.hostDownloadingVoiceModels = snapshot.activeUnit == .speechStack || snapshot.queuedUnits.contains(.speechStack)
            MacLiveVoice.refreshWarmup(self)
            self.syncInstallerStateToTenants(snapshot)
            self.refreshLocalModels()
        }
        modelInstaller.onUnitInstalled = { [weak self] unit in
            guard let self else { return }
            switch unit {
            case .inkling:
                self.modelActionMessage = MacLocalModels.inklingInstalledSaid
                for tenant in self.tenants.values { tenant.localModelInstalled(.inkling) }
            case .speechStack:
                self.modelActionMessage = MacLocalModels.speechInstalledSaid
                for tenant in self.tenants.values { tenant.localModelInstalled(.speechStack) }
            }
            self.refreshLocalModels()
            self.refreshModelResources(forceDiskRescan: true)
            // Recheck after the installer publishes the verified unit and advances its queue.
            Task { @MainActor [weak self] in self?.startLocalModelsIfWanted() }
        }
        let locomoDir = base.appendingPathComponent("com.locomomusic.mac/runtime-cpp-q8", isDirectory: true)
        resourceMonitor = ModelResourceMonitor(context: ModelResourceContext(
            inklingAssetsDirectory: InklingAssetProbe.assetsDirectory(),
            huggingFaceHubCache: ModelResourceContext.defaultHuggingFaceHubCache(environment: env.merging(AgentIsolation.speechCache(voiceEnvironmentTarget)) { _, new in new }),
            locomoRuntimeDirectory: locomoDir,
            shieldResourcesDirectory: Bundle.main.resourceURL,
            environment: env,
            ttsRepo: env["VIOLET_TTS"] ?? LocalModelInventory.defaultTTSRepo
        ))
        resourceMonitor.onChange = { [weak self] snapshot in
            guard let self else { return }
            self.modelResourceSnapshot = snapshot
            for tenant in self.tenants.values {
                tenant.syncHostResourceSnapshot(snapshot)
            }
        }
        if let fixture = activeFixtureMode {
            modelInstaller.applyFixture(fixture)
            modelInstallSnapshot = modelInstaller.snapshot
            modelResourceSnapshot = ModelResourceSnapshot.fixture(fixture)
            // the preview's speech process, so the page shows the one total the live monitor measures
            if fixture == .ready { modelResourceSnapshot.sharedSpeechRAM = 1_900_000_000 }
            installingInkling = modelInstallSnapshot.activeUnit == .inkling || modelInstallSnapshot.queuedUnits.contains(.inkling)
            hostDownloadingVoiceModels = modelInstallSnapshot.activeUnit == .speechStack || modelInstallSnapshot.queuedUnits.contains(.speechStack)
        }
        refreshLocalModels()
        setup = Onboarding(support: support, codexHome: codexHome, savedPhones: saved.phones.count, facts: { [weak self] in
            if let made = MacFacts.fixture(ProcessInfo.processInfo.environment) { return made }
            let installed = self?.modelInstallSnapshot.localVoiceGroup.phase.isTerminalReady ?? false
            return MacFacts.live(installed: installed, volume: InklingAssetProbe.assetsDirectory())
        })
        onboarding.startInstall = { [weak self] units in
            guard let self else { return }
            switch SetupPlan.installRequest(units) {
            case .both: self.installAllLocalVoice()
            case .one(let id): self.installModel(id: id)
            case .none: break
            }
        }
        onboarding.selectConversationAssistant = { [weak self] path in
            guard let self, let path else { return }
            // Completing setup is an explicit choice. Loading an older onboarding
            // record never invokes this callback or changes existing profiles.
            let selected: AgentBackendKind = path == .chatGPT ? .codex : .local
            self.saved.preferredConversationBackend = selected.rawValue
            Store.save(self.saved)
            // (each device's own voice assistant; the Mac's chats keep the model the owner picks in them)
            if let tenant = self.emulatorTenant ?? self.physicalTenant {
                self.setConversationBackend(selected, source: tenant)
            }
        }

        promotionService.phoneIsOnline = { [weak self] phoneKey in
            let ask = { self?.tenants[phoneKey]?.online ?? false }
            return Thread.isMainThread ? ask() : DispatchQueue.main.sync(execute: ask)
        }
        promotionService.sendPhoneJSON = { [weak self] phoneKey, payload in
            guard let self, let tenant = self.tenants[phoneKey], tenant.online else { return false }
            tenant.sendPhoneJSON(payload)
            return true
        }
        // A phone that pulls (docs/offer-pull.md).
        promotionService.macName = Host.current().localizedName ?? "Your Mac"
        promotionService.blobPiece = AgentModel.bulkPiece - 16
        promotionService.phoneOffersPull = { [weak self] phoneKey in
            let ask = { self?.tenants[phoneKey]?.offersPull ?? false }
            return Thread.isMainThread ? ask() : DispatchQueue.main.sync(execute: ask)
        }
        promotionService.phoneOverlayBase = { [weak self] phoneKey in
            let ask = { self?.tenants[phoneKey]?.overlayBaseHex }
            return Thread.isMainThread ? ask() : DispatchQueue.main.sync(execute: ask)
        }
        promotionService.sendPhoneBulk = { [weak self] phoneKey, kind, body in
            self?.tenants[phoneKey]?.sendBulk(kind: kind, body) ?? false
        }
        promotionService.appProgram = { [weak self] promotion, phoneKey in
            guard let self else { throw PromotionSafetyError.releaseBuildFailed("Host unavailable.") }
            return try self.appProgram(promotion, for: phoneKey)
        }
        // As AppBuildDeployPipeline does before it pushes a Python app.
        promotionService.ensurePhoneFont = { [weak self] phoneKey in
            Task { @MainActor in try? await self?.tenants[phoneKey]?.ensureFontIfPossible() }
        }
        // As a pushed install records it, then the phone's own list.
        promotionService.onPulledAppInstalled = { [weak self] phoneKey, promotion in
            Task { @MainActor in
                guard let tenant = self?.tenants[phoneKey] else { return }
                tenant.recordStudioInstalledApp(name: promotion.targetName, title: promotion.title, bytes: promotion.blob?.bytes ?? 0)
                tenant.refreshPhoneApps()
            }
        }
        promotionService.buildOverlay = { [weak self] promotion, phoneKey in
            guard let self else { return }
            let arch = self.tenants[phoneKey]?.phoneArch ?? self.saved.phones.first { $0.key == phoneKey }?.architecture ?? "aarch64"
            self.simulatorBuildCoordinator.prebuildOSOverlay(promotion: promotion, phoneKey: phoneKey, targetArch: arch, host: self)
        }
        _ = ownerOS // goes on with a system that was on its way when the app last ended
        phoneTwinSync.transport = self
        phoneTwinSync.applier = Emulator.shared

        let initialEmu = Emulator.shared
        let initialOSOverride = initialEmu.osStatus.layer != .stock
        let initialLiveHotSwap: Set<String> = {
            if let last = initialEmu.lastHotSwap, last.ok, !last.rolledBack {
                return [last.appName]
            }
            return []
        }()
        previewDirtyLock.withLock {
            cachedOSOverrideActive = initialOSOverride
            cachedLiveHotSwappedOSApps = initialLiveHotSwap
        }
        promotionService.reconcileStalePromotions(
            osOverrideActive: initialOSOverride,
            isCheckout: hasLocalCheckout,
            liveHotSwappedOSApps: initialLiveHotSwap
        )
        initialEmu.$osStatus
            .sink { [weak self] status in
                guard let self else { return }
                self.previewDirtyLock.withLock {
                    self.cachedOSOverrideActive = (status.layer != .stock)
                }
            }
            .store(in: &previewDirtyCancellables)
        initialEmu.$lastHotSwap
            .sink { [weak self] hotSwap in
                guard let self else { return }
                self.previewDirtyLock.withLock {
                    guard let hotSwap else {
                        self.cachedLiveHotSwappedOSApps.removeAll()
                        return
                    }
                    if hotSwap.rolledBack {
                        self.cachedLiveHotSwappedOSApps.remove(hotSwap.appName)
                    } else if hotSwap.ok {
                        self.cachedLiveHotSwappedOSApps.insert(hotSwap.appName)
                    }
                }
            }
            .store(in: &previewDirtyCancellables)
        var previousActiveIDs = Set(promotionService.activePromotions.map(\.id))
        promotionService.$items
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let nextActiveIDs = Set(self.promotionService.activePromotions.map(\.id))
                let removedAny = !previousActiveIDs.subtracting(nextActiveIDs).isEmpty
                previousActiveIDs = nextActiveIDs
                if removedAny {
                    self.phoneTwinSync.retryPendingSyncIfClean()
                }
            }
            .store(in: &previewDirtyCancellables)

        phoneTwinSync.previewDirtyScope = { [weak self] in
            guard let self else { return TwinPreviewDirtyScope() }
            let (osOverrideActive, liveHotSwapped) = self.previewDirtyLock.withLock {
                (self.cachedOSOverrideActive, self.cachedLiveHotSwappedOSApps)
            }
            let targets = self.promotionService.previewDirtyTargets(
                osOverrideActive: osOverrideActive,
                isCheckout: self.hasLocalCheckout,
                liveHotSwappedOSApps: liveHotSwapped
            )
            return TwinPreviewDirtyScope(
                dirtyUserApps: targets.userApps,
                dirtyOSApps: targets.osApps,
                hasFullOSOverride: targets.hasFullOS
            )
        }
        phoneTwinSync.isPreviewDirty = { [weak self] in
            guard let self else { return false }
            return !(self.phoneTwinSync.previewDirtyScope?().isEmpty ?? self.promotionService.activePromotions.isEmpty)
        }
        phoneTwinSync.onResetToStock = { [weak self] mirroredNames in
            guard let self else { return }
            let dismissBlock = {
                self.promotionService.dismissOSEditsOnStockReset()
                if !mirroredNames.isEmpty {
                    self.promotionService.dismissAppEdits(named: Set(mirroredNames))
                }
            }
            if Thread.isMainThread {
                dismissBlock()
            } else {
                DispatchQueue.main.async(execute: dismissBlock)
            }
        }
        phoneTwinSync.onLog = { [weak self] msg in
            self?.log(msg)
        }
        promotionService.onExecuteAcceptedOffer = { [weak self] promotion, phoneKey, targetArch, done in
            guard let self else {
                done(false, "Host unavailable.")
                return
            }
            self.simulatorBuildCoordinator.executeAcceptedOffer(
                promotion: promotion,
                phoneKey: phoneKey,
                targetArch: targetArch,
                host: self,
                done: done
            )
        }
        promotionService.onRevertOSEdit = { promo in
            Task { @MainActor in
                let ctx = CapabilityExecutionContext(
                    caller: .ui,
                    supportDirectory: Emulator.shared.supportDirectory,
                    activeWorkspace: AppDelegate.shared.emulatorTenant?.workspace,
                    localRepo: AppDelegate.shared.writableOSRepo,
                    activePhoneKey: AppDelegate.shared.emulatorPhone?.key,
                    isEmulatorTarget: true
                )
                if promo.kind == .osOverlay {
                    _ = await Emulator.shared.coordinator.executeCodexTool(
                        name: "emulator_apps_rollback",
                        arguments: ["name": promo.targetName, "toStock": true, "launch": true, "persist": true],
                        context: ctx
                    )
                } else if promo.kind == .osFull {
                    _ = await Emulator.shared.coordinator.executeCodexTool(
                        name: "emulator_os_reset",
                        arguments: ["reboot": true],
                        context: ctx
                    )
                }
            }
        }
    }

    private var physicalReplacementKey: String?
    var physicalPhoneCandidates: [PairedPhone] { saved.physicalPhoneCandidates }
    var requiresPhysicalPhoneSelection: Bool { saved.requiresPhysicalPhoneSelection }
    var canPairPhysicalPhone: Bool {
        pairingKeysAvailable && (!requiresPhysicalPhoneSelection || physicalReplacementKey != nil)
            && (physicalPhone == nil || physicalReplacementKey == physicalPhone?.key)
    }

    func choosePhysicalPhone(_ key: String) {
        endPairing()
        var next = saved
        guard let phone = next.choosePhysicalPhone(key) else { return }
        guard Store.save(next, allowInteraction: true) else {
            issue = Store.lastError ?? "Could not save the phone selection. Try again."
            return
        }
        saved = next
        reconcilePhysicalBinding()
        attach(phone)
    }

    func beginPhysicalPhoneReplacement() {
        endPairing()
        physicalReplacementKey = physicalPhone?.key
            ?? (requiresPhysicalPhoneSelection ? Saved.legacyReplacementAuthorization : nil)
    }

    func cancelPhysicalPhoneReplacement() {
        cancelPairing()
        physicalReplacementKey = nil
    }

    func unpairPhysicalPhone() {
        endPairing()
        leavePairingRoom()
        physicalReplacementKey = nil
        guard let phone = physicalPhone else { return }
        if let tenant = tenants[phone.key] { tenant.unpair() }
        else { forget(phone.key) }
    }

    /// Restrict transport and sync to the binding before any replacement attaches.
    private func reconcilePhysicalBinding() {
        phoneTwinSync.selectHandset(physicalPhone?.key)
        for key in Array(tenants.keys) {
            guard let tenant = tenants[key], tenant.phone?.isEmulator == false,
                  key != physicalPhone?.key else { continue }
            tenant.sendPhoneJSON(["t": "unpair"])
            tenant.detach()
            tenants.removeValue(forKey: key)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { tenant.close() }
            configureAppModel(nil, for: key, label: "", login: nil)
        }
        if let target = commandTarget, tenants[target]?.phone?.isEmulator != true,
           target != physicalPhone?.key { commandTarget = nil }
        refreshEmulatorContextSnapshot()
    }

    /// The paired physical Violet phone, if any (never the local emulator).
    var physicalPhone: PairedPhone? {
        DeviceCoexistence.physicalPhone(in: saved.phones)
    }

    /// The paired local VioletOS emulator, if any.
    var emulatorPhone: PairedPhone? {
        DeviceCoexistence.emulatorPhone(in: saved.phones)
    }

    /// Tenant model for the paired physical Violet phone, if any.
    var physicalTenant: AgentModel? {
        physicalPhone.flatMap { tenants[$0.key] }
    }

    /// Tenant model for the paired local emulator, if any.
    var emulatorTenant: AgentModel? {
        emulatorPhone.flatMap { tenants[$0.key] }
    }

    /// Writable VioletOS repository checkout, whether started from a local repo or attached via `VIOLET_EMULATOR_ROOT` / `emulatorRoot`.
    var effectiveLocalRepo: URL? {
        hasLocalCheckout ? repo : Emulator.shared.root
    }

    /// Writable VioletOS source root for OS edits: local checkout first, else `<support>/os-workspace`.
    var writableOSRepo: URL? {
        effectiveLocalRepo ?? Emulator.shared.osWorkspaceURL
    }

    /// Login is shared only within this profile. Every stale peer verifies the
    /// account itself, including a phone that was offline during browser login.
    func chatGPTDidSignIn(home: URL, source: AgentModel? = nil) {
        guard home == codexHome else { return }
        onboarding.connectedChatGPT()
        MacChat.shared.signedInElsewhere()
        for tenant in tenants.values {
            tenant.chatGPTSignedIn()
            if tenant !== source { tenant.refreshSharedChatGPTLogin() }
        }
    }

    // MARK: model choices

    /// A sign-in check reported ready (the voice worker was started first): whose account it is, then its models.
    func chatGPTConnected(_ account: ChatGPTAccount, client: String?) {
        modelChoices.signedIn(account, client: client)
        // nothing was said yet, so there is no chat to keep from the new account
        if modelChoices.accountChanged, MacChat.shared.lines.isEmpty, !tenants.values.contains(where: \.hasConversation) {
            modelChoices.newChat()
        }
        DispatchQueue.main.async { [weak self] in
            self?.modelChoices.refreshModels(.stale)
            self?.tenants.values.forEach { $0.chatGPTReady() }
        }
    }

    /// Signed out from one chat is signed out for every phone of this profile. Nothing local stops.
    func chatGPTDidSignOut() {
        for tenant in tenants.values { tenant.chatGPTSignedOut() }
        if MacChat.shared.status != .signIn { MacChat.shared.signedOut() }
        objectWillChange.send()
    }

    /// A pick reaches the chat engine and every device's voice assistant at once.
    private func modelPicked(_ provider: ModelProvider) {
        for tenant in tenants.values { tenant.modelChoiceChanged(provider) }
        if provider == .codex {
            // the model and thinking picked are this chat's from now on, and the next new chat's (not when a chat
            // taken up again put its own back in the picker)
            MacChat.shared.modelPicked()
        }
    }

    /// The agent of Preview (with none, of the handset) starts where its tenant is made and when setup ends, not
    /// with a window that shows it. (A handset beside Preview starts when its link comes up, as before.)
    func startPreviewAgent() {
        guard !onboarding.needed else { return }
        (emulatorTenant ?? physicalTenant)?.start()
    }

    /// The Mac's chats (UnifiedChatStore.swift): the one the engine answers from.
    var chatStore: ChatStore { MacChat.shared.store ?? ChatStore.forSupport(support) }

    /// The owner picked who answers the current chat: Inkling on this Mac, or ChatGPT.
    func pickChatModel(local: Bool) {
        guard local != macChatAnswersLocally || chatStore.currentModel == nil else { return }
        let engine = MacChat.shared
        // the reply being written was the other model's: it ends where it is
        if engine.inTurn { engine.pause() }
        if local {
            chatStore.setModel(.local)
            startLocalModelsIfWanted()
        } else {
            let route = modelChoices.route(.typedChat)
            chatStore.setModel(ChatModelPick(kind: "chatgpt", model: route.model, effort: route.effort))
            if engine.status == .off { engine.start() }
        }
        objectWillChange.send()
        engine.choiceChanged()
        // (a voice assistant on ChatGPT hears a chat only while ChatGPT answers it)
        currentChatChanged()
    }

    /// A phone started a new conversation after the ChatGPT account changed: no other open session may carry the
    /// old account's words on either.
    func crossAccountBoundary() {
        guard modelChoices.accountChanged else { return }
        // first what is still being written ends, so that it is dated before the new account's time
        MacChat.shared.forget()
        for tenant in tenants.values { tenant.forgetCloudContext() }
        modelChoices.newChat()
    }

    /// The account's models from the Codex that runs the turns, over a connection of its own that then ends.
    private func fetchChatGPTModels(_ done: @escaping (FetchedModels?) -> Void) -> () -> Void {
        guard ChatGPTFixture.from(ProcessInfo.processInfo.environment) == nil, let binary = Codex.cloudBinary() else {
            done(nil)
            return {}
        }
        let login = CodexLogin(home: codexHome, binary: binary)
        do { try login.prepare() } catch { done(nil); return {} }
        let codex = Codex("models", workspace: support, instructions: "", tools: [])
        codex.start(login: login, listOnly: true, account: { _ in }, ready: { error in
            guard error == nil else { return done(nil) }
            done(FetchedModels(account: ChatGPTAccount(email: codex.accountEmail, workspace: codex.accountWorkspace),
                               client: codex.clientVersion, models: CatalogModel.list(codex.available)))
        })
        return { codex.stop() }
    }

    static let unifiedChatResetNotification = Notification.Name("violet.unifiedChat.reset")

    /// New chat on the Mac: the engine's reply ends and a new chat is the current one. No device's own conversation
    /// changes (a phone is not told); each running voice assistant is told what the current chat now holds.
    @MainActor func resetActiveConversationsForNewChat() {
        // nothing said under another ChatGPT account goes on in a phone's own conversation either
        if modelChoices.accountChanged { tenants.values.forEach { $0.forgetHandsetWords() } }
        VoiceChat.log("new chat: the New chat key or ⌘N")
        modelChoices.newChat()
        MacChat.shared.newChat()
        currentChatChanged()
    }

    /// An earlier chat is taken up again.
    @MainActor func reopenChat(_ id: UUID) {
        let id = id.uuidString.lowercased()
        // (asked again by each key of an earlier chat's page that takes it up: only a change is told)
        guard MacChat.shared.chatID != id || chatStore.currentID != id else { return }
        MacChat.shared.open(id)
        currentChatChanged()
    }

    /// Another chat is the current one: each running voice assistant hears its words.
    private func currentChatChanged() {
        for tenant in tenants.values {
            tenant.chatContextChanged()
        }
        NotificationCenter.default.post(name: Self.unifiedChatResetNotification, object: self)
    }

    /// Starts a new chat (the one that was current is kept by the store).
    @MainActor func archiveAndStartNewChat() {
        resetActiveConversationsForNewChat()
    }

    /// Thread-safe snapshot of the active emulator workspace & phone key for `EmulatorControlServer`.
    func refreshEmulatorContextSnapshot() {
        let emuPhone = emulatorPhone
        let emuTenant = emuPhone.flatMap { tenants[$0.key] }
        emulatorContextLock.lock()
        emulatorContextSnapshot = (workspace: emuTenant?.workspace, phoneKey: emuPhone?.key)
        emulatorContextLock.unlock()
    }

    private func readEmulatorContextSnapshot() -> (workspace: URL?, phoneKey: String?) {
        emulatorContextLock.lock()
        defer { emulatorContextLock.unlock() }
        return emulatorContextSnapshot
    }

    /// Starts the Unix domain socket `EmulatorControlServer` backed by `Emulator.shared.coordinator`.
    @MainActor func startEmulatorControlServer() {
        refreshEmulatorContextSnapshot()
        let checkoutRepo = hasLocalCheckout ? repo : nil
        EmulatorControlServer.shared.start(
            coordinator: Emulator.shared.coordinator,
            backend: Emulator.shared,
            contextProvider: { [weak self] in
                let ctx = self?.readEmulatorContextSnapshot() ?? (workspace: nil, phoneKey: nil)
                return CapabilityExecutionContext(
                    caller: .http,
                    supportDirectory: Emulator.shared.supportDirectory,
                    activeWorkspace: ctx.workspace,
                    localRepo: checkoutRepo ?? Emulator.shared.root ?? Emulator.shared.osWorkspaceURL,
                    activePhoneKey: ctx.phoneKey,
                    isEmulatorTarget: true
                )
            }
        )
    }

    @MainActor func ensureEmulatorPythonAndFont() async throws {
        // Ask the running guest first. A bundled Python runtime needs no PhoneLink transfer.
        let ring = Emulator.shared.ramInspector.shmRing
        if ring.isGuestReady, ring.listApps().json?["pythonReady"] as? Bool == true { return }
        guard let tenant = emulatorTenant else {
            throw CapabilityError.unavailable(
                "Emulator is not paired yet; wait for the emulator to finish booting before installing Python apps."
            )
        }
        try await tenant.ensureEmulatorPythonAndFont()
    }

    @MainActor func syncEmulatorInstalledApp(
        name: String,
        title: String,
        workspace: URL?,
        artifactURL: URL?,
        bytes: Int
    ) {
        emulatorTenant?.syncEmulatorInstalledApp(
            name: name,
            title: title,
            workspace: workspace,
            artifactURL: artifactURL,
            bytes: bytes
        )
        promotionService.stage(
            kind: .app,
            targetName: name,
            title: title,
            summary: "Verified in Preview",
            artifactPath: artifactURL?.path,
            workspacePath: workspace?.path
        )
    }

    /// Offers a staged draft to the paired physical Violet phone (or queues it cleanly if offline).
    /// - `.osOverlay` / `.osFull`: always sends `staged_offer` (state `.offered`); live signed transfer runs on phone `accept_offer`.
    ///   `.osFull` only to a phone whose hello says it takes one, and from a checkout.
    /// - `.app`: sends `staged_offer` if the phone advertised `staged_offers: true` in `hello`; otherwise installs live immediately.
    func promoteDraftToPhysicalPhone(id: String, done: @escaping (Bool, String) -> Void) {
        guard let physical = DeviceCoexistence.explicitSendToVioletTarget(phones: saved.phones),
              let tenant = tenants[physical.key] else {
            done(false, "Pair a Violet phone first to send changes to it.")
            return
        }
        guard let promo = promotionService.promotion(id: id) else {
            done(false, PromotionSafetyError.promotionNotFound("Staged promotion '\(id)' not found.").localizedDescription)
            return
        }
        let macName = Host.current().localizedName ?? "Your Mac"
        let baseVersion = tenant.phoneVersion
        // A phone that is away may come back with another system: its next hello decides then.
        let osLink = tenant.ownerOSLink
        if promo.kind == .osFull, let why = OwnerOSInstaller.refusal(promo, phone: osLink.ready ? osLink.phone : nil) {
            promotionService.markFailed(id: id, error: why)
            done(false, why)
            return
        }
        // A phone that pulls is published to, here or away: it hears the list now or at its hello.
        if tenant.offersPull {
            do {
                let offered = try promotionService.offerToPhone(
                    id: id,
                    phoneKey: physical.key,
                    macName: macName,
                    baseVersion: baseVersion,
                    isPhoneOnline: tenant.online,
                    phoneTries: osLink.phone?.tries == true
                )
                let phone = physical.displayName
                switch offered.state {
                case .failed: done(false, offered.lastError ?? "Couldn’t send \(offered.title).")
                case _ where !tenant.online: done(true, "\(offered.title) waits for \(phone) to connect.")
                case _ where offered.build?.state == "building": done(true, "Building \(offered.title) for \(phone)…")
                case _ where offered.kind == .osFull:
                    let choice = osLink.phone?.tries == true && offered.canTry == true ? "Choose Install or Try it first" : "Continue"
                    done(true, "\(choice) on \(phone). Your Mac then builds the system and sends it.")
                default: done(true, "Sent \(offered.title) to \(phone). Tap Install on your phone.")
                }
            } catch {
                done(false, error.localizedDescription)
            }
            return
        }
        if !tenant.online {
            do {
                _ = try promotionService.offerToPhone(
                    id: id,
                    phoneKey: physical.key,
                    macName: macName,
                    baseVersion: baseVersion,
                    isPhoneOnline: false
                )
                done(true, "Queued for \(physical.displayName) — will send when it connects.")
            } catch {
                done(false, error.localizedDescription)
            }
            return
        }

        let shouldOfferFirst: Bool
        switch promo.kind {
        case .osOverlay, .osFull:
            shouldOfferFirst = true
        case .app:
            shouldOfferFirst = tenant.phoneSupportsStagedOffers
        }

        if shouldOfferFirst {
            do {
                let startsBuilding = promo.kind == .osOverlay
                let offered = try promotionService.offerToPhone(
                    id: id,
                    phoneKey: physical.key,
                    macName: macName,
                    baseVersion: baseVersion,
                    isPhoneOnline: true,
                    phoneTries: osLink.phone?.tries == true,
                    initialState: startsBuilding ? "building" : "ready",
                    initialPct: startsBuilding ? 10 : 0
                )
                if offered.state == .offered {
                    if startsBuilding {
                        let arch = tenant.phoneArch ?? physical.architecture ?? "aarch64"
                        simulatorBuildCoordinator.prebuildOSOverlay(
                            promotion: offered,
                            phoneKey: physical.key,
                            targetArch: arch,
                            host: self
                        )
                        done(true, "Building \(offered.title) for \(physical.displayName)…")
                    } else if promo.kind == .osFull {
                        let choice = osLink.phone?.tries == true && offered.canTry == true ? "Choose Install or Try it first" : "Continue"
                        done(true, "\(choice) on \(physical.displayName). Your Mac then builds the system and sends it.")
                    } else {
                        done(true, "Sent offer for \(offered.title) to \(physical.displayName). Tap Install on your phone.")
                    }
                } else {
                    done(true, "Queued for \(physical.displayName) — will send when it connects.")
                }
            } catch {
                done(false, error.localizedDescription)
            }
            return
        }

        let arch = tenant.phoneArch ?? physical.architecture ?? "aarch64"
        promotionService.executeAcceptedOffer(id: id, phoneKey: physical.key, targetArch: arch, done: done)
    }

    /// Promotes all currently active staged drafts to the paired physical Violet phone (or queues them if offline).
    func promoteAllActiveToPhysicalPhone(done: @escaping (Bool, String) -> Void) {
        let active = promotionService.activePromotionsInSendOrder
        guard !active.isEmpty else {
            done(true, "Everything is already in sync.")
            return
        }
        guard let physical = DeviceCoexistence.explicitSendToVioletTarget(phones: saved.phones) else {
            done(false, "Pair a Violet phone first to send changes to it.")
            return
        }
        let group = DispatchGroup()
        var failures: [String] = []
        let lock = NSLock()
        for item in active {
            group.enter()
            promoteDraftToPhysicalPhone(id: item.id) { ok, msg in
                if !ok {
                    lock.lock()
                    failures.append("\(item.title): \(msg)")
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            if failures.isEmpty {
                let online = self.physicalTenant?.online ?? false
                done(true, online ? "Sent \(active.count) item(s) to \(physical.displayName)." : "Queued \(active.count) item(s) for \(physical.displayName).")
            } else {
                done(false, failures.joined(separator: " "))
            }
        }
    }

    /// True when this Mac can boot the bundled or local-checkout VioletOS emulator.
    var hasEmulatorCapability: Bool {
        BundledEmulatorSource.discover() != nil || Emulator.shared.root != nil || Emulator.shared.on
    }

    /// Violet tab state: always represents the physical Violet (offline status if paired,
    /// pairing QR only when no physical Violet is saved).
    var violetTabState: VioletTabState {
        DeviceCoexistence.violetTabState(phones: saved.phones, physicalOnline: physicalTenant?.online ?? false)
    }

    /// Chat/build default target: always the emulator by default (even when stopped, so stopping
    /// the emulator never silently sends builds to the physical Violet).
    var shownPhone: PairedPhone? {
        DeviceCoexistence.defaultChatTarget(phones: saved.phones, hasEmulatorCapability: hasEmulatorCapability)
    }

    /// Open an app on its specific owning device (emulator vs physical Violet).
    func openApp(on target: AppOpenTarget) {
        switch target {
        case .emulator(let pkg):
            if Emulator.shared.ramInspector.shmRing.isGuestReady {
                Task { @MainActor in
                    _ = try? await Emulator.shared.launchApp(name: pkg)
                }
            } else {
                emulatorTenant?.openAppOnPhone(pkg) { _, _, _, _ in }
            }
        case .physical(let deviceID, let pkg):
            tenants[deviceID]?.openAppOnPhone(pkg) { _, _, _, _ in }
        }
    }

    /// The program a published app's blob holds: the file `sendAppToPhysicalViolet` would send, checked the same way
    /// for the phone it is published to.
    private func appProgram(_ promotion: StagedPromotion, for phoneKey: String) throws -> Data {
        let workspace = promotion.workspacePath.map { URL(fileURLWithPath: $0) }
        guard let file = promotion.artifactPath.map({ URL(fileURLWithPath: $0) })
                ?? YourAppsCatalog.localShareFile(for: promotion.targetName, in: workspace)
                ?? YourAppsCatalog.localShareFile(for: promotion.targetName, in: emulatorTenant?.workspace) else {
            throw PromotionSafetyError.releaseBuildFailed("Could not locate the built app file for \(promotion.title).")
        }
        try PromotionService.validatePhysicalArtifact(url: file)
        let data = try Data(contentsOf: file)
        _ = try AppBuildDeployPipeline.validateProgram(data, name: promotion.targetName, sourceDir: nil,
                                                       expectedArch: tenants[phoneKey]?.phoneArch, isEmulator: false)
        return data
    }

    /// Explicitly deliver a built app from the emulator to the paired physical Violet phone.
    /// Never routes to the emulator; refuses if no physical phone is paired.
    func sendAppToPhysicalViolet(
        name: String,
        title: String,
        fileURL: URL? = nil,
        fromWorkspace workspace: URL? = nil,
        done: @escaping (Bool, String) -> Void
    ) {
        guard let physical = DeviceCoexistence.explicitSendToVioletTarget(phones: saved.phones),
              let tenant = tenants[physical.key] else {
            done(false, "Pair a Violet phone first to send apps to it.")
            return
        }
        let resolvedFile = fileURL
            ?? YourAppsCatalog.localShareFile(for: name, in: workspace)
            ?? YourAppsCatalog.localShareFile(for: name, in: emulatorTenant?.workspace)
        guard let resolvedFile else {
            done(false, "Could not locate the built app file for \(title).")
            return
        }
        tenant.installBuiltFile(name: name, title: title, fileURL: resolvedFile, done)
    }

    // MARK: handing a checked app to Preview (BuildHandOff)

    /// Whether an app checked on this Mac can be installed now, or why not: what the build's card, its page, the
    /// Preview panel and the sidebar say. Set only by `handOffWaitingBuilds`.
    @Published private(set) var buildHandOff: BuildHandOff.Decision = .wait(.starting)
    /// The same for an app made for Preview alone (a mission's), which a phone never gets: it differs from
    /// `buildHandOff` only while the device shown is a phone. Set only by `handOffWaitingBuilds`.
    @Published private(set) var previewOnlyHandOff: BuildHandOff.Decision = .wait(.starting)

    /// What the hand-off is decided from, read as it stands now.
    var handOffFacts: BuildHandOff.Facts {
        var facts = BuildHandOff.Facts()
        facts.keys = pairingKeysAvailable ? .keychain : .unreadable(pairingError)
        facts.linkNotSaved = previewLinkError
        facts.setUpDamaged = previewSetUpDamaged
        let emulator = Emulator.shared
        switch emulator.state {
        case .off: facts.preview = hasEmulatorCapability ? .off : .none
        case .missing: facts.preview = .none
        case .starting: facts.preview = .starting
        case .running: facts.preview = emulator.setUpFailed ? .setUpFailed : .running
        case .failed(let why): facts.preview = .failed(why)
        }
        // Preview is the place this decision is about; a handset's own readiness is its tenant's (readyForMacApp)
        if let phone = emulatorPhone, let tenant = tenants[phone.key] {
            facts.target = phone.key
            facts.targetIsEmulator = true
            facts.online = tenant.online
            facts.helloDone = tenant.phoneHelloDone
            facts.attached = emulator.ramInspector.isAttached
        }
        return facts
    }

    // MARK: where a build goes (BuildPlace)

    /// "Also on handset": builds asked for on this Mac also install on the handset. Kept for the whole Mac.
    @Published var alsoHandset = AgentIsolation.defaults.bool(forKey: BuildPlace.alsoHandsetKey) {
        didSet {
            guard alsoHandset != oldValue else { return }
            AgentIsolation.defaults.set(alsoHandset, forKey: BuildPlace.alsoHandsetKey)
        }
    }

    /// What BuildPlace decides from, for a build asked for by `asker`, as this Mac stands now.
    func buildPlaceFacts(_ asker: BuildPlace.Asker) -> BuildPlace.Facts {
        var facts = BuildPlace.Facts()
        facts.asker = asker
        facts.hasPreview = hasEmulatorCapability
        facts.handset = physicalPhone?.key
        facts.alsoHandset = alsoHandset
        let receiving: String? = { if case .handset(let key) = asker { return key } else { return facts.handset } }()
        if let receiving, let tenant = tenants[receiving] { facts.autoApps = tenant.peer.autoApps }
        return facts
    }

    private func wirePlaces() {
        MacChat.shared.places = MacChat.Places(
            facts: { [weak self] asker in self?.buildPlaceFacts(asker) ?? BuildPlace.Facts() },
            isHandset: { [weak self] key in self?.saved.phones.contains { $0.key == key && !$0.isEmulator } ?? false },
            preview: { [weak self] in
                guard let self, case .ready(let key) = BuildHandOff.decide(self.handOffFacts) else { return nil }
                return self.tenants[key]?.macAppInstaller
            },
            handset: { [weak self] key in
                guard let self, let tenant = self.tenants[key], tenant.readyForMacApp else { return nil }
                return { [weak self, weak tenant] name, title, folder, built, done in
                    if let built { tenant?.installMacApp(name: name, title: title, from: folder, builtBinary: built, done) }
                    // (built by a tool in Preview's workspace: the file there is the one that goes)
                    else { self?.sendAppToPhysicalViolet(name: name, title: title, fromWorkspace: folder, done: done) }
                }
            },
            handsetCard: { [weak self] key in
                guard let self, self.physicalPhone?.key == key else { return nil }
                // the Review & Send path without the review sheet: staged, then offered (kept for a handset that is away)
                return { [weak self] name, title, folder, built, done in
                    guard let self else { return done(false, "") }
                    let file = built ?? YourAppsCatalog.localShareFile(for: name, in: folder)
                    let staged = self.promotionService.stage(kind: .app, targetName: name, title: title, summary: "Built on this Mac",
                                                             artifactPath: file?.path, workspacePath: folder.path)
                    self.promoteDraftToPhysicalPhone(id: staged.id, done: done)
                }
            },
            previewWait: { [weak self] in
                guard let self, case .wait(let why) = self.buildHandOff else { return "" }
                return BuildHandOff.sentence(why)
            },
            always: { [weak self] in self?.alsoHandset = true },
            handsetPaired: { [weak self] in self?.physicalPhone != nil },
            localWorkspace: { [weak self] in (self?.emulatorTenant ?? self?.physicalTenant)?.workspace },
            localBuild: { [weak self] request, events in self?.macLocalBuild(request, events) })
    }

    /// Inkling's builder for the Mac's chat: one, in the workspace it writes in, started with its first build.
    private var macBuilder: (workspace: URL, builder: LocalInklingBuilder)?
    private var macBuilderEvents: MacChat.LocalBuild?

    private func macLocalBuild(_ request: String, _ events: MacChat.LocalBuild) -> MacChat.LocalWriter? {
        guard let tenant = emulatorTenant ?? physicalTenant else { return nil }
        let workspace = tenant.workspace
        macBuilderEvents = events
        func ask(_ builder: LocalInklingBuilder) {
            builder.build(request, lang: "python")
        }
        if let kept = macBuilder, kept.workspace == workspace, kept.builder.isRunning, kept.builder.ready {
            ask(kept.builder)
            return MacChat.LocalWriter(cancel: { [weak builder = kept.builder] in builder?.cancel() })
        }
        macBuilder?.builder.stop()
        let builder = LocalInklingBuilder(repo: repo, workspace: workspace, codexHome: codexHome,
                                          port: macModels.port, architecture: tenant.phoneArch ?? "aarch64")
        macBuilder = (workspace, builder)
        builder.onLog = { [weak self] line in self?.log(line) }
        builder.onProgress = { [weak self] detail in self?.macBuilderEvents?.progress(detail) }
        builder.onInstall = { [weak self] name, title, path in self?.macBuilderEvents?.installed(name, title, path) }
        builder.onDone = { [weak self] ok, summary in self?.macBuilderEvents?.done(ok, summary) }
        builder.onStop = { [weak self, weak builder] in
            guard let self, let builder, self.macBuilder?.builder === builder else { return }
            self.macBuilder = nil
            self.macBuilderEvents?.done(false, "Inkling’s builder stopped. Try again.")
        }
        // the workspace first: a fresh profile (no phone, Voice off) has none until a build makes it
        Task { @MainActor [weak self, weak builder] in
            guard let self, let builder, self.macBuilder?.builder === builder else { return }
            if !MacLocalBuildSteps.ready(workspace) {
                events.progress("Preparing the app workspace…")
                guard await tenant.workspaceForBuild(), MacLocalBuildSteps.ready(workspace) else {
                    self.log("Mac chat local builder: the app workspace could not be prepared")
                    self.macBuilderEvents?.done(false, "The app workspace could not be prepared on this Mac. Try again.")
                    return
                }
            }
            builder.start { [weak self, weak builder] error in
                guard let self, let builder, self.macBuilder?.builder === builder else { return }
                if let error {
                    self.log("Mac chat local builder: \(error)")
                    self.macBuilderEvents?.done(false, "Inkling’s builder couldn’t start on this Mac. Try again.")
                    return
                }
                ask(builder)
            }
        }
        return MacChat.LocalWriter(cancel: { [weak builder] in builder?.cancel() })
    }

    // MARK: the Mac's chats on a phone (PhoneChats.swift)

    private var chatLiveWatch: AnyCancellable?
    private var chatLiveSent: PhoneChats.Live = .idle
    private var chatLiveID: String?

    private func watchChats() {
        chatStore.onChanged = { [weak self] in
            guard let self else { return }
            self.publishChats()
            if self.macModels.speechLoaded, VoiceChat.shared.availability != .retry { MacLiveVoice.prewarm(self) }
        }
        // a phone's line that waited and will not go after all is marked there, with Tap to send again
        MacChat.shared.onDropped = { [weak self] chat, message in
            guard let key = message.from, let mid = message.mid, let phone = self?.tenants[key], phone.peer.chats, phone.online else { return }
            phone.sendChat(PhoneChats.said(id: chat, mid: mid, error: PhoneChats.notSent))
        }
        // the reply being written, at the pace the window shows it, and not more often than every 300 ms
        chatLiveWatch = MacChat.shared.objectWillChange
            .throttle(for: .milliseconds(300), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] in self?.publishLive() }
    }

    private func modelLabel(_ chat: ChatFile) -> String {
        (chat.model ?? ChatModelPick(kind: macChatAnswersLocally ? "local" : "chatgpt")).label
    }

    /// `chat_list` as it stands now.
    var chatList: [String: Any] {
        PhoneChats.list(chatStore.newestFirst, current: chatStore.currentID, model: modelLabel)
    }

    /// Every connected phone that shows the Mac's chats gets the list again (it asks for what it lacks).
    private func publishChats() {
        let phones = tenants.values.filter { $0.peer.chats && $0.online }
        guard !phones.isEmpty else { return }
        let list = chatList
        for phone in phones { phone.sendChat(list) }
    }

    private func publishLive() {
        let engine = MacChat.shared
        let now: PhoneChats.Live = engine.streaming.map { .writing($0) } ?? (engine.inTurn || engine.thinking != nil ? .thinking : .idle)
        let id = engine.chatID
        guard now != chatLiveSent || id != chatLiveID else { return }
        // a chat that was being written and is no longer the current one ends there
        if let was = chatLiveID, was != id, chatLiveSent != .idle {
            for phone in tenants.values where phone.peer.chats && phone.online { phone.sendChat(PhoneChats.live(was, .idle)) }
        }
        chatLiveSent = now
        chatLiveID = id
        guard let id else { return }
        for phone in tenants.values where phone.peer.chats && phone.online { phone.sendChat(PhoneChats.live(id, now)) }
    }

    /// Why the model of a chat cannot answer now, in the engine's own words (nil: it can).
    private func chatRefusal(_ pick: ChatModelPick?) -> String? {
        let engine = MacChat.shared
        if pick?.isLocal ?? macChatAnswersLocally {
            let gate = macLocalChatGate
            return gate.canCompose ? nil : gate.hint
        }
        if !MacChat.available { return "ChatGPT can’t answer on your Mac." }
        if engine.status == .signIn { return "Sign in to ChatGPT on your Mac." }
        if case .failed(let why) = engine.status, !engine.stopped { return why }
        return engine.decision.refusal
    }

    /// A chat message from a phone that shows the Mac's chats.
    @MainActor func phoneChat(_ message: [String: Any], from phone: AgentModel) {
        guard phone.peer.chats, let key = phone.phone?.key else { return }
        let engine = MacChat.shared, store = chatStore
        switch message["t"] as? String {
        case "chat_need":
            guard let need = PhoneChats.need(message) else { return }
            // a chat this Mac does not hold: the list says so
            if let chat = store.file(need.id) { phone.sendChat(PhoneChats.part(chat, from: need.from)) }
            else { phone.sendChat(chatList) }
        case "chat_say":
            guard let say = PhoneChats.Say(message) else { return }
            let chat = store.file(say.id)
            let verdict = PhoneChats.check(say, chat: chat, current: engine.chatID, waiting: engine.waitingMids,
                                           refusal: chatRefusal(chat?.model ?? (chat == nil ? store.modelForNewChat : nil)),
                                           busy: engine.inTurn || !engine.queued.isEmpty)
            switch verdict {
            case .error(let why): phone.sendChat(PhoneChats.said(id: say.id, mid: say.mid, error: why))
            case .again: phone.sendChat(PhoneChats.said(id: say.id, mid: say.mid))
            case .accept(let new):
                if new { VoiceChat.log("new chat: a phone started \(say.id.prefix(8))"); engine.newChat(id: say.id); currentChatChanged() }
                else if say.id != engine.chatID { VoiceChat.log("chat: a phone wrote in \(say.id.prefix(8))"); engine.open(say.id); currentChatChanged() }
                if !engine.answersLocally, engine.status == .off { engine.start() }
                let sent = engine.send(say.text, via: "phone", from: key, mid: say.mid)
                phone.sendChat(PhoneChats.said(id: say.id, mid: say.mid,
                                               error: sent ? nil : (engine.notice ?? chatRefusal(store.currentModel) ?? "Your Mac couldn’t take this message. Try again.")))
            }
        case "chat_stop":
            if message["id"] as? String == engine.chatID, engine.inTurn { engine.stopFromPhone() }
        default: break
        }
    }

    /// The one place an app that waits is handed over: decides, and when the device is ready has each chat
    /// install what it holds (each chat installs a build once, and keeps it). It may be called any number of
    /// times. It is called when something changed (`watchHandOff`) or the owner presses the key, never on a timer.
    @discardableResult
    func handOffWaitingBuilds() -> BuildHandOff.Decision {
        watchTenantsForHandOff()
        let facts = handOffFacts
        let decision = BuildHandOff.decide(facts)
        if decision != buildHandOff { buildHandOff = decision }
        let previewOnly = BuildHandOff.decidePreviewOnly(facts)
        if previewOnly != previewOnlyHandOff { previewOnlyHandOff = previewOnly }
        // each place a checked app waits for is tried (the engine asks `places`, which reads the same facts)
        MacChat.shared.handOff()
        return decision
    }

    /// Preview finished its set-up and this Mac could not save its link to it: why (the store's sentence), and
    /// the key Preview gave, so "Try again" can save it. Set and cleared only by `registerProvisionedEmulator`
    /// and `retryKeys`.
    @Published private(set) var previewLinkError: String?
    @Published private(set) var previewSetUpDamaged = false
    private var previewKeyNotLinked: String?

    /// The owner asked to read this Mac's keys again (macOS may ask them to allow it). What follows when they can
    /// be read is in `preparePairing`, whichever key asked: Preview is linked, and the hand-off follows from that.
    /// A link to Preview that could not be saved is saved now, with what was just read.
    func retryKeys() {
        _ = preparePairing(allowInteraction: true)
        guard let key = previewKeyNotLinked else { return }
        // (still not readable, or changed under this app: said in place of the older sentence)
        if let error = pairingError { previewLinkError = error; return }
        // (the owner pressed a key: macOS may ask them to allow the save)
        registerProvisionedEmulator(publicKeyHex: key, allowInteraction: true)
    }

    /// The keys could not be read when Preview started, so it runs without a set-up made with them. It is started
    /// again, once: its launch sets it up and registers it. (One already set up with these keys only connects.)
    private func linkPreviewToRecoveredKeys() {
        let emulator = Emulator.shared
        let known = emulatorTenant != nil && emulator.isSetUp(forMacKey: identity.publicKey.rawRepresentation.hex)
        if emulator.on, !known { Task { try? await emulator.reboot() } }
    }

    private var handOffEvents: AnyCancellable?
    private var handOffTenants: [String: (tenant: ObjectIdentifier, watch: AnyCancellable)] = [:]

    /// The events a hand-off follows from: a build started waiting; Preview started, stopped or failed; a device
    /// was added or removed; the keys were read. Each is delivered after the change it announces has been made.
    private func watchHandOff() {
        guard handOffEvents == nil else { return }
        MacChat.shared.onBuildWaiting = { [weak self] in self?.handOffWaitingBuilds() }
        let emulator = Emulator.shared
        let events: [AnyPublisher<Void, Never>] = [
            emulator.$state.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            emulator.$setUpFailed.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            $saved.map { _ in () }.eraseToAnyPublisher(),
            $tenants.map { _ in () }.eraseToAnyPublisher(),
            $pairingKeysAvailable.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            $pairingError.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            $previewLinkError.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            $previewSetUpDamaged.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
        ]
        handOffEvents = Publishers.MergeMany(events).receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.handOffWaitingBuilds() }
    }

    /// Each device's link coming up or going: one subscription for each device this Mac holds, dropped with it.
    private func watchTenantsForHandOff() {
        handOffTenants = handOffTenants.filter { key, kept in tenants[key].map { ObjectIdentifier($0) == kept.tenant } ?? false }
        for (key, tenant) in tenants where handOffTenants[key] == nil {
            let watch = tenant.$online.combineLatest(tenant.$phoneHelloDone)
                .map { "\($0)\($1)" }.removeDuplicates().dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.handOffWaitingBuilds() }
            handOffTenants[key] = (ObjectIdentifier(tenant), watch)
        }
    }

    /// Called by `Emulator` when the in-app emulator boots or stops, so chat targets the emulator
    /// while active and returns to any paired physical phone when stopped.
    func setEmulatorActive(_ active: Bool) {
        guard emulatorActive != active else { return }
        emulatorActive = active
    }

    /// Register the provisioned local emulator identity so Violet Agent connects over LocalCompanion
    /// immediately without disturbing any paired physical handset.
    func registerProvisionedEmulator(publicKeyHex: String, allowInteraction: Bool = false) {
        // (without this Mac's keys there is nothing to register with: the hand-off says so from `pairingKeysAvailable`)
        guard pairingKeysAvailable else { return }
        guard publicKeyHex.count == 64, Data(hex: publicKeyHex)?.count == 32 else {
            if !previewSetUpDamaged { previewSetUpDamaged = true }
            return
        }
        if previewSetUpDamaged { previewSetUpDamaged = false }
        // Fast path: strict no-op when the emulator is already saved with matching metadata,
        // no stale emulator entries or tenants exist, and its tenant is already attached.
        // Avoids redundant `@Published` mutations and synchronous login Keychain IPC (`Store.save`).
        if saved.hasRegisteredLocalEmulator(key: publicKeyHex, relay: PhoneLink.emulatorRelay),
           tenants[publicKeyHex] != nil {
            let validKeys = Set(saved.phones.map(\.key))
            if tenants.keys.allSatisfy({ validKeys.contains($0) }) {
                previewKeyNotLinked = nil
                if previewLinkError != nil { previewLinkError = nil }
                return
            }
        }
        var updated = saved
        let phone = updated.registerLocalEmulator(key: publicKeyHex, relay: PhoneLink.emulatorRelay)
        guard Store.save(updated, allowInteraction: allowInteraction) else {
            // Preview runs and is no device here: the build that waits for it and its panel say why, with the key
            // that tries again (BuildHandOff). Nothing tries again by itself.
            previewKeyNotLinked = publicKeyHex
            previewLinkError = Store.lastError ?? ""
            return
        }
        previewKeyNotLinked = nil
        if previewLinkError != nil { previewLinkError = nil }
        saved = updated
        // Clean up any stale tenant for a replaced emulator key.
        let validKeys = Set(saved.phones.map(\.key))
        for staleKey in tenants.keys where !validKeys.contains(staleKey) {
            tenants[staleKey]?.close()
            tenants.removeValue(forKey: staleKey)
        }
        if AgentIsolation.isIsolated, commandTarget == nil {
            commandTarget = phone.key
        }
        attach(phone)
        refreshEmulatorContextSnapshot()
    }

    func refreshLocalModels(forceProbe: Bool = false) {
        if let fixture = activeFixtureMode {
            let input = fixtureLocalModelsInput(for: fixture)
            let updated = LocalModelInventory.build(input)
            if updated != localModels {
                localModels = updated
            }
            return
        }

        let hasBroToken = BroAgent.hasPairToken()
        for tenant in tenants.values {
            let needsBroReconcile = tenant.backendKind == .bro && !hasBroToken
            let broEntryMismatch = hasBroToken != tenant.localModels.contains(where: { $0.id == "bro-voice" })
            if forceProbe || needsBroReconcile || broEntryMismatch {
                tenant.refreshLocalModels(forceProbe: forceProbe, notifyHost: false)
            }
        }

        var inventories: [[LocalModelEntry]] = saved.phones.compactMap { tenants[$0.key]?.localModels }
        let emuShield = Shield.shared.ui.snap
        let probe = InklingAssetProbe.inspect()
        let inklingSnap = NanoServer.liveSnapshot(probe: probe)
        let voiceEnv = VoiceAgent.environment(repo: repo, support: support)
        let downloaded = voiceEnv.map {
            SpeechInstalled.here(environment: $0, repo: repo)
        } ?? false
        let speechEnabled = !CommandLine.arguments.contains("--no-speech") && !CommandLine.arguments.contains("--no-inference")
        let modelSetupEnabled = !CommandLine.arguments.contains("--no-speech")
        // Speech runs when a phone's voice does, or when the Mac loaded the models itself: derived, kept nowhere twice
        let anyVoiceReady = tenants.values.contains(where: \.voiceReady) || macModels.speechLoaded
        let anyVoiceStarting = tenants.values.contains(where: \.voiceStarting) || macModels.speech == .starting
        let anyBroSelected = !tenants.isEmpty && tenants.values.allSatisfy { $0.backendKind == .bro }

        modelInstaller.reconcileRuntime(ModelInstallRuntimeState(
            inklingInstalled: inklingHere(probe),
            inklingReady: inklingSnap.ready,
            inklingStarting: inklingSnap.starting,
            speechInstalled: downloaded,
            speechReady: anyVoiceReady,
            speechStarting: anyVoiceStarting,
            speechEnabled: speechEnabled,
            modelSetupEnabled: modelSetupEnabled,
            voiceBackendIsBro: anyBroSelected,
            inklingHasPartialDownload: hasInklingPartialDownload()
        ))
        // the line under "On this Mac" is taken down when what it says has passed
        let stillSaid = MacLocalModels.stillSaid(modelActionMessage, here: MacLocalModels.Here(
            inklingInstalled: inklingHere(probe), speechInstalled: downloaded,
            inklingActive: inklingSnap.ready || inklingSnap.starting, speechActive: anyVoiceReady || anyVoiceStarting))
        if stillSaid != modelActionMessage { modelActionMessage = stillSaid }

        let locomoInstalledNow = FileManager.default.fileExists(atPath: support.appendingPathComponent("locomo-plugin").path)
            || tenants.values.contains(where: { $0.locomoApp != nil })
        let locomoRunningNow = LocomoPlugin.isAppRunning
        let shieldStates = [emuShield.modelState] + tenants.values.map(\.shield.ui.snap.modelState)
        let shieldModelLoadedNow = shieldStates.contains { state in
            let lower = state.lowercased()
            return !lower.isEmpty && lower != "off" && !lower.hasPrefix("model unavailable")
        }
        let env = ProcessInfo.processInfo.environment
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        resourceMonitor.updateContext(ModelResourceContext(
            inklingAssetsDirectory: InklingAssetProbe.assetsDirectory(),
            huggingFaceHubCache: ModelResourceContext.defaultHuggingFaceHubCache(environment: env.merging(AgentIsolation.speechCache(voiceEnvironmentTarget)) { _, new in new }),
            locomoRuntimeDirectory: appSupport.appendingPathComponent("com.locomomusic.mac/runtime-cpp-q8", isDirectory: true),
            shieldResourcesDirectory: Bundle.main.resourceURL,
            environment: env,
            ttsRepo: env["VIOLET_TTS"] ?? LocalModelInventory.defaultTTSRepo,
            inklingInstalled: inklingHere(probe),
            inklingRunning: inklingSnap.ready || inklingSnap.starting,
            inklingPID: NanoServer.liveProcessID(port: inklingSnap.port),
            speechInstalled: downloaded,
            speechLoaded: anyVoiceReady || anyVoiceStarting,
            speechRunning: anyVoiceReady || VoiceAgent.speechDaemonRunning,
            speechPID: VoiceAgent.speechDaemonPID,
            locomoInstalled: locomoInstalledNow,
            locomoRunning: locomoRunningNow,
            locomoPID: nil,
            shieldLoaded: shieldModelLoadedNow
        ))

        var hostInkling = inklingSnap
        if !hostInkling.ready, !hostInkling.starting { hostInkling.failure = macModels.inklingFailure }
        let phonesShown = !inventories.isEmpty
        if inventories.isEmpty {
            let appBackendSnap: AppModelBackendSnapshot
            switch appModel.backend {
            case .chat(let port): appBackendSnap = .localChat(port: port)
            case .codex: appBackendSnap = .codex
            case nil: appBackendSnap = .none
            }
            let locomoInstalled = FileManager.default.fileExists(atPath: support.appendingPathComponent("locomo-plugin").path)
            let (locomoQueued, locomoStation) = MainActor.assumeIsolated {
                (LocomoPlugin.generationQueue.queued, LocomoPlugin.activeStation)
            }
            let speechInstall = modelInstallSnapshot.byModelID["voice-vad"]
            let activeSpeechModel = modelInstallSnapshot.localVoiceGroup.activeModelName
            let activeSpeechProgress = modelInstallSnapshot.activeUnit == .speechStack ? modelInstallSnapshot.localVoiceGroup.progress : nil
            let input = LocalModelsInput(
                voiceBackendIsBro: false,
                inkling: hostInkling,
                speech: VoiceSpeechRuntimeSnapshot(
                    environmentInstalled: voiceEnv != nil,
                    modelsDownloaded: downloaded,
                    downloading: hostDownloadingVoiceModels,
                    downloadTitle: hostDownloadingVoiceModels ? (activeSpeechModel.map { "Downloading \($0)" } ?? "Downloading voice models…") : nil,
                    downloadBytes: activeSpeechProgress?.downloadedBytes.map { Int(min($0, Int64(Int.max))) },
                    downloadTotalBytes: activeSpeechProgress?.totalBytes.map { Int(min($0, Int64(Int.max))) },
                    speechEnabled: speechEnabled,
                    modelSetupEnabled: modelSetupEnabled,
                    setupError: speechInstall?.errorMessage,
                    startupError: macSpeechStartupError,
                    voiceStarting: macModels.speech == .starting,
                    voiceReady: macModels.speechLoaded,
                    daemonRunning: VoiceAgent.speechDaemonRunning,
                    // no phone is meant to be here: the row must not call one offline
                    online: macModels.speechLoaded,
                    startupDetail: macModels.speech == .starting ? MacLocalModels.startingSpeech : nil
                ),
                bro: BroRuntimeSnapshot(
                    selected: false,
                    hasPairToken: BroAgent.hasPairToken(),
                    endpoint: BroAgent.defaultEndpointString()
                ),
                builder: LocalBuilderRuntimeSnapshot(
                    port: inklingSnap.port,
                    modelID: inklingSnap.configuredModelID,
                    nanoReady: inklingSnap.ready,
                    nanoUnavailable: !inklingSnap.ready && (!inklingSnap.checkpointInstalled || !inklingSnap.runtimeInstalled)
                ),
                appModel: AppModelRuntimeSnapshot(
                    enabled: appModel.enabled,
                    backend: appBackendSnap,
                    activeApp: appModel.activeApp,
                    queuedCount: appModel.queuedCount,
                    modelLabel: appModel.activeModelLabel
                ),
                shield: ShieldTelemetrySnapshot(
                    modelState: emuShield.modelState,
                    computeUnits: emuShield.computeUnits,
                    linkUp: emuShield.linkUp,
                    windowsScored: emuShield.windowsScored,
                    lastLatencyMs: emuShield.lastLatencyMs,
                    shieldsSent: emuShield.shieldsSent
                ),
                locomo: LocomoRuntimeProbe.inspect(
                    appInstalled: locomoInstalled,
                    appRunning: LocomoPlugin.isAppRunning,
                    installing: hostLocomoInstalling,
                    generating: locomoStation != nil,
                    queuedJobs: locomoQueued,
                    activeStation: locomoStation
                ),
                mac: macForFailureAdvice
            )
            inventories.append(LocalModelInventory.build(input))
        } else if macModels.speechLoaded || macModels.speech == .starting {
            // a phone whose own voice is not running must not show Speech as off while the Mac has it loaded
            var input = LocalModelsInput()
            input.speech = VoiceSpeechRuntimeSnapshot(
                environmentInstalled: voiceEnv != nil, modelsDownloaded: downloaded, speechEnabled: speechEnabled,
                modelSetupEnabled: modelSetupEnabled, voiceStarting: macModels.speech == .starting,
                voiceReady: macModels.speechLoaded, daemonRunning: VoiceAgent.speechDaemonRunning,
                online: macModels.speechLoaded,
                startupDetail: macModels.speech == .starting ? MacLocalModels.startingSpeech : nil)
            inventories.append(LocalModelInventory.build(input).filter { ModelInstallUnit.speechStack.modelIDs.contains($0.id) })
        }
        if phonesShown, emuShield.modelState != "off" {
            let emuInput = LocalModelsInput(
                shield: ShieldTelemetrySnapshot(
                    modelState: emuShield.modelState,
                    computeUnits: emuShield.computeUnits,
                    linkUp: emuShield.linkUp,
                    windowsScored: emuShield.windowsScored,
                    lastLatencyMs: emuShield.lastLatencyMs,
                    shieldsSent: emuShield.shieldsSent
                )
            )
            let shieldOnly = LocalModelInventory.build(emuInput).filter { $0.id == "violet-shield" }
            inventories.append(shieldOnly)
        }
        let merged = LocalModelInventory.mergeHost(inventories)
        if merged != localModels {
            localModels = merged
        }
    }

    /// The Speech row's line after the Mac's own loading failed, in the words the row's advice is chosen from.
    private var macSpeechStartupError: String? {
        guard case .failed(let kind) = macModels.speech else { return nil }
        switch kind {
        case .memory: return VoiceAgent.ranOutOfMemory
        case .disk: return "No space left on device"
        case .other: return VoiceAgent.couldNotStart
        }
    }

    /// a run that switched the local models off (`--no-speech`, `--no-inference`)
    var wantsMacSpeech: Bool {
        guard let setup else { return false } // The first installer snapshot precedes onboarding.
        return localRunEnabled && setup.record.voice != false && !madeUpRun
    }

    private var localRunEnabled: Bool { !args.contains("--no-speech") && !args.contains("--no-inference") }

    /// a made-up or scripted run: nothing real is started or downloaded for it
    private var madeUpRun: Bool {
        activeFixtureMode != nil || onboarding.fixture.fresh || Snapshot.directory != nil
            || PreviewScreen.requested != nil || args.contains(where: OnboardingLaunch.automation.contains)
    }

    private var localInstalled: (inkling: Bool, speech: Bool) {
        let probe = InklingAssetProbe.inspect()
        let speech = VoiceAgent.environment(repo: repo, support: support).map {
            SpeechInstalled.here(environment: $0, repo: repo)
        } ?? false
        return (inklingHere(probe), speech)
    }

    /// Inkling counts as here only with its weights and the Python environment it starts from: weights shared from
    /// another profile with no environment in this one install the environment alone.
    private func inklingHere(_ probe: InklingAssetProbe.Inspection) -> Bool {
        InklingInstalled.counts(weights: probe.checkpointInstalled && probe.runtimeInstalled,
                                environment: VoiceAgent.environment(repo: repo, support: support) != nil)
    }

    /// The setup choice asks for the local models on this Mac, and this Mac and this run can have them.
    private func macWantsLocalModels(canStart: Bool) -> Bool {
        MacLocalModels.autoStarts(record: onboarding.record, canStart: canStart, support: onboarding.support,
                                  speechEnabled: localRunEnabled,
                                  allBro: !tenants.isEmpty && tenants.values.allSatisfy { $0.backendKind == .bro })
    }

    /// Starts the local models on this Mac by themselves, phone or no phone, when MacLocalModels says so: at
    /// launch, when an install finishes, and when the chat with no phone is shown. Asking twice starts nothing twice.
    func startLocalModelsIfWanted() {
        guard !madeUpRun else { return }
        let here = localInstalled
        // Inkling starts from the Python environment, not from the speech weights: each starts when it is here.
        let wantsLocal = macWantsLocalModels(canStart: true)
        // ChatGPT still uses the Mac speech stack, including on Macs too small for Inkling.
        guard wantsLocal || (localRunEnabled && onboarding.record.done &&
            onboarding.record.path?.wantsChatGPT == true && onboarding.record.voice == true) else { return }
        // a start that failed is not tried again by itself: the row says why, and Start is the owner's
        if wantsLocal, here.inkling, !LocalModelStartup.hasPendingInstall(modelInstallSnapshot),
           MacLocalModels.startsByItself(wanted: true, lastStartFailed: macModels.inklingFailure != nil) { macModels.startInkling() }
        if onboarding.record.voice != false,
           LocalModelStartup.canWarmSpeech(modelInstallSnapshot, installed: here.speech),
           MacLocalModels.startsByItself(wanted: true, lastStartFailed: macModels.speechFailed) { macModels.startSpeech() }
    }

    /// The Start button, on this Mac: what it answers, and the start itself when it may.
    /// What is said is nil when nothing is starting: the model already runs here, or it failed at once and the row says why.
    private func startOnThisMac(_ unit: ModelInstallUnit) -> String? {
        let here = localInstalled
        let answer = MacLocalModels.startAnswer(unit, inklingInstalled: here.inkling, speechInstalled: here.speech,
                                                speechEnabled: localRunEnabled)
        guard answer.starts, activeFixtureMode == nil else { return MacLocalModels.saidAfterStart(answer, startingNow: false) }
        let startingNow: Bool
        switch unit {
        case .inkling:
            macModels.startInkling()
            startingNow = macModels.inklingStarting
        case .speechStack:
            macModels.startSpeech()
            startingNow = macModels.speech == .starting
        }
        return MacLocalModels.saidAfterStart(answer, startingNow: startingNow)
    }

    private func hasInklingPartialDownload() -> Bool {
        let stage = InklingAssetProbe.assetsDirectory().appendingPathComponent(".checkpoint-download", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(at: stage, includingPropertiesForKeys: [.fileSizeKey]) else {
            return false
        }
        return items.contains { url in
            (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 > 0
        }
    }

    /// What a failure message's advice has to be true for: this Mac's memory, and whether ChatGPT is connected.
    private var macForFailureAdvice: LocalModelFailure.Mac {
        .here(chatGPTConnected: tenants.values.contains { $0.codexSignIn == .signedIn }
            || (MacChat.shared.account != nil && MacChat.shared.status != .signIn))
    }

    private func fixtureLocalModelsInput(for mode: ModelInstallFixtureMode) -> LocalModelsInput {
        var input = LocalModelsInput()
        input.mac = macForFailureAdvice
        let snap = modelInstallSnapshot
        let inklingInstalled = snap.state(for: "inkling-llm")?.phase.isTerminalReady == true
        let inklingReady = snap.state(for: "inkling-llm")?.phase == .readyToUse
        let speechInstalled = snap.state(for: "voice-vad")?.phase.isTerminalReady == true
        let speechReady = snap.state(for: "voice-vad")?.phase == .readyToUse
        input.inkling = InklingRuntimeSnapshot(
            port: 8080,
            ready: inklingReady,
            servedModels: inklingReady ? ["flint"] : [],
            configuredModelID: "flint",
            checkpointLabel: inklingInstalled ? "Inkling-2-Mini-4bit" : nil,
            checkpointInstalled: inklingInstalled,
            runtimeInstalled: inklingInstalled
        )
        input.speech = VoiceSpeechRuntimeSnapshot(
            environmentInstalled: speechInstalled,
            modelsDownloaded: speechInstalled,
            downloading: snap.activeUnit == .speechStack,
            speechEnabled: true,
            modelSetupEnabled: true,
            voiceReady: speechReady,
            daemonRunning: speechReady,
            workerRunning: speechReady,
            online: speechReady
        )
        input.builder = LocalBuilderRuntimeSnapshot(
            workerRunning: inklingReady,
            ready: inklingReady,
            port: 8080,
            modelID: "flint",
            nanoReady: inklingReady,
            nanoUnavailable: !inklingInstalled
        )
        input.appModel = AppModelRuntimeSnapshot(
            enabled: true,
            backend: inklingReady ? .localChat(port: 8080) : .none
        )
        #if DEBUG
        if mode == .stopped && AgentIsolation.isIsolated {
            switch ProcessInfo.processInfo.environment["VIOLET_MODEL_FAILURE_FIXTURE"] {
            case "combined":
                input.speech.daemonRunning = true
                input.inkling.lastError = "Inkling ran out of GPU memory (Metal: Insufficient Memory)."
            case "speech":
                input.inkling.ready = true
                input.speech.startupError = "Speech ran out of memory"
            case "disk":
                input.speech.setupError = "No space left on device"
            default: break
            }
        }
        #endif
        input.locomo = LocomoRuntimeSnapshot(appInstalled: false)
        input.dictation = DictationRuntimeSnapshot(authorized: true, available: true, supportsOnDevice: true)
        return input
    }

    private func syncInstallerStateToTenants(_ snapshot: ModelInstallSnapshot) {
        for tenant in tenants.values {
            tenant.syncHostInstallSnapshot(snapshot)
        }
    }

    func syncActionFeedback(from tenant: AgentModel) {
        importingInkling = tenant.importingInkling
        modelActionMessage = tenant.modelActionMessage
    }

    func setModelsViewVisible(_ visible: Bool) {
        if visible {
            modelsViewVisibleCount += 1
        } else {
            modelsViewVisibleCount = max(0, modelsViewVisibleCount - 1)
        }
        guard activeFixtureMode == nil else { return }
        resourceMonitor.setVisible(modelsViewVisibleCount > 0)
        if visible {
            tenants.values.forEach { $0.refreshLocalModels(notifyHost: false) }
            refreshLocalModels(forceProbe: true)
        }
    }

    func refreshModelResources(forceDiskRescan: Bool = false) {
        guard activeFixtureMode == nil else { return }
        resourceMonitor.refresh(forceDiskRescan: forceDiskRescan)
    }

    /// The voice environment Settings owns. A developer checkout's environment is not: it is left alone.
    private var ownsVoiceEnvironment: Bool {
        voiceEnvironmentTarget.standardizedFileURL == support.appendingPathComponent("voice-env").standardizedFileURL
    }

    private var modelRemover: ModelAssetRemover {
        ModelAssetRemover(
            support: support,
            inklingAssets: InklingAssetProbe.assetsDirectory(),
            voiceEnvironment: ownsVoiceEnvironment ? voiceEnvironmentTarget : nil,
            // where download_models.py put them: the cache this process's environment names
            hubCache: ModelResourceContext.defaultHuggingFaceHubCache(),
            speechModelList: SpeechModelDownloads.listFile(repo: repo)
        )
    }

    private func removalFacts(_ unit: ModelInstallUnit) -> ModelRemovalCopy.Facts {
        let probe = InklingAssetProbe.inspect()
        return ModelRemovalCopy.Facts(
            buildInProgress: tenants.values.contains { ModelRemovalStops.phone(unit, $0.removalState).contains(.build) },
            inklingInstalled: inklingHere(probe),
            voiceCarriesOn: !tenants.isEmpty && tenants.values.allSatisfy { $0.backendKind == .bro }
        )
    }

    /// What the confirmation says, measured when the owner asks: what goes, how much, and what stops.
    func removalExplanation(id: String) -> String {
        guard let unit = ModelInstallUnit.unit(for: id) else { return "You can install this model again later." }
        return ModelRemovalCopy.confirmation(unit: unit, plan: try? modelRemover.plan(unit, holdingLock: false),
                                             facts: removalFacts(unit))
    }

    private var removalGate: ModelRemovalGate.State {
        ModelRemovalGate.State(fixture: activeFixtureMode != nil, importing: importingInkling, downloading: hostDownloadingVoiceModels,
                               installerBusy: modelInstaller.isBusy, ownsEnvironment: ownsVoiceEnvironment)
    }

    func canRemoveModel(id: String) -> Bool {
        let remover = modelRemover
        return ModelRemovalGate.canRemove(ModelInstallUnit.unit(for: id), state: removalGate) { remover.hasAnything(of: $0) }
    }

    // One part of Speech (Silero VAD, …): the same gate, steps and order, for that part's repositories only.

    private func isSpeechPart(_ id: String) -> Bool { ModelInstallUnit.speechStack.modelIDs.contains(id) }

    private func partName(_ id: String) -> String { localModels.first { $0.id == id }?.name ?? "This model" }

    func canRemovePart(id: String) -> Bool {
        guard isSpeechPart(id) else { return false }
        let remover = modelRemover
        return ModelRemovalGate.canRemove(.speechStack, state: removalGate) { remover.hasAnything(of: $0, part: id) }
    }

    func partRemovalExplanation(id: String) -> String {
        ModelRemovalCopy.partConfirmation(name: partName(id),
                                          plan: try? modelRemover.plan(.speechStack, part: id, holdingLock: false),
                                          facts: removalFacts(.speechStack))
    }

    func removePart(id: String) {
        guard canRemovePart(id: id) else {
            modelActionMessage = ModelRemovalCopy.notNow
            return
        }
        let name = partName(id)
        let outcome = ModelRemoval.run(.speechStack, installBusy: ModelRemovalGate.installBusy(removalGate),
                                       steps: RemovalSteps(host: self, remover: modelRemover, part: id))
        if case .refused(let error) = outcome { log("model removal refused (\(id)): \(error.detail)") }
        modelActionMessage = ModelRemovalCopy.partResult(name: name, outcome: outcome)
        refreshLocalModels(forceProbe: true)
        refreshModelResources(forceDiskRescan: true)
    }

    /// Each stop, carried out; MacModelStops keeps the order, for a removal and at quit.
    private struct Stopper: MacModelStopping {
        let host: HostModel

        func pauseLocalSetup() { host.setup?.pausedLocal() }
        func stopPhones(for unit: ModelInstallUnit) { for tenant in host.tenants.values { tenant.prepareForModelRemoval(unit) } }
        func closePhones() {
            for tenant in host.tenants.values { tenant.close() }
            host.tenants.removeAll()
        }
        func stopMacInkling() { host.macModels.stop(.inkling) }
        func stopMacSpeechLoader() {
            MacLiveVoice.invalidate()
            host.macModels.stop(.speechStack)
        }
        func stopSpeechProcess() { VoiceAgent.stopSharedModels() }
    }

    /// HostModel's side of a removal; ModelRemoval.run keeps the order.
    private struct RemovalSteps: ModelRemovalSteps {
        let host: HostModel
        let remover: ModelAssetRemover
        /// one part of Speech only
        var part: String? = nil

        func plan(_ unit: ModelInstallUnit) throws -> ModelRemovalPlan { try remover.plan(unit, part: part) }

        func stopUsers(of unit: ModelInstallUnit) { MacModelStops.removal(of: unit, on: Stopper(host: host)) }

        func delete(_ plan: ModelRemovalPlan) -> ModelRemovalResult {
            for url in plan.skipped { host.log("model removal: left a symlink in place: \(url.path)") }
            let result = remover.delete(plan)
            for url in result.failed { host.log("model removal: could not delete \(url.path)") }
            return result
        }

        func settle(_ unit: ModelInstallUnit, result: ModelRemovalResult) {
            if unit == .speechStack && result.failed.isEmpty { host.setup?.removedSpeech() }
            host.modelInstaller.unitRemoved(unit)
            for tenant in host.tenants.values { tenant.modelRemoved(unit) }
        }
    }

    func removeModel(id: String) {
        guard let unit = ModelInstallUnit.unit(for: id), canRemoveModel(id: id) else {
            modelActionMessage = ModelRemovalCopy.notNow
            return
        }
        let outcome = ModelRemoval.run(unit, installBusy: ModelRemovalGate.installBusy(removalGate),
                                       steps: RemovalSteps(host: self, remover: modelRemover))
        if case .refused(let error) = outcome { log("model removal refused (\(ModelRemovalCopy.name(unit))): \(error.detail)") }
        modelActionMessage = ModelRemovalCopy.result(unit: unit, outcome: outcome)
        refreshLocalModels(forceProbe: true)
        refreshModelResources(forceDiskRescan: true)
    }

    func installInkling() {
        guard !importingInkling else { return }
        modelActionMessage = nil
        modelInstaller.install(modelID: "inkling-llm")
    }

    /// This Mac for Settings → Models: chip and memory as setup counts them, and ChatGPT as it is now. Room on
    /// the disk is asked there for what is still to download, not as setup's first install.
    private func guidanceForModels() -> (guidance: MacGuidance, freeBytes: Int64?) {
        var mac = setup?.mac ?? MacFacts(memoryBytes: ProcessInfo.processInfo.physicalMemory)
        let free = mac.freeBytes
        mac.freeBytes = nil
        let chat = MacChat.shared
        let chatGPT: ChatGPTState = !MacChat.available ? .unavailable
            : (chat.account != nil || chat.status == .ready) ? .signedIn(chat.account) : .signedOut
        return (MacGuidance.check(mac, chatGPT: chatGPT), free)
    }

    /// The line at the top of Settings → Models: whether the local models run on this Mac, and whether what is
    /// still to download fits on its disk.
    var modelsGuidanceLine: String {
        let (guidance, free) = guidanceForModels()
        let space = guidance.local.ok
            ? MacGuidance.spaceRefusal(installing: MacGuidance.missing(modelInstallSnapshot), snapshot: modelInstallSnapshot,
                                       speechPartlyHere: speechPartlyHere, freeBytes: free)
            : nil
        return guidance.modelsPageLine(space: space)
    }

    /// Speech is not installed, and some of its models are still on disk (one part was removed): installing it
    /// again downloads only what is missing.
    private var speechPartlyHere: Bool {
        guard activeFixtureMode == nil, MacGuidance.missing(modelInstallSnapshot).contains(.speechStack) else { return false }
        let remover = modelRemover
        return ModelInstallUnit.speechStack.modelIDs.contains { remover.hasAnything(of: .speechStack, part: $0) }
    }

    /// A download is not started on a Mac that cannot run the local models, or when it does not fit on the disk:
    /// one sentence says why (MacGuidance.installRefusal).
    private func refusedInstall(_ units: Set<ModelInstallUnit>) -> Bool {
        let (guidance, free) = guidanceForModels()
        guard let refusal = guidance.installRefusal(units, snapshot: modelInstallSnapshot, speechPartlyHere: speechPartlyHere,
                                                    freeBytes: free) else { return false }
        modelActionMessage = refusal
        log("model download not started: \(refusal)")
        return true
    }

    func installModel(id: String) {
        if id == "locomo-music" {
            performLocalModelAction(.installLocomo)
            return
        }
        guard !importingInkling else { return }
        modelActionMessage = nil
        if let unit = ModelInstallUnit.unit(for: id) {
            if refusedInstall([unit]) { return }
            setup?.requestedLocal([unit])
        }
        modelInstaller.install(modelID: id)
    }

    func installAllLocalVoice() {
        guard !importingInkling else { return }
        modelActionMessage = nil
        let missing = MacGuidance.missing(modelInstallSnapshot)
        if refusedInstall(missing) { return }
        setup?.requestedLocal(missing)
        modelInstaller.installAllLocalVoice()
    }

    func cancelInstall(modelID: String? = nil) {
        // stopped by the user: a later launch does not take the download up again by itself
        setup?.pausedLocal()
        modelInstaller.cancel(modelID: modelID)
    }

    func resumeInstall(modelID: String) {
        guard !importingInkling else { return }
        modelActionMessage = nil
        if let unit = ModelInstallUnit.unit(for: modelID), refusedInstall([unit]) { return }
        setup?.requestedLocal(ModelInstallUnit.unit(for: modelID).map { [$0] } ?? Set(ModelInstallUnit.allCases))
        modelInstaller.resume(modelID: modelID)
    }

    func retryInstall(modelID: String) {
        if modelID == "locomo-music" {
            performLocalModelAction(.installLocomo)
            return
        }
        guard !importingInkling else { return }
        modelActionMessage = nil
        if let unit = ModelInstallUnit.unit(for: modelID), refusedInstall([unit]) { return }
        setup?.requestedLocal(ModelInstallUnit.unit(for: modelID).map { [$0] } ?? [])
        modelInstaller.retry(modelID: modelID)
    }

    func startModel(id: String) {
        if id == "inkling-llm" || id == "local-builder" {
            performLocalModelAction(.retryInkling)
        } else if ModelInstallUnit.speechStack.modelIDs.contains(id) {
            performLocalModelAction(.startVoiceModels)
        }
    }

    func performLocalModelAction(_ action: LocalModelAction) {
        if action == .installInkling {
            installInkling()
            return
        }
        if action == .installVoiceModels {
            guard !importingInkling else { return }
            modelActionMessage = nil
            modelInstaller.install(modelID: "voice-vad")
            return
        }
        if installingInkling && action == .importInkling { return }
        let tenant = saved.phones.first.flatMap({ tenants[$0.key] }) ?? tenants.values.first
        if action == .retryInkling || action == .startVoiceModels {
            // This Mac starts its models itself; a phone's agent then follows as one more user of them.
            let said = startOnThisMac(action == .retryInkling ? .inkling : .speechStack)
            if let tenant {
                tenant.performLocalModelAction(action)
                syncActionFeedback(from: tenant)
            }
            if tenant == nil || modelActionMessage == nil { modelActionMessage = said }
            refreshLocalModels()
            return
        }
        if let tenant {
            tenant.performLocalModelAction(action)
            syncActionFeedback(from: tenant)
            return
        }
        switch action {
        case .installInkling, .installVoiceModels, .startVoiceModels, .retryInkling:
            return
        case .installLocomo:
            guard !hostLocomoInstalling else { return }
            hostLocomoInstalling = true
            modelActionMessage = "Downloading and verifying Locomo Music…"
            refreshLocalModels()
            let reg = support.appendingPathComponent("locomo-plugin")
            Task { @MainActor in
                defer {
                    hostLocomoInstalling = false
                    refreshLocalModels()
                }
                do {
                    let app = try await LocomoSetup.installApp()
                    if LocomoPlugin.encoder == nil {
                        modelActionMessage = "Installing ffmpeg for phone playback…"
                        try await LocomoSetup.installEncoder()
                    }
                    modelActionMessage = "Preparing Locomo’s music models…"
                    try await LocomoSetup.prepareModels(app) { self.modelActionMessage = $0 }
                    try Data().write(to: reg, options: .atomic)
                    locomoChanged(app)
                    modelActionMessage = "Locomo Music models ready."
                    refreshModelResources(forceDiskRescan: true)
                } catch {
                    modelActionMessage = error.localizedDescription
                }
            }
        case .importInkling:
            guard !importingInkling else { return }
            let panel = NSOpenPanel()
            panel.title = "Import Inkling 2 Mini"
            panel.message = "Choose an Inkling folder (containing checkpoint/, \(InklingAssetProbe.runtimeDirectoryName)/, or draft/) or any individual component folder."
            panel.prompt = "Import"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            guard panel.runModal() == .OK, let source = panel.url else { return }
            importingInkling = true
            modelActionMessage = "Importing Inkling assets from \(source.lastPathComponent)…"
            Task { @MainActor in
                let result: Result<InklingAssetInstaller.ImportResult, Error> = await Task.detached(priority: .utility) {
                    do { return .success(try InklingAssetInstaller.install(from: source)) }
                    catch { return .failure(error) }
                }.value
                importingInkling = false
                switch result {
                case .success(let outcome): modelActionMessage = outcome.summary
                case .failure(let error): modelActionMessage = error.localizedDescription
                }
                refreshLocalModels()
                refreshModelResources(forceDiskRescan: true)
            }
        case .openInklingFolder:
            let dir = InklingAssetProbe.assetsDirectory()
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                NSWorkspace.shared.open(dir)
                modelActionMessage = "Place checkpoint/ and \(InklingAssetProbe.runtimeDirectoryName)/ in \(dir.path)."
            } catch {
                modelActionMessage = "Could not open Inkling folder: \(error.localizedDescription)"
            }
        }
    }

    func start() {
        guard timer == nil else { return }
        watchHandOff()
        if args.contains("--unpair") {
            // Legacy automation resets its isolated single-phone test profile.
            if saved.phones.count == 1 { saved.forget(saved.phones[0].key); Store.save(saved) }
        }
        if let invitation = commandInvitation { commandTarget = invitation.phoneKey.hex }
        else if !args.contains("--show-code"), saved.phones.count == 1 { commandTarget = saved.phones[0].key }
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { issue = error.localizedDescription }
        Task { @MainActor in
            _ = await buildServices.warm(repo: repo, template: workspaceTemplate, log: support.appendingPathComponent("workspace-setup.log"))
        }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? HermeticToolchain.shared.osWorkspace.syncIfSeeded()
        }
        phoneTwinSync.selectHandset(physicalPhone?.key)
        for p in saved.phones where p.isEmulator || p.key == physicalPhone?.key {
            attach(p, refreshModels: false)
        }
        let key: URL? = ProcessInfo.processInfo.environment["VIOLET_SHIELD_KEY"].map { URL(fileURLWithPath: $0) }
            ?? (hasLocalCheckout ? repo.appendingPathComponent("build/shield/companion-signing.pem") : nil)
        Shield.shared.start(emulatorKey: key, dataDirectory: support.appendingPathComponent("phones/emulator-socks/shield"))
        local = LocalCompanion(repo: repo, directory: localCompanionDirectory, invitation: { [weak self] in self?.inviteEmulator() }) { [weak self] port in
            guard let self else { return }
            self.localPort = port
            for tenant in self.tenants.values where tenant.phone?.relay == LocalCompanion.relay {
                tenant.connect(localPort: port)
            }
        }
        local?.start()
        // the chat with no phone asks here who answers it, each time a message goes
        MacChat.shared.local = MacChat.LocalRoute(
            answers: { [weak self] in self?.macChatAnswersLocally ?? false },
            port: { [weak self] in self?.macModels.port ?? NanoServer.defaultPort })
        VoiceChat.makeLive = MacLiveVoice.make
        wirePlaces()
        watchChats()
        // the apps that waited for Preview in the version before this one wait again (looked for once)
        MacChat.shared.takeEarlierBuilds(previewKey: saved.phones.first(where: \.isEmulator)?.key)
        // what waited when the app last quit is offered with the places as they are now (cards that ask about the
        // handset ask only while one is paired)
        handOffWaitingBuilds()
        // a voice assistant that is free hears what the Mac's chat has said since
        MacChat.shared.onTurnEnded = { [weak self] in self?.tenants.values.forEach { $0.chatContextChanged() } }
        if let invitation = commandInvitation { pair(invitation) }
        if args.contains("--show-code") { showCode() }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            var anyChanged = false
            for tenant in self.tenants.values {
                if tenant.tick() { anyChanged = true }
            }
            if anyChanged || self.modelsViewVisibleCount > 0 {
                self.refreshLocalModels()
            }
        }
        refreshLocalModels()
        // local models chosen at setup and not all here (the app quit mid-download): carry on, unless the user stopped it
        // never in a made-up or scripted run
        let madeUp = madeUpRun
        if LocalWait.resumes(record: onboarding.record, snapshot: modelInstallSnapshot, support: onboarding.support,
                             fixture: madeUp) {
            switch SetupPlan.installRequest(LocalWait.resumeUnits(record: onboarding.record, snapshot: modelInstallSnapshot)) {
            case .both: modelInstaller.installAllLocalVoice()
            case .one(let id): modelInstaller.install(modelID: id)
            case .none: break
            }
        } else if !madeUp, !onboarding.record.localPaused,
                  // someone uses the local models here: a phone on them, or this Mac by the setup choice
                  tenants.values.contains(where: { $0.backendKind == .local && $0.speechEnabled })
                    || macWantsLocalModels(canStart: true),
                  InklingAssetProbe.needsRuntimeUpgrade() {
            // (when it is installed, the Mac's own start follows: modelInstaller.onUnitInstalled)
            installInkling()
        }
        // A resumed Inkling download has no speech completion callback on this launch.
        startLocalModelsIfWanted()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        ownerOS.appEnds()
        // a download the next launch takes up again ends with the app (its partial files stay); any other is left
        // to finish by itself, as before
        if onboarding.record.path?.wantsLocal == true, !onboarding.record.localPaused {
            modelInstaller.cancel(modelID: nil)
        }
        endPairing()
        // the phones' agents, then the Mac's own place at the Inkling server and its speech loader: last, so the
        // processes end with the app
        macModels.goQuiet()
        MacModelStops.quit(on: Stopper(host: self))
        local?.stop()
    }

    private func attach(_ p: PairedPhone, refreshModels: Bool = true) {
        guard p.isEmulator || p.key == physicalPhone?.key else { return }
        guard p.key.count == 64, Data(hex: p.key)?.count == 32 else {
            issue = "A saved phone has an invalid pairing key."
            return
        }
        if let existing = tenants[p.key] {
            existing.phone = p
            configureCommands(for: existing)
            existing.connect(localPort: localPort)
            refreshEmulatorContextSnapshot()
            return
        }
        do {
            let directory = try PhoneFiles.prepare(key: p.key, support: support, legacyOwner: legacyWorkspaceOwner)
            let tenant = AgentModel(host: self, phone: p, directory: directory)
            tenants[p.key] = tenant
            startPreviewAgent()
            configureCommands(for: tenant)
            tenant.connect(localPort: localPort)
            refreshEmulatorContextSnapshot()
            if refreshModels {
                refreshLocalModels()
            }
        } catch {
            issue = "Couldn’t open the profile for \(p.displayName). \(error.localizedDescription)"
        }
    }

    private func configureCommands(for tenant: AgentModel) {
        guard !configuredCommands, let key = tenant.phone?.key, key == commandTarget else { return }
        configuredCommands = true
        tenant.configureCommandLine(args)
    }

    /// Apply the unified picker to an explicit, stable set of saved device identities.
    /// Persist before restarting sessions so offline devices and future tenants
    /// receive the same selection, including a repeated pick that repairs drift.
    @discardableResult
    func setConversationBackend(_ kind: AgentBackendKind, source: AgentModel) -> String? {
        guard let key = source.phone?.key, tenants[key] === source else {
            return "Check your pairing on the Mac."
        }
        let target = kind
        // the one already chosen: send it to the phone again, which repairs one left on another, and refuse nothing
        let again = source.backendKind == target
        guard target.canUse() else {
            source.sendChatModels(force: true)
            return again ? nil : "Set up Bro on your Mac first."
        }
        var proposed = saved
        let keys = proposed.selectConversationBackend(target.rawValue, sourceKey: key)
        guard !keys.isEmpty else { return "Check your pairing on the Mac." }
        guard !keys.contains(where: { tenants[$0]?.backendKind != target && tenants[$0]?.handsetModelPickerBusy == true }) else {
            if again { source.sendChatModels(force: true); return nil }
            let error = "Try again when the reply or task ends."
            source.sendChatModels(force: true, error: error)
            return error
        }
        guard Store.save(proposed) else {
            let error = "Check storage on your Mac."
            source.sendChatModels(force: true, error: error)
            return error
        }
        saved = proposed
        for key in keys {
            guard let phone = saved.phones.first(where: { $0.key == key }),
                  let tenant = tenants[key] else { continue }
            tenant.phone = phone
            tenant.applySavedBackend(target)
            tenant.sendChatModels(force: true)
        }
        return nil
    }

    func update(_ phone: PairedPhone) {
        guard let i = saved.phones.firstIndex(where: { $0.key == phone.key }) else { return }
        var normalized = phone
        normalized.name = PairedPhone.normalizedName(phone.name)
        saved.phones[i] = normalized
        tenants[phone.key]?.phone = normalized
        Store.save(saved)
    }

    func makePrimary(_ key: String) {
        guard tenants[key] != nil else { return }
        saved.makePrimary(key)
        for p in saved.phones { tenants[p.key]?.phone = p }
        Store.save(saved)
    }

    @discardableResult
    func forget(_ key: String, notifyPhone: Bool = false) -> Bool {
        var next = saved
        next.forget(key)
        guard Store.save(next) else {
            issue = "Could not save the unpairing. Try again."
            return false
        }
        saved = next
        guard let tenant = tenants.removeValue(forKey: key) else {
            phoneTwinSync.selectHandset(physicalPhone?.key)
            return true
        }
        if notifyPhone { tenant.sendPhoneJSON(["t": "unpair"]) }
        phoneTwinSync.selectHandset(physicalPhone?.key)
        refreshEmulatorContextSnapshot()
        // Give a locally requested encrypted unpair a chance to leave via HTTP polling.
        tenant.detach()
        MacChat.forgetDevice(deviceSupport: tenant.support)
        configureAppModel(nil, for: key, label: "", login: nil)
        refreshLocalModels()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { tenant.close() }
        return true
    }

    func locomoChanged(_ url: URL?) { tenants.values.forEach { $0.setLocomo(url) } }

    func recordFirstApp(_ key: String) {
        if saved.phonesWithFirstApp == nil { saved.phonesWithFirstApp = [] }
        saved.phonesWithFirstApp?.insert(key)
        Store.save(saved)
    }

    func configureAppModel(_ backend: AppModelService.Backend?, for key: String, label: String, login: CodexLogin?) {
        if let login { appLogin = login }
        if let backend, tenants[key] != nil { appBackends[key] = (backend, label) }
        else { appBackends.removeValue(forKey: key) }
        // A second phone's readiness probe can finish while the first has an app request in flight.
        // Prefer the shared signed-in account, falling back to a ready local server.
        let ready = saved.phones.compactMap { appBackends[$0.key] }
        let signedIn = ready.first { entry in
            if case .codex = entry.0 { return true }
            return false
        }
        let selected = signedIn ?? ready.first
        appModel.setBackend(selected?.0)
        for tenant in tenants.values { tenant.appModelChanged(label: selected?.1 ?? "") }
    }

    func requestModels(for tenant: AgentModel) {
        // ChatGPT alone was chosen at setup, or the user stopped the download or removed Speech: nothing downloads by itself
        guard LocalWait.downloadsForPhone(record: setup?.record, setupEnabled: tenant.modelSetupEnabled,
                                          bro: tenant.backendKind == .bro) else { return }
        modelInstaller.install(modelID: "voice-vad")
    }

    func modelsFinished(_ source: AgentModel) {
        guard modelDownload === source else { return }
        modelDownload = nil
        for tenant in tenants.values where tenant !== source {
            tenant.modelSetupFinished(ready: source.voiceModelsDownloaded, error: source.modelSetupMessage)
        }
        if source.voiceModelsDownloaded { source.modelsInstalled() }
    }

    private func newPairingLink(targetForCommands: Bool = false, userFacing: Bool = true) -> PhoneLink {
        endPairing()
        if userFacing { leavePairingRoom() }
        let replacement = physicalReplacementKey
        let id = UUID()
        invitationID = id
        let link = PhoneLink(identity: identity) { [weak self] event in
            guard let self, self.invitationID == id else { return }
            switch event {
            case .relay(let up):
                guard userFacing else { return }
                self.relayUp = up
                if up {
                    self.pairingError = nil
                    self.pairingConnecting = self.scanning
                } else {
                    self.pairingConnecting = false
                    self.pairingError = "The relay connection was interrupted. Check both internet connections and try again."
                }
            case .paired(let incoming):
                // This Mac changes rooms now; the phone does once our answer reaches it.
                let retiring = self.pairingLink
                self.invitationID = nil
                self.pairingLink = nil
                self.relayUp = false
                self.scanning = false
                self.clearCode()
                self.pairingConnecting = false
                var next = self.saved
                guard let phone = next.acceptPairing(incoming, replacing: replacement) else {
                    self.pairingError = "This Mac app is already paired. Choose Replace phone to pair another Violet."
                    self.physicalReplacementKey = nil
                    retiring?.stop()
                    return
                }
                self.physicalReplacementKey = nil
                guard Store.save(next, allowInteraction: userFacing) else {
                    self.pairingError = Store.lastError ?? "Could not save this pairing. Your previous phone is still selected."
                    retiring?.stop()
                    return
                }
                self.saved = next
                self.reconcilePhysicalBinding()
                self.pairingError = nil
                if targetForCommands { self.commandTarget = phone.key }
                self.attach(phone)
                // Its folder here is kept by the phone's key, so builds from before an unpairing are in it.
                self.tenants[phone.key]?.retireMissionsForNewPairing()
                if userFacing { self.pairingCompletion = UUID() }
                self.settledLink?.stop()
                self.settledLink = retiring
                DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self, weak retiring] in
                    guard let self, let retiring, self.settledLink === retiring else { return }
                    self.leavePairingRoom()
                }
            default: break
            }
        }
        link.localRelayPort = localPort
        pairingLink = link
        return link
    }

    /// A view appearing may retry silently. Only a direct pairing action may ask macOS for approval.
    @discardableResult
    func preparePairing(allowInteraction: Bool) -> Bool {
        guard let restored = Store.reload(allowInteraction: allowInteraction) else {
            pairingError = Store.lastError ?? "This Mac can’t open its pairing keys. Unlock the login Keychain and try again."
            return false
        }
        if pairingKeysAvailable && restored.seed != saved.seed {
            pairingError = "This Mac’s saved identity changed while Violet was open. Quit and reopen Violet to load it safely."
            return false
        }
        let recovered = !pairingKeysAvailable
        identity = Store.identity(restored)
        saved = restored
        pairingKeysAvailable = true
        pairingError = nil
        reconcilePhysicalBinding()
        for phone in restored.phones where tenants[phone.key] == nil { attach(phone) }
        if recovered { linkPreviewToRecoveredKeys() }
        return canPairPhysicalPhone
    }

    func beginScanning() -> Bool {
        cancelPairing()
        guard preparePairing(allowInteraction: true) else { return false }
        scanning = true
        return true
    }

    func pair(_ invitation: Invitation) {
        guard !invitation.fromMac else {
            pairingError = "Show the code from your Violet phone to this Mac’s camera."
            return
        }
        // The camera flow already loaded the identity in its explicit start action.
        if !scanning {
            guard preparePairing(allowInteraction: true) else { return }
        }
        guard canPairPhysicalPhone else { return }
        let link = newPairingLink()
        scanning = true
        pairingConnecting = true
        link.pair(invitation)
        expire(link, after: 90, message: "The phone didn’t finish connecting. Check both internet connections, then scan its current code again.")
    }

    private func inviteEmulator() -> String? {
        guard localPort != nil, pairingKeysAvailable, !scanning, pairingLink == nil else { return nil }
        let link = newPairingLink(userFacing: false)
        let code = link.invite(relay: LocalCompanion.relay, name: Host.current().localizedName ?? "Mac")
        expire(link, after: 45)
        return code
    }

    func showCode(allowInteraction: Bool = false) {
        guard preparePairing(allowInteraction: allowInteraction) else { return }
        let relay: String
        if let i = args.firstIndex(of: "--relay"), i + 1 < args.count { relay = args[i + 1] }
        else { relay = ProcessInfo.processInfo.environment["VIOLET_AGENT_RELAY"] ?? Store.productionRelay }
        let link = newPairingLink(targetForCommands: args.contains("--show-code") && !configuredCommands)
        let code = link.invite(relay: relay, name: Host.current().localizedName ?? "Mac")
        showingCode = code
        expire(link, after: 180, message: "This code expired. Try again for a new code.")
        if args.contains("--show-code") {
            try? code.write(to: support.appendingPathComponent("pairing-code.txt"), atomically: true, encoding: .utf8)
            if let png = qrPNG(code) { try? png.write(to: support.appendingPathComponent("pairing-code.png")) }
        }
    }

    func cancelCode() {
        if showingCode != nil { endPairing() }
    }

    func cancelScanning() {
        if scanning { cancelPairing() }
    }

    func cancelPairing() {
        endPairing()
        pairingError = nil
    }

    private func expire(_ link: PhoneLink, after seconds: TimeInterval, message: String? = nil) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak link] in
            guard let self, let link, self.pairingLink === link else { return }
            self.endPairing()
            if let message { self.pairingError = message }
        }
    }

    private func clearCode() {
        showingCode = nil
        for file in ["pairing-code.txt", "pairing-code.png"] {
            try? FileManager.default.removeItem(at: support.appendingPathComponent(file))
        }
    }

    private func leavePairingRoom() {
        settledLink?.stop()
        settledLink = nil
    }

    private func endPairing(clearReplacement: Bool = false) {
        if clearReplacement { physicalReplacementKey = nil }
        pairingConnecting = false
        scanning = false
        invitationID = nil
        pairingLink?.stop()
        pairingLink = nil
        relayUp = false
        clearCode()
    }

    func log(_ message: String) {
        let line = Data(("\(ISO8601DateFormatter().string(from: Date())) \(message)\n").utf8)
        let file = support.appendingPathComponent("host.log")
        logLock.lock()
        defer { logLock.unlock() }
        if let h = try? FileHandle(forWritingTo: file) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line)
        } else {
            try? line.write(to: file, options: .atomic)
        }
    }

    // MARK: - Zero-Mouse-Hijack Mac Eval Hooks

    /// Dispatches a chat message through the active conversation composer path without touching
    /// the user's mouse, keyboard, or window focus.
    @MainActor func sendMacChat(text: String, newChat: Bool = false) -> [String: Any] {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return ["ok": false, "sent": false, "error": "Chat message text is empty."] }
        let mac = MacChat.shared
        // a new chat can be the very thing that lets this message go
        var started = false
        if newChat, mac.decision.needsNewChat {
            archiveAndStartNewChat()
            started = true
        }
        // (ChatGPT is not started for a chat Inkling answers)
        if mac.status == .off, !mac.answersLocally { mac.start() }
        // the same yes or no as the composer
        let composer = Self.macComposer(mac)
        guard composer.canCompose else {
            return ["ok": false, "sent": false, "blocked": true,
                    "reason": composer.hint.isEmpty ? ChatSendRouter.defaultBlockedReason : composer.hint,
                    "provider": "mac_chat", "phoneKey": ""]
        }
        if newChat, !started { archiveAndStartNewChat() }
        let sent = mac.send(clean)
        var result: [String: Any] = ["ok": sent, "sent": sent, "provider": "mac_chat", "phoneKey": "", "text": clean]
        if !sent {
            result["blocked"] = true
            result["reason"] = mac.decision.refusal ?? ChatSendRouter.defaultBlockedReason
        }
        return result
    }

    /// Whether the typed chat on this Mac may send now, and what to say when not.
    /// When Inkling answers it (the owner's setup choice, with no phone), that is whether Inkling is running.
    static func macComposer(_ mac: MacChat) -> (canCompose: Bool, hint: String) {
        guard mac.answersLocally else { return mac.composer }
        let gate = AppDelegate.shared.macLocalChatGate
        return (gate.canCompose, gate.hint)
    }

    /// Whether Inkling on this Mac answers the current chat: the chat's own model (picked by the owner, or fixed by
    /// its first line), and in a chat where nothing was said yet the setup choice and whether ChatGPT can.
    var macChatAnswersLocally: Bool { answersLocally(chatsModel: chatStore.currentModel) }

    /// Whether Inkling answers a chat with this model (nil: nobody picked, and nothing was said in it yet).
    func answersLocally(chatsModel model: ChatModelPick?) -> Bool {
        let path = onboarding.record.path
        return MacLocalChatRule.localAnswers(
            picked: model.map(\.isLocal),
            wantsLocal: path?.wantsLocal == true, wantsChatGPT: path?.wantsChatGPT != false,
            chatGPTConnected: !MacChat.shared.chatGPTNotConnected,
            localInstalled: modelInstallSnapshot.state(for: "inkling-llm")?.phase.isTerminalReady == true)
    }

    /// The local chat's composer: the download first, then Inkling itself, as this Mac holds it.
    var macLocalChatGate: MacLocalChatGate.Answer {
        let snapshot = modelInstallSnapshot
        let inklingHere = snapshot.state(for: "inkling-llm")?.phase.isTerminalReady == true
        let wait = MacLocalChatGate.waitsForInstall(inklingInstalled: inklingHere) ? Optional(LocalWait.waiting(snapshot)) : nil
        let inkling: MacLocalChatGate.Inkling
        if activeFixtureMode != nil {
            // a made-up Models page: Inkling is as it says
            inkling = snapshot.state(for: "inkling-llm")?.phase == .readyToUse ? .ready : .off
        } else {
            let server = NanoServer.liveSnapshot(probe: InklingAssetProbe.inspect())
            inkling = MacLocalChatGate.inkling(macReady: macModels.inklingReady, macStarting: macModels.inklingStarting,
                                               serverReady: server.ready, serverStarting: server.starting)
        }
        return MacLocalChatGate.composer(install: wait, inkling: inkling)
    }

    /// Captures the Violet Agent main window to PNG using `CGWindowListCreateImage` without
    /// activating the app or hijacking mouse/keyboard focus. Falls back to view bitmap rendering
    /// if the window server image is unavailable (e.g. offscreen or headless test).
    @MainActor func captureMainWindowPNG() -> Data? {
        let candidates = NSApp.windows.filter { w in
            w.isVisible && w.frame.width >= 200 && w.frame.height >= 200 && w.level == .normal
        }
        guard let window = NSApp.mainWindow ?? candidates.first ?? NSApp.windows.first else {
            return nil
        }
        let windowID = CGWindowID(window.windowNumber)
        if windowID != kCGNullWindowID,
           let cgImage = Self.captureWindowImageViaCGWindowList(windowID: windowID) {
            let rep = NSBitmapImageRep(cgImage: cgImage)
            if let png = rep.representation(using: .png, properties: [:]) {
                return png
            }
        }
        guard let frameView = window.contentView else { return nil }
        let bounds = frameView.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }
        frameView.cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    private static func captureWindowImageViaCGWindowList(windowID: CGWindowID) -> CGImage? {
        typealias CGWindowListCreateImageFn = @convention(c) (
            CGRect,
            CGWindowListOption,
            CGWindowID,
            CGWindowImageOption
        ) -> Unmanaged<CGImage>?
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else {
            return nil
        }
        let fn = unsafeBitCast(sym, to: CGWindowListCreateImageFn.self)
        return fn(.null, .optionIncludingWindow, windowID, [.boundsIgnoreFraming, .bestResolution])?.takeRetainedValue()
    }
}

extension HostModel: PhoneTwinTransport {
    func sendTwinJSON(phoneKey: String, payload: [String: Any]) -> Bool {
        let sendBlock: () -> Bool = {
            guard let tenant = self.tenants[phoneKey],
                  tenant.phone?.relay != PhoneLink.emulatorRelay,
                  tenant.online else {
                return false
            }
            tenant.sendPhoneJSON(payload)
            return true
        }
        if Thread.isMainThread {
            return sendBlock()
        }
        return DispatchQueue.main.sync(execute: sendBlock)
    }
}
