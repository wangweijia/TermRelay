import AppKit
import Foundation

enum ClientAuthorizationState: Equatable {
    case notRequired
    case unauthorized
    case requesting
    case awaitingApproval(userCode: String)
    case authorized
    case failed(String)
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var connectionState: ConnectionState = .offline
    @Published private(set) var sessions: [ManagedSession] = [] {
        didSet {
            refreshOpenGitProjects()
            if peerHostingEnabled { syncPeerEnrollment() }
        }
    }
    @Published private(set) var terminalSessions: [UUID: LocalTerminalSession] = [:]
    @Published private(set) var structuredSessions: [UUID: LocalStructuredAgentSession] = [:]
    @Published private(set) var pendingApprovals = PendingApprovalInbox()
    @Published private(set) var projectHistory: [RelayHistorySession] = []
    @Published private(set) var copilotHistory: [CopilotHistorySession] = []
    @Published private(set) var quickActions: [QuickAction] = []
    @Published private(set) var quickRuns: [UUID: QuickActionRun] = [:]
    @Published private(set) var workingDirectory: URL {
        didSet {
            hasSelectedWorkingDirectory = true
            refreshOpenGitProjects()
            if peerHostingEnabled { syncPeerEnrollment() }
        }
    }
    @Published private(set) var errorMessage: String?
    @Published private(set) var dshAPIKeyConfigured = false
    @Published private(set) var clientAuthorizationState: ClientAuthorizationState = .notRequired
    @Published var selectedTool: BuiltInTool = .shell
    @Published var copilotReasoningEffort: CopilotReasoningEffort = .automatic
    @Published var acpSendShortcut: ACPSendShortcut {
        didSet { defaults.set(acpSendShortcut.rawValue, forKey: Keys.acpSendShortcut) }
    }
    @Published var sessionName = ""
    @Published private(set) var remoteWorkspaceIDs: Set<String> = []
    private var hasSelectedWorkingDirectory = false
    private var openGitDirectories: Set<URL> = []
    private var openGitProjects: [String: (root: URL, directories: Set<URL>)] = [:]
    private var openGitSessionDirectories: [String: URL] = [:]
    private var openGitSessionProjects: [String: (root: URL, directory: URL)] = [:]
    private var gitCatalogRevision = 0
    private var refreshingGitCatalog = false
    let workspaceGit = WorkspaceGit()
    private var queryingToolUsage = false
    @Published var aiServiceEnabled: Bool {
        didSet {
            defaults.set(aiServiceEnabled,forKey:"aiServiceEnabled")
            Task { await publishAICapabilities() }
        }
    }
    @Published var aiWorkingDirectory: String {
        didSet {
            defaults.set(aiWorkingDirectory,forKey:"aiWorkingDirectory")
            Task { await publishAICapabilities() }
        }
    }
    private lazy var aiRuntime = AIRuntimeManager(
        factory: { [weak self] configuration, root, directory in
            guard let self else { throw AgentError.providerUnavailable("Mac App 已关闭") }
            return try await self.aiLaunch(configuration:configuration,root:root,directory:directory)
        },
        announce: { [weak self] create,directory,adapter in await self?.announceAI(create,directory:directory,adapter:adapter) },
        eventHandler: { [weak self] event in await self?.observeAI(event) },
        updateHandler: { [weak self] update in await self?.publishAIUpdate(update) }
    )
    @Published var proxyConfigurations: [String: ToolProxyConfiguration] {
        didSet { persistProxyConfigurations() }
    }
    @Published var toolExecutablePaths: [String: String] {
        didSet {
            defaults.set(toolExecutablePaths, forKey: Keys.toolExecutablePaths)
            Task { await publishAICapabilities(); await publishRemoteWorkspaces() }
        }
    }
    @Published var serverURL: String {
        didSet {
            defaults.set(serverURL, forKey: Keys.serverURL)
            pairingTask?.cancel()
            refreshClientAuthorizationState()
            updatePeerGrants([])
            peerRegistered = false
            publishedPeerEnrollment = nil
            peerError = nil
        }
    }

    let deviceID: UUID
    let previewSharing: PreviewSharingController
    private let defaults: UserDefaults
    private let credentialStore: any CredentialStoring
    private let pairingClient: ClientPairingClient
    private let startupTiming: StartupTiming
    private var recordedFirstConnection = false
    private var remoteClient: RemoteClient?
    private var requestedServerURL: String?
    @Published private(set) var peerGrants: [PeerGrant] = []
    @Published private(set) var peerRegistered = false
    @Published private(set) var peerError: String?
    @Published var peerHostingEnabled = false {
        didSet {
            defaults.set(peerHostingEnabled, forKey: "peerHostingEnabled")
            updatePeerGrants(peerGrants)
            syncPeerEnrollment()
        }
    }
    private var publishedPeerEnrollment: PeerEnrollment?
    private var peerEnrollmentTask: Task<Void, Never>?
    private var peerEnrollmentRequested = false
    private let peerConnection = MacPeerConnection()
    private var peerControllers: [UUID: MacPeerConnection] = [:]
    private var remoteSessionWorkspaces: [UUID: (id: String, directory: URL)] = [:]
    private var pendingAutoApproveSync: [UUID: Int] = [:]
    private var connectionStarted = false
    private var pairingTask: Task<Void, Never>?
    private let quickActionStore: QuickActionStore
    private var quickActionLoadError: String?
    private var quickRunPublishTasks: [UUID: Task<Void, Never>] = [:]
    private var remoteQuickRunIDs = Set<UUID>()
    private lazy var quickActionRunner = QuickActionRunner { [weak self] run in
        self?.quickRuns[run.id] = run
        self?.publishQuickActionRun(run)
    }

    init(
        defaults: UserDefaults = DeviceIdentity.preferences,
        credentialStore: any CredentialStoring = KeychainCredentialStore(),
        pairingClient: ClientPairingClient = ClientPairingClient(),
        quickActionStore: QuickActionStore = QuickActionStore(),
        previewSharing: PreviewSharingController? = nil,
        startupTiming: StartupTiming = .disabled
    ) {
        self.startupTiming = startupTiming
        self.previewSharing = previewSharing ?? PreviewSharingController()
        self.defaults = defaults
        self.credentialStore = credentialStore
        self.pairingClient = pairingClient
        self.quickActionStore = quickActionStore
        Self.restoreWorkspacePreferences(from: defaults)
        remoteWorkspaceIDs = Set(defaults.stringArray(forKey: Keys.remoteWorkspaceIDs) ?? [])
        peerHostingEnabled = defaults.bool(forKey: "peerHostingEnabled")
        aiServiceEnabled = defaults.bool(forKey:"aiServiceEnabled")
        aiWorkingDirectory = defaults.string(forKey:"aiWorkingDirectory") ?? ""
        do {
            quickActions = try startupTiming.measure("quickActions.load") { try quickActionStore.load() }
        } catch {
            quickActionLoadError = "无法读取快捷任务：\(error.localizedDescription)"
            errorMessage = quickActionLoadError
        }
        proxyConfigurations = Self.loadProxyConfigurations(from: defaults)
        toolExecutablePaths = defaults.dictionary(forKey: Keys.toolExecutablePaths) as? [String: String] ?? [:]
        acpSendShortcut = defaults.string(forKey: Keys.acpSendShortcut)
            .flatMap(ACPSendShortcut.init(rawValue:)) ?? .commandEnter
        workingDirectory = FileManager.default.homeDirectoryForCurrentUser
        let storedServerURL = defaults.string(forKey: Keys.serverURL)
        if let storedServerURL, !Keys.legacyServerURLs.contains(storedServerURL) {
            serverURL = storedServerURL
        } else {
            let developmentServerURL = "ws://localhost:3007/ws/client"
            serverURL = developmentServerURL
            defaults.set(developmentServerURL, forKey: Keys.serverURL)
        }
        deviceID = startupTiming.measure("deviceIdentity.load") { DeviceIdentity.load(defaults: defaults) }
        dshAPIKeyConfigured = ((try? startupTiming.measure("keychain.dsh") {
            try credentialStore.read(account: Keys.dshAPIKeyAccount)
        }) ?? nil)?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        startupTiming.measure("keychain.clientAuthorization") { refreshClientAuthorizationState() }
        remoteClient = RemoteClient(
            deviceID: deviceID,
            stateHandler: { [weak self] state, message in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.connectionState = state
                    if let message { self.errorMessage = message }
                    else if state == .connected { self.errorMessage = nil }
                    if state == .connected {
                        if !self.recordedFirstConnection {
                            self.recordedFirstConnection = true
                            self.startupTiming.mark("server.firstConnected")
                        }
                        Task { await self.aiRuntime.connected(); await self.publishAICapabilities() }
                        self.refreshOpenGitProjects(force: true)
                        self.syncRemoteState()
                        self.syncPeerEnrollment()
                        self.publishQuickActions()
                        Task { await self.refreshCopilotHistory() }
                    } else if state == .offline || state == .connecting || state == .degraded {
                        self.peerRegistered = false
                        self.publishedPeerEnrollment = nil
                        self.updatePeerGrants([])
                        guard state != .degraded else { return }
                        Task {
                            let externalIDs = self.sessions.filter({$0.projectID != nil}).map(\.id)
                            await self.aiRuntime.disconnected()
                            for id in externalIDs { self.closeLocalTerminal(id:id) }
                        }
                    }
                }
            },
            commandHandler: { [weak self] command in
                await self?.handleRemoteCommand(command)
                    ?? .rejected("app_unavailable", "Mac App is shutting down.")
            },
            diagnosticHandler: { [weak self] message in
                Task { @MainActor [weak self] in self?.errorMessage = message }
            },
            autoApproveStateHandler: { [weak self] sessionID, policy in
                Task { @MainActor [weak self] in
                    guard let self, let session = self.structuredSessions[sessionID] else { return }
                    if let pending = self.pendingAutoApproveSync[sessionID] {
                        guard pending == policy else { return }
                        self.pendingAutoApproveSync[sessionID] = nil
                    }
                    session.setAutoApprovePolicy(policy)
                }
            },
            authorizationInvalidatedHandler: { [weak self] in
                Task { @MainActor [weak self] in self?.removeInvalidCredential() }
            },
            quickActionHandler: { [weak self] command in
                await self?.handleQuickActionCommand(command)
            },
            quickActionInputHandler: { [weak self] request in
                await self?.handleQuickActionInput(request) ?? .rejected("Mac App 不可用")
            },
            filePreviewWorkspaceHandler: { [weak self] sessionID, workspaceID in
                await self?.filePreviewWorkspace(sessionID: sessionID, workspaceID: workspaceID)
            },
            attachmentWorkspaceHandler: { [weak self] sessionID, workspaceID in
                await self?.attachmentWorkspace(sessionID: sessionID, workspaceID: workspaceID)
            },
            workspaceGitHandler: { [weak self] request in
                await self?.handleWorkspaceGit(request) ?? .failure(.forbidden)
            },
            toolUsageHandler: { [weak self] id, provider in
                await self?.handleRemoteToolUsage(id, provider: provider)
                    ?? .init(requestId: id, provider: provider, outcome: .unavailable)
            },
            aiHandler: { [weak self] type,payload in
                guard let self else { return }
                await self.aiRuntime.handle(type:type,payload:payload)
            },
            sessionStartHandler: { [weak self] request in
                await self?.startRemoteSession(request) ?? .rejected("app_unavailable", "Mac App is shutting down.")
            },
            peerAuthorizationHandler: { [weak self] grants in
                Task { @MainActor [weak self] in
                    guard let self, self.peerRegistered else { return }
                    self.updatePeerGrants(grants)
                }
            },
            peerSignalHandler: { [weak self] signal in
                Task { @MainActor [weak self] in await self?.acceptPeerConnection(signal) }
            },
            peerSignalRejected: { [weak self] id in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for controller in peerControllers.values { await controller.rejectNegotiation(id) }
                    await peerConnection.rejectNegotiation(id)
                }
            },
            startupTiming: startupTiming
        )
    }

    private func aiLaunch(configuration: AIExecutionConfiguration, root: URL, directory: URL) throws -> AILaunchContext {
        guard serverURL.hasSuffix("/ws/client"), let tool = BuiltInTool(rawValue:configuration.provider),
              let executable = configuredExecutableURL(for:tool) ?? ExecutableLocator.find(named:configuration.provider) else {
            throw AgentError.providerUnavailable("AI Provider 不可用或不是局域网连接")
        }
        var environment = TerminalEnvironment.make(proxy:proxyConfiguration(for:tool),executableURL:executable)
        if configuration.provider == "dsh" {
            guard let key = try credentialStore.read(account:Keys.dshAPIKeyAccount), !key.isEmpty, configuration.directory == nil else {
                throw AgentError.unsupportedCapability("DSH key/workspace")
            }
            environment["DEEPSEEK_API_KEY"] = key
            let adapter = DSHStructuredAdapter(configuredExecutableURL:executable,transportFactory:{ executable,directory,env in
                DSHACPProcess(executableURL:executable,directory:directory,environment:env,
                    aiSandbox:AIRuntimeSandbox(stateDirectory:URL(fileURLWithPath:env["DSH_HOME"]!)))
            })
            return AILaunchContext(adapter:adapter,environment:environment)
        }
        let sandbox: AIRuntimeSandbox?
        let binary: URL
        if configuration.directory == nil {
            guard let native = AIRuntimeSandbox.nativeCodex(executable) else { throw AgentError.unsupportedCapability("Codex native executable") }
            binary = native
            let state = root.appendingPathComponent("provider-state",isDirectory:true)
            try FileManager.default.createDirectory(at:state,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            let original = environment["CODEX_HOME"].map {URL(fileURLWithPath:$0)} ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
            let auth = original.appendingPathComponent("auth.json")
            if FileManager.default.fileExists(atPath:auth.path) { try FileManager.default.copyItem(at:auth,to:state.appendingPathComponent("auth.json")) }
            // Do not inherit MCP/plugin/tool configuration into facts-only execution.
            environment["CODEX_HOME"] = state.path
            environment["TMPDIR"] = state.path
            sandbox = AIRuntimeSandbox(stateDirectory:state)
        } else { binary = executable; sandbox = nil }
        return AILaunchContext(adapter:CodexStructuredAdapter(configuredExecutableURL:binary,aiSandbox:sandbox),environment:environment)
    }

    private func publishAICapabilities() async {
        guard serverURL.hasSuffix("/ws/client"), let remoteClient else { return }
        do {
            let configurations: [AIExecutionConfiguration] = aiServiceEnabled ? [
                AIExecutionConfiguration(provider:"codex",capacity:4,directory:aiWorkingDirectory.isEmpty ? nil:aiWorkingDirectory),
                AIExecutionConfiguration(provider:"dsh",capacity:4,directory:nil),
            ] : []
            try await aiRuntime.configure(configurations)
            var available = Set<String>()
            if let codex = configuredExecutableURL(for:.codex) ?? ExecutableLocator.find(named:"codex"), AIRuntimeSandbox.nativeCodex(codex) != nil { available.insert("codex") }
            if dshAPIKeyConfigured, (configuredExecutableURL(for:.dsh) ?? ExecutableLocator.find(named:"dsh")) != nil { available.insert("dsh") }
            await remoteClient.publishAI(type:"ai.capabilities",payload:await aiRuntime.capabilities(availableProviders:available))
        } catch {
            errorMessage = "AI 服务：\(error.localizedDescription)"
            await remoteClient.publishAI(type:"ai.capabilities",payload:AiCapabilities(providers:[]))
        }
    }

    func chooseAIWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        panel.message = "选择允许外部 Codex 会话操作的工作目录。目录只保存在这台 Mac。"
        if panel.runModal() == .OK, let url = panel.url { aiWorkingDirectory = url.resolvingSymlinksInPath().path }
    }

    private func announceAI(_ create: AiCreate, directory: URL, adapter: any StructuredAgentAdapter) async {
        guard let id = UUID(uuidString:create.id), let remoteClient else { return }
        let manager = aiRuntime
        let session = LocalStructuredAgentSession(id:id,directory:directory,adapter:adapter,eventHandler:{_ in},
            approvalHandler:{ [weak self] event in self?.recordApprovalEvent(event) },
            stateHandler:{ [weak self] id,state in self?.handleStructuredSessionState(id:id,state:state) },
            externalActionHandler:{ action in await manager.action(sessionID:id,action:action) })
        structuredSessions[id] = session
        sessions.append(ManagedSession(id:id,directory:directory,toolID:create.provider,displayName:create.displayName,runtimeMode:.acp,projectID:create.projectId))
        let workspace = workspaceID(for:directory)
        await publishWorkspace(directory)
        await remoteClient.publishSession(id:id,workspaceId:workspace,toolKey:create.provider,displayName:create.displayName,runtimeMode:.acp,startedAt:session.startedAt,projectID:create.projectId)
    }
    private func observeAI(_ event: ToolEvent) async {
        structuredSessions[event.sessionID]?.observeExternal(event)
        await remoteClient?.publishToolEvent(event)
    }
    private func publishAIUpdate(_ update: AiUpdate) async {
        await remoteClient?.publishAI(type:"ai.update",payload:update)
        guard let id = UUID(uuidString:update.id) else { return }
        if update.status == "closed" {
            pendingApprovals.clear(sessionID:id)
            await structuredSessions[id]?.stop()
            structuredSessions[id] = nil
            sessions.removeAll(where:{$0.id == id})
            await remoteClient?.publishSessionEnded(id:id,status:.finished,finishedAt:RelayDate.now())
        }
    }
    func connectToServer() {
        guard !connectionStarted else { return }
        connectionStarted = true
        startupTiming.mark("server.initialConnect")
        reconnectToServer(startupTiming: startupTiming)
    }

    func reconnectToServer() {
        reconnectToServer(startupTiming: .disabled)
    }

    private func reconnectToServer(startupTiming: StartupTiming) {
        connectionStarted = true
        guard let remoteClient else { return }
        let url = serverURL
        let credential: String?
        do {
            credential = try startupTiming.measure("keychain.connectCredential") { try clientCredential(for: url) }
        } catch {
            connectionState = .offline
            errorMessage = error.localizedDescription
            return
        }
        if isPublicClientURL(url), credential == nil {
            connectionState = .offline
            errorMessage = "此入口需要通过安全连接完成设备授权。"
            Task { await remoteClient.disconnect() }
            return
        }
        requestedServerURL = url
        connectionState = .connecting
        Task { await remoteClient.connect(to: url, credential: credential) }
    }

    func useDefaultPublicServer() {
        serverURL = "wss://termrelay.example.com/ws/client-public"
    }

    var usesLANPeer: Bool {
        URL(string: serverURL).map(RemoteClient.supportsLANPeer) == true
    }

    var canRegisterPeerDevice: Bool {
        requestedServerURL == serverURL && connectionState == .connected
            && (usesLANPeer || clientAuthorizationState == .authorized)
    }

    private func peerEnrollmentAccount(for value: String) -> String? {
        if let url = URL(string: value), RemoteClient.supportsLANPeer(url), let host = url.host {
            return "termrelay.peer.lan." + host.lowercased() + ":" + String(url.port ?? 80)
        }
        return clientCredentialAccount(for: value)
    }

    private func loadPeerIdentity(account: String, lan: Bool) throws -> PeerIdentity {
        let keyAccount = lan ? "termrelay.peer.lan." + deviceID.uuidString.lowercased() : account
        return try PeerIdentity.load(account: keyAccount, store: credentialStore)
    }

    var peerEnrollmentWorkspaces: [PeerWorkspace] {
        peerWorkspaceDirectories.map { id, directory in
            let name = directory == workingDirectory && !hasSelectedWorkingDirectory ? "当前工作区" : directory.lastPathComponent
            return PeerWorkspace(id: id, name: name.isEmpty || name == "/" ? "工作区" : String(name.unicodeScalars.prefix(128)))
        }.sorted { $0.id < $1.id }
    }

    private var peerWorkspaceDirectories: [String: URL] {
        guard peerHostingEnabled else { return [:] }
        var directories = [workspaceID(for: workingDirectory): workingDirectory]
        for session in sessions where session.projectID == nil {
            let workspace = remoteSessionWorkspaces[session.id]
            directories[workspace?.id ?? workspaceID(for: session.directory)] = workspace?.directory ?? session.directory
        }
        return directories
    }

    private var peerWorkspaceIDs: Set<String> {
        Set(peerWorkspaceDirectories.keys)
    }

    var outgoingPeerGrants: [PeerGrant] {
        peerGrants.filter { $0.controller.id == deviceID.uuidString.lowercased() }
    }

    private func updatePeerGrants(_ grants: [PeerGrant]) {
        peerGrants = grants
        let device = deviceID.uuidString.lowercased()
        let allowed = peerWorkspaceIDs
        let hosting = Set(grants.filter { $0.host.id == device && allowed.contains($0.workspaceId) }.map(\.id))
        let controlling = Set(outgoingPeerGrants.map(\.id))
        Task { await peerConnection.retainAuthorizedGrants(hosting) }
        for controller in peerControllers.values {
            Task { await controller.retainAuthorizedGrants(controlling) }
        }
    }

    func connectPeerWorkspace(_ grantID: String, controllerID: UUID, controller: MacPeerConnection,
                              event: @escaping MacPeerConnection.ControllerHandler) async -> Bool {
        guard canRegisterPeerDevice, peerRegistered, let remoteClient,
              let grant = outgoingPeerGrants.first(where: { $0.id == grantID }),
              let account = peerEnrollmentAccount(for: serverURL),
              let identity = try? loadPeerIdentity(account: account, lan: usesLANPeer) else { return false }
        peerControllers[controllerID] = controller
        return await controller.connect(grant: grant, identity: identity, send: { signal in
            await remoteClient.publishPeerSignal(signal)
        }, event: event)
    }

    func disconnectPeerWorkspace(controllerID: UUID) async {
        await peerControllers.removeValue(forKey: controllerID)?.disconnect()
    }

    private func acceptPeerConnection(_ signal: PeerSignal) async {
        if signal.kind == .answer {
            guard canRegisterPeerDevice, peerRegistered else { return }
            for controller in peerControllers.values { await controller.acceptAnswer(signal) }
            return
        }
        let device = deviceID.uuidString.lowercased()
        guard peerHostingEnabled, canRegisterPeerDevice, peerRegistered, let remoteClient,
              let account = peerEnrollmentAccount(for: serverURL),
              let grant = peerGrants.first(where: {
                  $0.id == signal.grantId && $0.host.id == device && peerWorkspaceIDs.contains($0.workspaceId)
              }), let identity = try? loadPeerIdentity(account: account, lan: usesLANPeer) else { return }
        let engine = PeerCopilotHost(executable: configuredExecutableURL(for: .copilot) ?? ExecutableLocator.find(named: "copilot"),
                                     proxy: proxyConfiguration(for: .copilot))
        await peerConnection.accept(signal, identity: identity, grant: grant, copilot: engine, send: { signal in
            await remoteClient.publishPeerSignal(signal)
        }, read: { [weak self] request in
            await self?.readPeerWorkspace(grantID: grant.id, request: request)
                ?? PeerReadResponse(type: "peer.read.result", requestId: request.requestId, error: "远端 Mac 已退出")
        }, execute: { [weak self] request in
            await self?.executePeerCommand(grantID: grant.id, request: request)
                ?? .rejected("peer_session_unavailable", "远端 Mac 已退出")
        }, terminalInput: { [weak self] input in
            await self?.handlePeerTerminalInput(grantID: grant.id, input: input)
        })
    }

    private func activePeerWorkspace(grantID: String) -> String? {
        guard peerHostingEnabled, canRegisterPeerDevice, peerRegistered,
              let grant = peerGrants.first(where: { $0.id == grantID && $0.host.id == deviceID.uuidString.lowercased() }),
              peerWorkspaceIDs.contains(grant.workspaceId) else { return nil }
        return grant.workspaceId
    }

    private func handlePeerTerminalInput(grantID: String, input: PeerTerminalInput) {
        guard let workspace = activePeerWorkspace(grantID: grantID),
              let terminal = terminalSessions[input.sessionId],
              peerSessions(workspaceID: workspace).contains(where: { $0.id == input.sessionId }) else { return }
        if let bytes = input.bytes, bytes.count <= 24 * 1_024 {
            terminal.sendRemoteInput(bytes)
        }
        if let columns = input.columns, let rows = input.rows, (2...400).contains(columns), (2...240).contains(rows) {
            terminal.resize(columns: columns, rows: rows)
        }
    }

    private func verifiedPeerWorkspace(grantID: String) async -> String? {
        let server = serverURL
        guard peerHostingEnabled, canRegisterPeerDevice, peerRegistered, let remoteClient,
              let current = try? await remoteClient.refreshPeerGrants(),
              server == serverURL, peerHostingEnabled, canRegisterPeerDevice, peerRegistered else { return nil }
        updatePeerGrants(current)
        guard let grant = current.first(where: { $0.id == grantID && $0.host.id == deviceID.uuidString.lowercased() }),
              peerWorkspaceIDs.contains(grant.workspaceId) else { return nil }
        return grant.workspaceId
    }

    private func peerSessions(workspaceID: String) -> [ManagedSession] {
        let ids = defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String] ?? [:]
        return sessions.filter { session in
            session.projectID == nil
                && (remoteSessionWorkspaces[session.id]?.id ?? ids[session.directory.path]) == workspaceID
                && (terminalSessions[session.id] != nil || structuredSessions[session.id]?.isExternal == false)
        }
    }

    private func readPeerWorkspace(grantID: String, request: PeerReadRequest) async -> PeerReadResponse {
        var response = PeerReadResponse(type: "peer.read.result", requestId: request.requestId)
        if request.type == "terminal.read" {
            guard let workspace = activePeerWorkspace(grantID: grantID), let id = request.sessionId,
                  let terminal = terminalSessions[id], peerSessions(workspaceID: workspace).contains(where: { $0.id == id }) else {
                response.error = "远端终端已关闭或不在当前工作区内"
                return response
            }
            response.terminal = terminal.peerOutputPage(after: request.terminalOffset)
            return response
        }
        if request.type == "session.attachment", let id = request.sessionId, let transfer = request.attachment {
            guard let workspace = activePeerWorkspace(grantID: grantID),
                  transfer.workspaceId == workspace, let structured = structuredSessions[id],
                  peerSessions(workspaceID: workspace).contains(where: { $0.id == id }),
                  ["upload", "delete", "thumbnail"].contains(transfer.operation) else {
                response.error = "附件不属于当前远端会话。"
                return response
            }
            do {
                if transfer.operation == "thumbnail" {
                    let thumbnail = await AttachmentStore.shared.thumbnail(sessionID: id, id: transfer.attachmentId)
                    response.attachmentResult = AttachmentTransferResult(requestId: request.requestId, status: thumbnail.available ? "ok" : "error",
                                                                           data: thumbnail.data?.base64EncodedString())
                } else {
                    try await AttachmentStore.shared.bind(sessionID: id, workspace: structured.directory)
                    response.attachmentResult = await AttachmentStore.shared.transfer(sessionID: id, request: transfer)
                }
            } catch {
                response.error = error.localizedDescription
            }
            return response
        }
        guard let workspace = await verifiedPeerWorkspace(grantID: grantID) else {
            response.error = "工作区直连当前不可用"
            return response
        }
        let available = peerSessions(workspaceID: workspace)
        if request.type == "session.file.preview", let path = request.filePath {
            guard let session = available.first(where: { $0.id == request.sessionId }),
                  let root = peerWorkspaceDirectories[workspace] else {
                response.filePreview = FilePreviewResult(requestId: request.requestId, status: .forbidden)
                return response
            }
            let directory = session.directory
            let result = await Task.detached(priority: .userInitiated) {
                FilePreviewReader.readPeer(requestId: request.requestId, path: path, directory: directory, workspace: root)
            }.value
            if activePeerWorkspace(grantID: grantID) == workspace,
               peerSessions(workspaceID: workspace).contains(where: { $0.id == session.id }) {
                response.filePreview = result
            } else {
                response.filePreview = FilePreviewResult(requestId: request.requestId, status: .forbidden)
            }
        } else if request.type == "workspace.directories", let directory = peerWorkspaceDirectories[workspace] {
            do {
                response.subdirectories = try await Task.detached(priority: .userInitiated) {
                    try Self.peerSubdirectories(in: directory, at: request.subdirectory)
                }.value
            } catch { response.error = error.localizedDescription }
        } else if request.type == "workspace.shortcuts", let shortcut = request.shortcut,
           let directory = peerWorkspaceDirectories[workspace] {
            do { response.shortcuts = try handlePeerShortcut(shortcut, in: directory, requestID: request.requestId) }
            catch { response.error = error.localizedDescription }
        } else if request.type == "sessions.list" {
            response.workspaceFeatures = PeerWorkspaceFeatures(launchTools: peerLaunchOptions.map(\.toolKey), filePreview: true,
                                                               projectCopilot: true)
            response.sessions = available.filter { request.supportsTerminal == true || $0.runtimeMode == .acp }.map {
                PeerSessionSummary(id: $0.id, name: String($0.displayName.prefix(256)), toolKey: $0.toolID,
                                   state: structuredSessions[$0.id]?.state.rawValue ?? terminalSessions[$0.id]?.state.rawValue,
                                   runtimeMode: $0.runtimeMode)
            }
        } else if request.type == "workspace.git", let operation = request.git {
            let directory = if let id = request.sessionId {
                available.first { $0.id == id }?.directory
            } else {
                peerWorkspaceDirectories[workspace]
            }
            guard let directory else {
                response.error = WorkspaceGitError.forbidden.localizedDescription
                return response
            }
            do {
                response.gitOutput = try await workspaceGit.run(operation.action, in: directory, expectedRoot: operation.expectedRoot)
            } catch {
                response.error = (error as? WorkspaceGitError ?? .failed).localizedDescription
            }
        } else if let id = request.sessionId, available.contains(where: { $0.id == id }),
                  let structured = structuredSessions[id] {
            response.conversation = PeerConversation(sessionId: id, ready: structured.canStartDirectTurn,
                                                     activeTurnId: structured.activeTurnID,
                                                     timeline: structured.timeline, options: structured.configurationOptions,
                                                     includesTimeline: request.supportsTimeline == true,
                                                     beforeItemID: request.beforeItemID)
            response.conversation?.state = structured.state.rawValue
            response.conversation?.supportsSteering = structured.replyTurnID != nil
            response.conversation?.autoApprovalPolicy = structured.autoApprovePolicy
            func excerpt(_ item: SessionTodo.Item) -> SessionTodo.Item {
                .init(id: item.id, text: item.text.count > 500 ? String(item.text.prefix(500)) + "…" : item.text)
            }
            response.conversation?.todo = SessionTodo(revision: structured.todo.revision,
                                                       pending: structured.todo.pending.map(excerpt),
                                                       running: structured.todo.running.map(excerpt))
        } else {
            response.error = "该会话已关闭或不在当前工作区内"
        }
        return response
    }

    nonisolated private static func peerSubdirectories(in workspace: URL, at relative: String?) throws -> [String] {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let prefix = root.path == "/" ? root.path : root.path + "/"
        let directory: URL
        if let relative {
            guard RemoteSessionStart.isValidSubdirectory(relative) else { throw WorkspaceGitError.forbidden }
            directory = root.appendingPathComponent(relative, isDirectory: true).resolvingSymlinksInPath()
            guard directory.path.hasPrefix(prefix) else { throw WorkspaceGitError.forbidden }
        } else {
            directory = root
        }
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                                  options: [.skipsHiddenFiles])
        let names = entries.lazy.filter { entry in
            guard let info = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return info.isDirectory == true && info.isSymbolicLink != true
                && RemoteSessionStart.isValidFolderName(entry.lastPathComponent)
        }
        .map(\.lastPathComponent)
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return Array(names.prefix(250))
    }

    private func handlePeerShortcut(_ request: PeerShortcutRequest, in directory: URL,
                                    requestID: UUID) throws -> [PeerShortcutSummary] {
        let root = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = root == "/" ? root : root + "/"
        let actions = quickActions.filter { action in
            let path = action.directory.resolvingSymlinksInPath().standardizedFileURL.path
            return path == root || path.hasPrefix(prefix)
        }
        if request.action != .list {
            guard let shortcut = actions.first(where: { $0.id == request.shortcutID }) else {
                throw QuickActionError.invalid("该快捷任务不在当前工作区内。")
            }
            switch request.action {
            case .run:
                guard shortcut.revision == request.revision else { throw QuickActionError.invalid("快捷任务已修改，请刷新后重试。") }
                if quickRuns[requestID] == nil { try quickActionRunner.start(shortcut, runID: requestID) }
            case .stop, .answer:
                guard let runID = request.runID, quickRuns[runID]?.shortcutID == shortcut.id else {
                    throw QuickActionError.invalid("该快捷任务运行已不可用。")
                }
                if request.action == .stop { cancelQuickAction(runID: runID) }
                else {
                    guard let answer = request.answer.flatMap(QuickActionAnswer.init(rawValue:)) else {
                        throw QuickActionError.invalid("只支持 y、n、yes 或 no。")
                    }
                    try quickActionRunner.sendInput(QuickActionInputRequest(runID: runID, commandID: requestID, answer: answer))
                }
            case .list: break
            }
        }
        return actions.map { action in
            var latest = quickRuns.values.filter { $0.shortcutID == action.id }.max { $0.startedAt < $1.startedAt }
            if var run = latest {
                run.output = request.shortcutID == action.id ? String(run.output.suffix(3_500)) : ""
                latest = run
            }
            return PeerShortcutSummary(id: action.id, revision: action.revision, name: action.name,
                                       description: action.description, requiresConfirmation: action.requiresConfirmation, latestRun: latest)
        }
    }

    private func executePeerCommand(grantID: String, request: PeerCommandRequest) async -> RemoteCommandResult {
        let sessionID = request.sessionId
        let commandID = request.commandId
        guard let workspace = await verifiedPeerWorkspace(grantID: grantID) else {
            return .rejected("peer_session_unavailable", "该会话已关闭或不在当前工作区内")
        }
        let invalid = RemoteCommandResult.rejected("peer_invalid_command", "该操作已失效或当前不可用")
        if request.type == "session.create" {
            guard let launch = request.launch, let root = peerWorkspaceDirectories[workspace],
                  launch.displayName?.count ?? 0 <= 128 else { return invalid }
            let start = RemoteSessionStart(commandID: commandID, sessionID: sessionID, workspaceID: workspace,
                                           toolKey: launch.toolKey, runtimeMode: launch.toolKey == BuiltInTool.shell.rawValue ? "pty" : "acp",
                                           displayName: launch.displayName,
                                           rows: 24, columns: 80, subdirectory: launch.subdirectory, newFolder: launch.newFolder)
            return await startSession(start, root: root, options: peerLaunchOptions)
        }
        guard peerSessions(workspaceID: workspace).contains(where: { $0.id == sessionID }) else {
            return .rejected("peer_session_unavailable", "该会话已关闭或不在当前工作区内")
        }
        if request.type == "session.stop" {
            stopLocalTerminal(id: sessionID)
            return .completed
        }
        if request.type == "session.close" {
            closeLocalTerminal(id: sessionID)
            return .completed
        }
        if request.type == "terminal.probe", let terminal = terminalSessions[sessionID], terminal.tool == .shell {
            terminal.runVisualProbe()
            return .completed
        }
        guard let session = structuredSessions[sessionID] else { return invalid }
        switch request.type {
        case "approval.policy":
            guard let policy = request.value.flatMap(Int.init), (0...AutoApprovalPolicy.all).contains(policy) else { return invalid }
            setAutoApprove(sessionID: sessionID, policy: policy)
            return .completed
        case "userInput.resolve":
            guard let requestID = request.userInputID, let turnID = request.turnId, let answers = request.answers else { return invalid }
            return await session.resolveUserInput(requestID: requestID, turnID: turnID, answers: answers)
        case "todo.add":
            guard let text = request.text, text.utf8.count <= PeerCommandRequest.promptByteLimit else { return invalid }
            return session.updateTodo(.add(text), commandID: commandID)
        case "todo.remove":
            guard let itemID = request.value.flatMap(UUID.init(uuidString:)) else { return invalid }
            return session.updateTodo(.remove(itemID), commandID: commandID)
        case "turn.start":
            let attachments = request.attachmentIDs ?? []
            guard let text = request.text, (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty),
                  attachments.count <= 8,
                  text.utf8.count <= PeerCommandRequest.promptByteLimit else { return invalid }
            return await handleRemoteCommand(.startTurn(commandId: commandID, sessionId: sessionID, text: text, attachments: attachments))
        case "turn.steer":
            guard let turnID = request.turnId, !turnID.isEmpty, let text = request.text,
                  request.attachmentIDs == nil, request.promptFits,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return invalid }
            return await session.replyToTurn(text, turnID: turnID)
        case "turn.interrupt":
            guard let turnID = request.turnId, !turnID.isEmpty else { return invalid }
            return await session.interrupt(expectedTurnID: turnID)
        case "config.set":
            guard let option = request.optionId, let value = request.value,
                  session.configurationOptions.contains(where: { $0.id == option && $0.choices.contains { $0.value == value } })
            else { return invalid }
            return await handleRemoteCommand(.setConfiguration(commandId: commandID, sessionId: sessionID, id: option, value: value))
        case "approval.resolve":
            guard let approvalID = request.approvalId, let turnID = request.turnId,
                  let decision = request.decision.flatMap(ApprovalDecision.init(rawValue:)),
                  decision == .allowOnce || decision == .deny else { return invalid }
            return await handleRemoteCommand(.resolveApproval(commandId: commandID, sessionId: sessionID,
                                                              approvalId: approvalID, turnId: turnID, decision: decision))
        default:
            return invalid
        }
    }

    private func syncPeerEnrollment() {
        guard canRegisterPeerDevice, let remoteClient else { return }
        peerEnrollmentRequested = true
        guard peerEnrollmentTask == nil else { return }
        peerEnrollmentTask = Task { [weak self] in
            guard let self else { return }
            defer { peerEnrollmentTask = nil }
            while peerEnrollmentRequested, canRegisterPeerDevice {
                peerEnrollmentRequested = false
                let server = serverURL
                guard let account = peerEnrollmentAccount(for: server) else { return }
                do {
                    let identity = try loadPeerIdentity(account: account, lan: usesLANPeer)
                    let enrollment = PeerEnrollment(publicKey: identity.publicKey, workspaces: peerEnrollmentWorkspaces,
                                                    hostingEnabled: peerHostingEnabled)
                    guard enrollment != publishedPeerEnrollment else { continue }
                    let grants = try await remoteClient.enrollPeer(enrollment, server: server)
                    if server == serverURL && canRegisterPeerDevice {
                        publishedPeerEnrollment = enrollment
                        peerRegistered = true
                        peerError = nil
                        updatePeerGrants(grants)
                    }
                } catch {
                    if server == serverURL && canRegisterPeerDevice {
                        peerError = error.localizedDescription
                    }
                }
            }
        }
    }

    func authorizeClient() {
        pairingTask?.cancel()
        guard let serverWebSocketURL = URL(string: serverURL),
              let credentialAccount = clientCredentialAccount(for: serverURL) else {
            clientAuthorizationState = .failed("请先将 Server URL 设置为支持设备授权的 wss:// 地址。")
            return
        }
        clientAuthorizationState = .requesting
        pairingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let pairing = try await pairingClient.create(
                    serverWebSocketURL: serverWebSocketURL,
                    deviceID: deviceID,
                    deviceName: Host.current().localizedName ?? "Mac",
                    appVersion: Self.appVersion
                )
                try Task.checkCancellation()
                clientAuthorizationState = .awaitingApproval(userCode: pairing.userCode)
                NSWorkspace.shared.open(pairing.verificationURL)
                let deadline = Date().addingTimeInterval(TimeInterval(pairing.expiresIn))
                while Date() < deadline {
                    try await Task.sleep(for: .seconds(max(1, pairing.pollInterval)))
                    switch try await pairingClient.exchange(
                        serverWebSocketURL: serverWebSocketURL,
                        pairingID: pairing.pairingID,
                        deviceCode: pairing.deviceCode
                    ) {
                    case .pending:
                        continue
                    case .issued(let credential, _):
                        try Task.checkCancellation()
                        try credentialStore.write(credential, account: credentialAccount)
                        var approvalURL = URLComponents(url: pairing.verificationURL, resolvingAgainstBaseURL: false)
                        approvalURL?.path = "/settings"
                        approvalURL?.query = nil
                        approvalURL?.fragment = nil
                        defaults.set(approvalURL?.string, forKey: credentialAccount + ".approval-url")
                        clientAuthorizationState = .authorized
                        pairingTask = nil
                        reconnectToServer()
                        return
                    case .denied:
                        throw ClientAuthorizationError.denied
                    case .expired:
                        throw ClientAuthorizationError.expired
                    case .invalid:
                        throw ClientPairingError.invalidResponse
                    }
                }
                throw ClientAuthorizationError.expired
            } catch is CancellationError {
                return
            } catch {
                clientAuthorizationState = .failed(error.localizedDescription)
                pairingTask = nil
            }
        }
    }

    func cancelClientAuthorization() {
        pairingTask?.cancel()
        pairingTask = nil
        refreshClientAuthorizationState()
    }

    func removeClientCredential() {
        guard let account = clientCredentialAccount(for: serverURL) else { return }
        do {
            try credentialStore.delete(account: account)
            if !isPublicClientURL(serverURL) {
                clientAuthorizationState = .unauthorized
                reconnectToServer()
                return
            }
            clientAuthorizationState = .unauthorized
            connectionState = .offline
            Task { await remoteClient?.disconnect() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    var selectedToolAvailability: ToolAvailability {
        toolAvailability(for: selectedTool)
    }

    func toolAvailability(for tool: BuiltInTool) -> ToolAvailability {
        tool.makeAdapter(executableURL: configuredExecutableURL(for: tool)).detect()
    }
    var suggestedSessionName: String {
        "\(selectedTool.displayName) — \(workingDirectory.lastPathComponent)"
    }

    func readToolUsage(_ provider: ToolUsageProvider) async throws -> [ToolUsageWindow] {
        let tool = provider.tool
        guard let executable = configuredExecutableURL(for: tool) ?? ExecutableLocator.find(named: tool.rawValue),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ToolUsage.Failure.missingCLI(tool.displayName)
        }

        return try await ToolUsage.read(provider, executable: executable,
            environment: TerminalEnvironment.make(proxy: proxyConfiguration(for: tool), executableURL: executable))
    }

    private func handleRemoteToolUsage(_ id: UUID, provider: ToolUsageProvider) async -> RelayToolUsageResult {
        func result(_ outcome: RelayToolUsageResult.Outcome, windows: [ToolUsageWindow]? = nil) -> RelayToolUsageResult {
            .init(requestId: id, provider: provider, outcome: outcome, windows: windows?.map(RelayToolUsageResult.Window.init))
        }
        guard !queryingToolUsage else { return result(.busy) }
        queryingToolUsage = true
        defer { queryingToolUsage = false }
        do {
            let windows = try await readToolUsage(provider)
            return result(.ok, windows: windows)
        } catch ToolUsage.Failure.missingCLI {
            return result(.missing_cli)
        } catch {
            return result(.unavailable)
        }
    }

    func proxyConfiguration(for tool: BuiltInTool) -> ToolProxyConfiguration {
        proxyConfigurations[tool.rawValue] ?? .inherited
    }

    func setProxyConfiguration(_ configuration: ToolProxyConfiguration, for tool: BuiltInTool) {
        proxyConfigurations[tool.rawValue] = configuration
    }

    func executablePath(for tool: BuiltInTool) -> String {
        toolExecutablePaths[tool.rawValue] ?? ""
    }

    func setExecutablePath(_ path: String, for tool: BuiltInTool) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { toolExecutablePaths.removeValue(forKey: tool.rawValue) }
        else { toolExecutablePaths[tool.rawValue] = trimmed }
    }

    func saveDSHAPIKey(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentError.providerUnavailable("DeepSeek API Key 不能为空")
        }
        try credentialStore.write(trimmed, account: Keys.dshAPIKeyAccount)
        dshAPIKeyConfigured = true
        Task { await publishAICapabilities(); await publishRemoteWorkspaces() }
    }

    func removeDSHAPIKey() throws {
        try credentialStore.delete(account: Keys.dshAPIKeyAccount)
        dshAPIKeyConfigured = false
        Task { await publishAICapabilities(); await publishRemoteWorkspaces() }
    }

    func chooseExecutable(for tool: BuiltInTool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            setExecutablePath(url.path, for: tool)
        }
    }

    func chooseWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = workingDirectory
        panel.prompt = "选择目录"
        if panel.runModal() == .OK, let url = panel.url {
            workingDirectory = url
        }
    }

    func createWorkingDirectory(_ name: String) throws {
        workingDirectory = try SessionDirectory.createFolder(name, in: workingDirectory.resolvingSymlinksInPath())
    }

    @discardableResult
    func startLocalTerminal(
        id: UUID = UUID(), directory: URL? = nil, tool: BuiltInTool? = nil,
        name: String? = nil, publish: Bool = true
    ) -> UUID? {
        let selectedTool = tool ?? self.selectedTool
        let workingDirectory = directory ?? self.workingDirectory
        do {
            guard selectedTool != .dsh, selectedTool != .copilot else {
                throw ToolLaunchError.unsupportedMode("\(selectedTool.displayName) 当前仅支持 ACP 模式")
            }
            guard let remoteClient else { return nil }
            let proxy = proxyConfiguration(for: selectedTool)
            if let validationMessage = proxy.validationMessage {
                errorMessage = validationMessage
                return nil
            }
            let displayName = name ?? normalizedSessionName
            let terminalSession = try LocalTerminalSession(
                id: id,
                directory: workingDirectory,
                tool: selectedTool,
                executableURL: configuredExecutableURL(for: selectedTool),
                proxy: proxy,
                outputHandler: { batch in
                    Task { await remoteClient.publishTerminalOutput(batch) }
                },
                stateHandler: { [weak self] id, state in
                    self?.handleLocalSessionState(id: id, state: state)
                }
            )
            terminalSessions[terminalSession.id] = terminalSession
            sessions.append(
                ManagedSession(
                    id: terminalSession.id,
                    directory: workingDirectory,
                    toolID: selectedTool.rawValue,
                    displayName: displayName
                )
            )
            let workspaceID = workspaceID(for: workingDirectory)
            let directory = terminalSession.directory
            let toolKey = terminalSession.tool.rawValue
            if publish { Task {
                await remoteClient.setActiveSessionCount(activeSessionCount)
                await publishWorkspace(directory)
                await remoteClient.publishSession(
                    id: terminalSession.id,
                    workspaceId: workspaceID,
                    toolKey: toolKey,
                    displayName: displayName,
                    startedAt: terminalSession.startedAt
                )
            } }
            errorMessage = nil
            if publish { sessionName = "" }
            return terminalSession.id
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func startLocalSession(resuming savedSession: CopilotSavedSession? = nil) -> UUID? {
        if savedSession != nil && selectedTool != .copilot {
            errorMessage = "只能使用 Copilot 继续 Copilot 会话。"
            return nil
        }
        return selectedTool == .codex
            || selectedTool == .copilot
            || selectedTool == .dsh
            ? startStructuredSession(resuming: savedSession)
            : startLocalTerminal()
    }

    func listCopilotSessions() async throws -> [CopilotSavedSession] {
        let proxy = proxyConfiguration(for: .copilot)
        if let message = proxy.validationMessage {
            throw AgentError.providerUnavailable(message)
        }
        let executable = configuredExecutableURL(for: .copilot)
            ?? ExecutableLocator.find(named: "copilot")
        guard let executable else {
            throw AgentError.providerUnavailable("找不到 copilot 可执行程序")
        }
        let adapter = CopilotStructuredAdapter(
            configuredExecutableURL: executable, reasoningEffort: copilotReasoningEffort
        )
        return try await adapter.listSessions(
            in: workingDirectory,
            environment: TerminalEnvironment.make(proxy: proxy, executableURL: executable)
        )
    }

    var visibleProjectSessions: [ManagedSession] {
        let localIDs = Set(sessions.map(\.id))
        return projectHistory.compactMap { record in
            guard let id = UUID(uuidString: record.id), !localIDs.contains(id) else { return nil }
            return ManagedSession(id: id, directory: workingDirectory, toolID: record.toolKey,
                displayName: record.displayName ?? record.toolKey, runtimeMode: .acp,
                state: SessionState(rawValue: record.status) ?? .failed,
                projectID: record.projectId ?? "API")
        }
    }

    func projectArchive(id: UUID) -> CopilotHistorySession? {
        guard let record = projectHistory.first(where: { UUID(uuidString: $0.id) == id }) else { return nil }
        return CopilotHistorySession(id: id, workspaceId: record.workspaceId,
            displayName: record.displayName ?? record.toolKey, status: record.status,
            directory: nil, updatedAt: record.updatedAt, toolKey: record.toolKey)
    }

    func refreshProjectHistory() async {
        guard connectionState == .connected, let remoteClient else { return }
        do { projectHistory = try await remoteClient.listCopilotHistory(scope: "external") }
        catch { errorMessage = "无法读取项目对话：\(error.localizedDescription)" }
    }

    func refreshCopilotHistory() async {
        guard let remoteClient else { return }
        do {
            let records = try await remoteClient.listCopilotHistory()
            let directories = defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String] ?? [:]
            let pathsByID = Dictionary(directories.sorted { $0.key < $1.key }.map { ($0.value, $0.key) },
                                       uniquingKeysWith: { first, _ in first })
            copilotHistory = records.compactMap { record in
                guard record.toolKey == BuiltInTool.copilot.rawValue,
                      record.runtimeMode == SessionRuntimeMode.acp.rawValue,
                      record.status == "finished" || record.status == "failed",
                      let id = UUID(uuidString: record.id),
                      structuredSessions[id] == nil else { return nil }
                return CopilotHistorySession(
                    id: id, workspaceId: record.workspaceId,
                    displayName: record.displayName ?? "GitHub Copilot",
                    status: record.status,
                    directory: pathsByID[record.workspaceId].map { URL(fileURLWithPath: $0) },
                    updatedAt: record.updatedAt
                )
            }
        } catch {
            errorMessage = "无法读取 Copilot 历史：\(error.localizedDescription)"
        }
    }

    func historyPage(_ archive: CopilotHistorySession, beforeSeq: Int?) async throws
        -> (messages: [CopilotHistoryMessage], beforeSeq: Int?) {
        guard let remoteClient else { throw AgentError.providerUnavailable("Server 未连接") }
        let project = projectArchive(id: archive.id) != nil
        let page = try await remoteClient.historyPage(sessionID: archive.id, beforeSeq: beforeSeq, messagesOnly: !project)
        let messages = project ? ProjectHistory.messages(from: page.events, provider: archive.toolKey)
            : CopilotHistory.messages(from: page.events)
        return (messages, page.beforeSeq)
    }

    func deleteCopilotHistory(_ archive: CopilotHistorySession, purge: Bool) async throws {
        guard archive.status == "finished" || archive.status == "failed",
              (copilotHistory.contains(where: { $0.id == archive.id }) || projectArchive(id: archive.id) != nil) else {
            throw AgentError.providerUnavailable("只能删除已经结束的历史会话。")
        }
        guard let remoteClient else { throw AgentError.providerUnavailable("Server 未连接") }
        try await remoteClient.deleteCopilotHistory(sessionID: archive.id, purge: purge)
        try await AttachmentStore.shared.removeSession(archive.id)
        projectHistory.removeAll { UUID(uuidString: $0.id) == archive.id }
        copilotHistory.removeAll { $0.id == archive.id }
    }

    func importCopilotHistory(_ archive: CopilotHistorySession) async -> UUID? {
        guard let directory = archive.directory,
              FileManager.default.fileExists(atPath: directory.path) else {
            errorMessage = "找不到原工作目录；请检查这台 Mac 的工作区设置。"
            return nil
        }
        do {
            guard let remoteClient else { throw AgentError.providerUnavailable("Server 未连接") }
            let events = try await remoteClient.loadCopilotHistory(sessionID: archive.id)
            guard !CopilotHistory.messages(from: events, assistantName: archive.toolKey == "copilot" ? "Copilot" : archive.toolKey).isEmpty,
                  let context = CopilotHistory.context(from: events) else {
                throw AgentError.providerUnavailable("Server 没有可用于继续的对话记录；历史可能已过期。")
            }
            workingDirectory = directory
            selectedTool = .copilot
            return startStructuredSession(initialContext: context)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    private func startStructuredSession(
        resuming savedSession: CopilotSavedSession? = nil,
        initialContext: String? = nil,
        id: UUID = UUID(), directory: URL? = nil, tool: BuiltInTool? = nil,
        name: String? = nil, publish: Bool = true
    ) -> UUID? {
        let selectedTool = tool ?? self.selectedTool
        let workingDirectory = directory ?? self.workingDirectory
        guard selectedTool == .codex || selectedTool == .copilot || selectedTool == .dsh,
              let remoteClient else {
            errorMessage = "该工具不支持结构化模式。"
            return nil
        }
        let proxy = proxyConfiguration(for: selectedTool)
        if let validationMessage = proxy.validationMessage {
            errorMessage = validationMessage
            return nil
        }
        if let savedSession,
           savedSession.directory.standardizedFileURL != workingDirectory.standardizedFileURL {
            errorMessage = "会话工作目录与当前工作目录不一致，请重新选择。"
            return nil
        }
        if let savedSession, structuredSessions.values.contains(where: {
            $0.state.isActive && (
                $0.providerSessionID == savedSession.id || $0.providerReference?.opaqueID == savedSession.id
            )
        }) {
            errorMessage = "该 Copilot 会话已在 TermRelay 中运行。"
            return nil
        }
        let displayName = name ?? normalizedSessionName
        let executableName = switch selectedTool {
        case .copilot: "copilot"
        case .dsh: "dsh"
        default: "codex"
        }
        guard let executableURL = configuredExecutableURL(for: selectedTool)
            ?? ExecutableLocator.find(named: executableName) else {
            errorMessage = "找不到 \(executableName) 可执行程序"
            return nil
        }
        let sessionID = id
        let sessionDirectory = workingDirectory
        var environment = TerminalEnvironment.make(proxy: proxy, executableURL: executableURL)
        let adapter: any StructuredAgentAdapter
        if selectedTool == .dsh {
            guard let key = (try? credentialStore.read(account: Keys.dshAPIKeyAccount)) ?? nil,
                  !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                errorMessage = "请先在设置中配置 DeepSeek API Key"
                return nil
            }
            environment["DEEPSEEK_API_KEY"] = key
            adapter = DSHStructuredAdapter(configuredExecutableURL: executableURL)
        } else if selectedTool == .copilot {
            adapter = CopilotStructuredAdapter(
                configuredExecutableURL: executableURL,
                reasoningEffort: copilotReasoningEffort,
                initialContext: initialContext
            )
        } else {
            let host = CodexAppServerHost(
                executableURL: executableURL,
                directory: sessionDirectory,
                environment: environment
            )
            adapter = CodexStructuredAdapter(
                configuredExecutableURL: executableURL,
                host: host
            )
        }
        let session = LocalStructuredAgentSession(
            id: sessionID,
            directory: sessionDirectory,
            adapter: adapter,
            providerSessionID: savedSession?.id,
            defaults: defaults,
            environment: environment,
            eventHandler: { event in
                Task { await remoteClient.publishToolEvent(event) }
            },
            todoHandler: { id, todo in
                Task { await remoteClient.publishTodo(sessionID: id, todo: todo) }
            },
            approvalHandler: { [weak self] event in
                self?.recordApprovalEvent(event)
            },
            stateHandler: { [weak self] id, state in
                self?.handleStructuredSessionState(id: id, state: state)
            }
        )
        structuredSessions[session.id] = session
        sessions.append(ManagedSession(
            id: session.id,
            directory: workingDirectory,
            toolID: selectedTool.rawValue,
            displayName: displayName,
            runtimeMode: .acp
        ))
        let workspaceID = workspaceID(for: workingDirectory)
        let tool = selectedTool
        if publish { Task {
            await remoteClient.setActiveSessionCount(activeSessionCount)
            await publishWorkspace(session.directory)
            await session.start()
            guard session.state == .ready else { return }
            await remoteClient.publishSession(
                id: session.id,
                workspaceId: workspaceID,
                toolKey: tool.rawValue,
                displayName: displayName,
                runtimeMode: .acp,
                startedAt: session.startedAt
            )
            await remoteClient.publishTodo(sessionID: session.id, todo: session.todo)
        } }
        errorMessage = nil
        if publish { sessionName = "" }
        return session.id
    }

    func terminalSession(id: UUID) -> LocalTerminalSession? {
        terminalSessions[id]
    }

    func saveQuickAction(_ action: QuickAction) throws {
        if let quickActionLoadError { throw QuickActionError.invalid(quickActionLoadError) }
        try action.validate()
        var actions = quickActions
        if let index = actions.firstIndex(where: { $0.id == action.id }) {
            guard !quickActionRunner.isRunning(actionID: action.id) else {
                throw QuickActionError.invalid("任务执行中，不能修改。")
            }
            var updated = action
            updated.revision = actions[index].revision + 1
            actions[index] = updated
        } else {
            guard actions.count < 100 else {
                throw QuickActionError.invalid("最多保存 100 个快捷任务。")
            }
            var created = action
            created.revision = 1
            actions.append(created)
        }
        try quickActionStore.save(actions)
        quickActions = actions
        publishQuickActions()
    }

    func deleteQuickAction(id: UUID) throws {
        if let quickActionLoadError { throw QuickActionError.invalid(quickActionLoadError) }
        guard !quickActionRunner.isRunning(actionID: id) else {
            throw QuickActionError.invalid("请先等待任务完成或停止任务。")
        }
        let actions = quickActions.filter { $0.id != id }
        try quickActionStore.save(actions)
        quickActions = actions
        publishQuickActions()
    }

    func runQuickAction(id: UUID) throws -> UUID {
        guard let action = quickActions.first(where: { $0.id == id }) else {
            throw QuickActionError.invalid("快捷任务不存在。")
        }
        let runID = UUID()
        try quickActionRunner.start(action, runID: runID)
        return runID
    }

    func cancelQuickAction(runID: UUID) {
        quickActionRunner.cancel(runID)
    }

    func sendQuickActionInput(runID: UUID, answer: QuickActionAnswer) throws {
        try quickActionRunner.sendInput(
            QuickActionInputRequest(runID: runID, commandID: UUID(), answer: answer)
        )
    }

    private func handleQuickActionInput(_ request: QuickActionInputRequest) -> QuickActionInputResult {
        guard remoteQuickRunIDs.contains(request.runID),
              quickRuns[request.runID]?.status == "running" else {
            return .rejected("此运行不属于远程快捷任务，或已结束。")
        }
        do {
            try quickActionRunner.sendInput(request)
            return .accepted
        } catch {
            return .rejected(error.localizedDescription)
        }
    }

    private func handleQuickActionCommand(_ command: QuickActionCommand) async {
        switch command {
        case .start(let runID, let shortcutID, let revision):
            if let existing = quickRuns[runID] {
                remoteQuickRunIDs.insert(runID)
                publishQuickActionRun(existing)
                return
            }
            remoteQuickRunIDs.insert(runID)
            guard let action = quickActions.first(where: { $0.id == shortcutID }),
                  action.revision == revision else {
                quickActionRunner.fail(runID: runID, shortcutID: shortcutID,
                                       message: "快捷任务已删除或版本已更新，请刷新列表。")
                return
            }
            do {
                try quickActionRunner.start(action, runID: runID)
            } catch {
                quickActionRunner.fail(runID: runID, shortcutID: shortcutID,
                                       message: error.localizedDescription)
            }
        case .cancel(let runID):
            quickActionRunner.cancel(runID)
        }
    }

    private func publishQuickActions() {
        guard let remoteClient else { return }
        let entries = quickActions.map { action in
            QuickActionCatalogEntry(
                id: action.id.uuidString.lowercased(), revision: action.revision,
                name: action.name, description: action.description,
                workspaceId: workspaceID(for: action.directory),
                proxyMode: action.proxy.mode.rawValue,
                requiresConfirmation: action.requiresConfirmation
            )
        }
        Task { await remoteClient.publishQuickActions(entries) }
    }

    private func publishQuickActionRun(_ run: QuickActionRun) {
        guard remoteQuickRunIDs.contains(run.id) else { return }
        guard let remoteClient else { return }
        if run.status == "running" {
            guard quickRunPublishTasks[run.id] == nil else { return }
            quickRunPublishTasks[run.id] = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self,
                      let latest = self.quickRuns[run.id], latest.status == "running" else { return }
                await remoteClient.publishQuickActionRun(latest)
                self.quickRunPublishTasks[run.id] = nil
            }
        } else {
            quickRunPublishTasks.removeValue(forKey: run.id)?.cancel()
            remoteQuickRunIDs.remove(run.id)
            Task { await remoteClient.publishQuickActionRun(run) }
        }
    }

    func structuredSession(id: UUID) -> LocalStructuredAgentSession? {
        structuredSessions[id]
    }

    func setAutoApprove(sessionID: UUID, policy: Int) {
        guard let session = structuredSessions[sessionID], !session.isExternal else { return }
        session.setAutoApprovePolicy(policy)
        pendingAutoApproveSync[sessionID] = policy
        if connectionState == .connected, let remoteClient {
            Task { await remoteClient.publishAutoApprove(sessionID: sessionID, policy: policy) }
        }
    }

    func stopLocalTerminal(id: UUID) {
        previewSharing.stopIfBound(to: id)
        pendingApprovals.clear(sessionID: id)
        terminalSessions[id]?.terminate()
        if let structured = structuredSessions[id] {
            Task { await structured.stop() }
        }
        updateActiveSessionCount()
    }

    func closeLocalTerminal(id: UUID) {
        previewSharing.stopIfBound(to: id)
        pendingAutoApproveSync[id] = nil
        if sessions.contains(where: {$0.id == id && $0.projectID != nil}) {
            Task { await aiRuntime.close(id.uuidString.lowercased()) }
        }
        pendingApprovals.clear(sessionID: id)
        terminalSessions[id]?.terminate()
        terminalSessions[id] = nil
        if let structured = structuredSessions.removeValue(forKey: id) {
            Task { await structured.stop() }
        }
        sessions.removeAll { $0.id == id }
        updateActiveSessionCount()
    }

    func terminateAllSessions() async {
        await workspaceGit.stop()
        await previewSharing.stop()
        await aiRuntime.disconnected()
        let hadQuickRuns = quickActionRunner.hasRunningProcesses
        quickActionRunner.terminateAll()
        for _ in 0..<20 where quickActionRunner.hasRunningProcesses {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if hadQuickRuns { quickActionRunner.forceTerminateAll() }
        pendingApprovals.clearAll()
        for session in terminalSessions.values { session.terminate() }
        for session in structuredSessions.values { await session.stop() }
        if let remoteClient { await remoteClient.disconnect() }
    }

    private func syncRemoteState() {
        guard let remoteClient else { return }
        let activeSessions = terminalSessions.values.filter {
            $0.state.isActive && structuredSessions[$0.id] == nil
        }
        let activeStructured = structuredSessions.values.filter { $0.state.isActive && !$0.isExternal }
        let managedSessions = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        Task {
            await remoteClient.setActiveSessionCount(activeSessionCount)
            await publishRemoteWorkspaces()
            for session in activeSessions {
                let workspace = remoteSessionWorkspaces[session.id]
                let workspaceID = workspace?.id ?? workspaceID(for: session.directory)
                await publishWorkspace(workspace?.directory ?? session.directory)
                await remoteClient.publishSession(
                    id: session.id,
                    workspaceId: workspaceID,
                    toolKey: session.tool.rawValue,
                    displayName: managedSessions[session.id]?.displayName
                        ?? "\(session.tool.displayName) — \(session.directory.lastPathComponent)",
                    startedAt: session.startedAt
                )
            }
            for session in activeStructured {
                let workspace = remoteSessionWorkspaces[session.id]
                let workspaceID = workspace?.id ?? workspaceID(for: session.directory)
                await publishWorkspace(workspace?.directory ?? session.directory)
                await remoteClient.publishSession(
                    id: session.id,
                    workspaceId: workspaceID,
                    toolKey: managedSessions[session.id]?.toolID ?? BuiltInTool.codex.rawValue,
                    displayName: managedSessions[session.id]?.displayName
                        ?? "Agent — \(session.directory.lastPathComponent)",
                    runtimeMode: .acp,
                    startedAt: session.startedAt
                )
                if let policy = pendingAutoApproveSync[session.id] {
                    await remoteClient.publishAutoApprove(sessionID: session.id, policy: policy)
                }
                await remoteClient.publishTodo(sessionID: session.id, todo: session.todo)
                for event in session.events { await remoteClient.publishToolEvent(event) }
            }
        }
    }

    private func handleRemoteCommand(_ command: RemoteTerminalCommand) async -> RemoteCommandResult {
        switch command {
        case .updateTodo(let commandID, let sessionID, let update):
            guard let session = structuredSessions[sessionID] else {
                return .rejected("unknown_session", "The requested structured session is not active.")
            }
            let result = session.updateTodo(update, commandID: commandID)
            if result.succeeded { await remoteClient?.publishTodo(sessionID: sessionID, todo: session.todo) }
            return result
        case .steerTurn(_, let sessionID, let text, let turnID):
            guard let session = structuredSessions[sessionID] else {
                return .rejected("unknown_session", "The requested structured session is not active.")
            }
            return await session.replyToTurn(text, turnID: turnID)
        case .startTurn(let commandID, let sessionID, let text, let attachments):
            guard let session = structuredSessions[sessionID] else {
                return .rejected("unknown_session", "The requested structured session is not active.")
            }

            return await session.startTurn(text, attachmentIDs: attachments, idempotencyKey: commandID)
        case .setConfiguration(_, let sessionID, let id, let value):
            guard let session = structuredSessions[sessionID] else {
                return .rejected("unknown_session", "The requested structured session is not active.")
            }
            return await session.setConfiguration(id: id, value: value)
        case .interruptTurn(_, let sessionID):
            guard let session = structuredSessions[sessionID] else {
                return .rejected("unknown_session", "The requested structured session is not active.")
            }
            return await session.interrupt()
        case .resolveApproval(_, let sessionID, let approvalID, let turnID, let decision):
            guard let session = structuredSessions[sessionID] else {
                return .rejected("unknown_session", "The requested structured session is not active.")
            }
            return await session.resolveApproval(approvalID: approvalID, turnID: turnID, decision: decision)
        case .resolveUserInput(_, let sessionID, let requestID, let turnID, let answers):
            guard let session = structuredSessions[sessionID] else {
                return .rejected("unknown_session", "The requested ACP session is not active.")
            }
            return await session.resolveUserInput(
                requestID: requestID,
                turnID: turnID,
                answers: answers
            )
        case .stop(_, let sessionID) where structuredSessions[sessionID] != nil:
            await structuredSessions[sessionID]?.stop()
            updateActiveSessionCount()
            return .completed
        default: break
        }
        guard let session = terminalSessions[command.sessionId] else {
            return .rejected("unknown_session", "The requested local session is not active.")
        }
        guard session.state == .running else {
            return .rejected("session_not_running", "The local session is not running.")
        }
        switch command {
        case .input(_, _, let data): session.sendRemoteInput(data)
        case .resize(_, _, let columns, let rows): session.resize(columns: columns, rows: rows)
        case .interrupt: session.sendInterrupt()
        case .stop:
            session.terminate()
            updateActiveSessionCount()
        case .startTurn, .steerTurn, .updateTodo, .setConfiguration, .interruptTurn, .resolveApproval, .resolveUserInput:
            break
        }
        return .completed
    }

    private var registeredWorkspaceIDs: [String: String] {
        defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String] ?? [:]
    }

    var remoteStartDirectories: [URL] {
        registeredWorkspaceIDs.compactMap { path, id in remoteWorkspaceIDs.contains(id) ? path : nil }
            .sorted().map { URL(fileURLWithPath: $0) }
    }

    func chooseRemoteStartDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        panel.prompt = "授权目录"
        panel.message = "允许 Web / 手机在所选目录新建会话。不会创建会话或更改本地新建会话的工作目录。"
        if panel.runModal() == .OK, let url = panel.url {
            setWorkspaceRemoteStart(true, for: url)
        }
    }

    func setWorkspaceRemoteStart(_ enabled: Bool, for directory: URL) {
        let directory = directory.resolvingSymlinksInPath()
        let id = workspaceID(for: directory)
        if enabled {
            guard remoteWorkspaceIDs.insert(id).inserted else { return }
        } else {
            guard remoteWorkspaceIDs.remove(id) != nil else { return }
        }
        defaults.set(remoteWorkspaceIDs.sorted(), forKey: Keys.remoteWorkspaceIDs)
        updatePeerGrants(peerGrants)
        syncPeerEnrollment()
        Task { await publishWorkspace(directory) }
    }

    private func refreshOpenGitProjects(force: Bool = false) {
        let sessionDirectories = Dictionary(uniqueKeysWithValues: sessions.filter { $0.projectID == nil }.map {
            ($0.id.uuidString.lowercased(), $0.directory.standardizedFileURL)
        })
        let selectedDirectories = hasSelectedWorkingDirectory ? [workingDirectory.standardizedFileURL] : []
        let directories = Set(sessionDirectories.values).union(selectedDirectories)
        guard force || directories != openGitDirectories || sessionDirectories != openGitSessionDirectories else { return }
        openGitDirectories = directories
        openGitSessionDirectories = sessionDirectories
        gitCatalogRevision += 1
        guard connectionState == .connected, !refreshingGitCatalog else { return }
        refreshingGitCatalog = true
        Task { await publishOpenGitProjects() }
    }

    private func publishOpenGitProjects() async {
        defer { refreshingGitCatalog = false }
        while connectionState == .connected {
            let revision = gitCatalogRevision
            let roots = await WorkspaceGit.openRepositoryRoots(for: openGitDirectories)
            guard revision == gitCatalogRevision else { continue }
            guard connectionState == .connected else { return }
            openGitProjects = Dictionary(uniqueKeysWithValues: roots.map { root, directories in
                (workspaceID(for: root), (root: root, directories: directories))
            })
            var rootByDirectory: [URL: URL] = [:]
            for (root, directories) in roots {
                for directory in directories { rootByDirectory[directory] = root }
            }
            // The session ID identifies its actual launch directory, including remote subdirectory launches.
            openGitSessionProjects = openGitSessionDirectories.compactMapValues { directory in
                rootByDirectory[directory].map { (root: $0, directory: directory) }
            }
            let catalog = openGitProjects.mapValues(\.root).merging(openGitSessionProjects.mapValues(\.root)) { root, _ in root }
            await remoteClient?.publishGitWorkspaces(catalog)
            if revision == gitCatalogRevision { return }
        }
    }

    private func handleWorkspaceGit(_ request: WorkspaceGitRequest) async -> Result<WorkspaceGitOutput, WorkspaceGitError> {
        do {
            if let project = openGitSessionProjects[request.workspaceId] {
                guard openGitSessionDirectories[request.workspaceId] == project.directory else { return .failure(.forbidden) }
                let result = try await workspaceGit.run(request.action, in: project.directory, expectedRoot: project.root)
                guard request.action.writes || openGitSessionDirectories[request.workspaceId] == project.directory
                else { return .failure(.forbidden) }
                return .success(result)
            }

            guard let project = openGitProjects[request.workspaceId],
                  !project.directories.isDisjoint(with: openGitDirectories) else { return .failure(.forbidden) }
            let result = try await workspaceGit.run(request.action, in: project.root, requireRoot: true)
            guard request.action.writes || !project.directories.isDisjoint(with: openGitDirectories)
            else { return .failure(.forbidden) }
            return .success(result)
        } catch let error as WorkspaceGitError {
            return .failure(error)
        } catch {
            return .failure(.failed)
        }
    }

    private func remoteLaunchOptions(for directory: URL) -> [RelayLaunchOption] {
        guard remoteWorkspaceIDs.contains(workspaceID(for: directory)) else { return [] }
        var options: [RelayLaunchOption] = []
        if toolAvailability(for: .shell).isAvailable {
            options.append(RelayLaunchOption(toolKey: "shell", runtimeMode: "pty"))
        }
        for tool in [BuiltInTool.codex, .copilot, .dsh] {
            if tool == .dsh && !dshAPIKeyConfigured { continue }
            guard toolAvailability(for: tool).isAvailable else { continue }
            options.append(RelayLaunchOption(toolKey: tool.rawValue, runtimeMode: "acp"))
            if tool == .codex { options.append(RelayLaunchOption(toolKey: tool.rawValue, runtimeMode: "pty")) }
        }
        return options
    }

    private var peerLaunchOptions: [RelayLaunchOption] {
        [BuiltInTool.codex, .copilot, .dsh, .shell].compactMap { tool in
            guard toolAvailability(for: tool).isAvailable, tool != .dsh || dshAPIKeyConfigured else { return nil }
            return RelayLaunchOption(toolKey: tool.rawValue, runtimeMode: tool == .shell ? "pty" : "acp")
        }
    }

    private func publishRemoteWorkspaces() async {
        let identifiers = defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String] ?? [:]
        for (path, id) in identifiers where remoteWorkspaceIDs.contains(id) {
            await publishWorkspace(URL(fileURLWithPath: path))
        }
    }

    private func publishWorkspace(_ directory: URL) async {
        await remoteClient?.publishWorkspace(id: workspaceID(for: directory), directory: directory,
            launchOptions: remoteLaunchOptions(for: directory))
    }

    func startRemoteSession(_ request: RemoteSessionStart) async -> RemoteCommandResult {
        let identifiers = defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String] ?? [:]
        guard remoteWorkspaceIDs.contains(request.workspaceID),
              let path = identifiers.first(where: { $0.value == request.workspaceID })?.key,
              sessions.allSatisfy({ $0.id != request.sessionID }),
              BuiltInTool(rawValue: request.toolKey) != nil else {
            return .rejected("unauthorized_workspace", "工作区未在本机授权远程创建，或会话 ID 已存在")
        }
        let root = URL(fileURLWithPath: path)
        return await startSession(request, root: root, options: remoteLaunchOptions(for: root))
    }

    private func startSession(_ request: RemoteSessionStart, root: URL, options: [RelayLaunchOption]) async -> RemoteCommandResult {
        let path = root.path
        var isDirectory: ObjCBool = false
        guard sessions.allSatisfy({ $0.id != request.sessionID }),
              let tool = BuiltInTool(rawValue: request.toolKey),
              root.resolvingSymlinksInPath().path == path,
              FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
              options.contains(RelayLaunchOption(toolKey: request.toolKey, runtimeMode: request.runtimeMode)) else {
            return .rejected("unavailable", "工作区路径已变化，或工具/模式不可用")
        }
        guard activeSessionCount < 8 else { return .rejected("limit", "最多同时运行 8 个会话") }
        if let subdirectory = request.subdirectory, !RemoteSessionStart.isValidSubdirectory(subdirectory) {
            return .rejected("invalid_subdirectory", "请输入授权目录下的相对子目录，不能包含 . 或 ..")
        }
        let directory: URL
        if let name = request.newFolder {
            do {
                directory = try SessionDirectory.createFolder(name, in: root, subdirectory: request.subdirectory)
            } catch {
                return .rejected("create_folder_failed", error.localizedDescription)
            }
        } else if let subdirectory = request.subdirectory {
            directory = root.appendingPathComponent(subdirectory).resolvingSymlinksInPath().standardizedFileURL
            let prefix = path == "/" ? path : path + "/"
            guard directory.path == path || directory.path.hasPrefix(prefix),
                  FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return .rejected("invalid_subdirectory", "子目录不存在、不是目录，或已越出授权目录")
            }
        } else {
            directory = root
        }
        remoteSessionWorkspaces[request.sessionID] = (request.workspaceID, root)
        let name = request.displayName ?? "\(tool.displayName) — \(directory.lastPathComponent)"
        if request.runtimeMode == "pty" {
            guard startLocalTerminal(id: request.sessionID, directory: directory, tool: tool, name: name, publish: false) != nil,
                  let terminal = terminalSessions[request.sessionID] else {
                return .rejected("startup_failed", "PTY 启动失败；请检查 Mac 上的错误信息")
            }
            terminal.startIfNeeded()
            terminal.resize(columns: request.columns, rows: request.rows)
            guard terminal.state == .running else { return .rejected("startup_failed", "PTY 启动失败") }
            await publishWorkspace(root)
            await remoteClient?.publishSession(id: terminal.id, workspaceId: request.workspaceID,
                toolKey: tool.rawValue, displayName: name, startedAt: terminal.startedAt)
        } else {
            guard startStructuredSession(id: request.sessionID, directory: directory, tool: tool, name: name, publish: false) != nil,
                  let session = structuredSessions[request.sessionID] else {
                return .rejected("startup_failed", "ACP 启动失败；请检查 Mac 上的错误信息")
            }
            await session.start()
            guard session.state == .ready else {
                await session.stop()
                return .rejected("startup_failed", "ACP 启动失败；请检查 Mac 上的错误信息")
            }
            await publishWorkspace(root)
            await remoteClient?.publishSession(id: session.id, workspaceId: request.workspaceID, toolKey: tool.rawValue,
                displayName: name, runtimeMode: .acp, startedAt: session.startedAt)
            await remoteClient?.publishTodo(sessionID: session.id, todo: session.todo)
        }
        updateActiveSessionCount()
        return .completed
    }

    private var activeSessionCount: Int {
        let terminalIDs = Set(terminalSessions.values.filter { $0.state.isActive }.map(\.id))
        let structuredIDs = Set(structuredSessions.values.filter { $0.state.isActive }.map(\.id))
        return terminalIDs.union(structuredIDs).count
    }

    private var normalizedSessionName: String {
        let trimmed = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((trimmed.isEmpty ? suggestedSessionName : trimmed).prefix(128))
    }

    private func updateActiveSessionCount() {
        guard let remoteClient else { return }
        let count = activeSessionCount
        Task { await remoteClient.setActiveSessionCount(count) }
    }

    private func handleLocalSessionState(id: UUID, state: SessionState) {
        updateActiveSessionCount()
        guard state == .finished || state == .failed, let remoteClient else { return }
        if let structured = structuredSessions[id], structured.state != .finished {
            Task { await structured.stop() }
        }
        Task {
            await remoteClient.publishSessionEnded(
                id: id,
                status: state,
                finishedAt: RelayDate.now()
            )
        }
    }

    private func handleStructuredSessionState(id: UUID, state: StructuredSessionState) {
        updateActiveSessionCount()
        if state == .finished || state == .failed { previewSharing.stopIfBound(to: id) }
        guard state == .finished || state == .failed, let remoteClient else { return }
        pendingApprovals.clear(sessionID: id)
        if state == .failed {
            errorMessage = structuredSessions[id]?.failureMessage ?? "ACP 会话启动失败"
        }
        terminalSessions[id]?.terminate()
        Task {
            await remoteClient.publishSessionEnded(
                id: id,
                status: state == .failed ? .failed : .finished,
                finishedAt: RelayDate.now()
            )
        }
    }

    private func recordApprovalEvent(_ event: ToolEvent) {
        previewSharing.observe(event)
        switch event.payload {
        case .approvalRequested:
            pendingApprovals.apply(event)
        case .approvalResolved, .turnCompleted, .failed:
            if pendingApprovals.bySession[event.sessionID] != nil {
                pendingApprovals.apply(event)
            }
        default:
            break
        }
    }

    private func workspaceID(for directory: URL) -> String {
        var identifiers = defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String] ?? [:]
        if let existing = identifiers[directory.path] { return existing }
        let identifier = "workspace-\(UUID().uuidString.lowercased())"
        identifiers[directory.path] = identifier
        defaults.set(identifiers, forKey: Keys.workspaceIDs)
        return identifier
    }

    func startPreviewSharing(sessionID: UUID, configuration: PreviewSharingConfiguration) async throws {
        guard let session = sessions.first(where: { $0.id == sessionID && $0.projectID == nil }),
              let structured = structuredSessions[sessionID], !structured.isExternal, structured.state == .ready else {
            throw PreviewSharingError("请选择已就绪的本机 ACP 项目会话，无需连接 Server。")
        }
        await previewSharing.start(session: session, deviceID: deviceID,
                                   workspaceID: workspaceID(for: session.directory), configuration: configuration,
                                                                     imageInputSupported: await structured.supportsImageInput(),
                                                                     startLocalImageTurn: { [weak self, weak structured] text, commandID, image in
                        guard let self, let structured, self.structuredSessions[sessionID] === structured,
                                    self.sessions.contains(where: { $0.id == sessionID && $0.projectID == nil && $0.directory == session.directory }),
                                    !structured.isExternal, structured.state == .ready else {
                                return .rejected("agent_not_ready", "绑定的本地 ACP 会话已结束或尚未空闲，未执行反馈。")
                        }
                        return await structured.startTurn(text, idempotencyKey: commandID, images: [image])
                },
                                   canStartLocalTurn: { [weak structured] in structured?.canStartDirectTurn == true }) { [weak self, weak structured] text, commandID in
            guard let self, let structured, self.structuredSessions[sessionID] === structured,
                  self.sessions.contains(where: { $0.id == sessionID && $0.projectID == nil && $0.directory == session.directory }),
                  !structured.isExternal, structured.state == .ready else {
                return .rejected("agent_not_ready", "绑定的本地 ACP 会话已结束或尚未空闲，未执行反馈。")
            }
            return await structured.startTurn(text, idempotencyKey: commandID)
        }
    }

    private func attachmentWorkspace(sessionID: UUID, workspaceID: String) async -> URL? {
        if let active = filePreviewWorkspace(sessionID: sessionID, workspaceID: workspaceID) { return active }
        guard let original = await AttachmentStore.shared.workspace(sessionID: sessionID),
              let identifiers = defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String],
              (remoteSessionWorkspaces[sessionID]?.id ?? identifiers[original.path]) == workspaceID else { return nil }
        return original
    }

    private func filePreviewWorkspace(sessionID: UUID, workspaceID: String) -> URL? {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              let identifiers = defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String],
              (remoteSessionWorkspaces[sessionID]?.id ?? identifiers[session.directory.path]) == workspaceID else { return nil }
        return session.directory
    }

    private struct PreviousWorkspaceSettings: Decodable {
        struct Entry: Decodable {
            let id: String
            let path: String
            let remoteStart: Bool
        }

        let workspaces: [Entry]
        let codexWorkspaceID: String?
    }

    private static func restoreWorkspacePreferences(from defaults: UserDefaults) {
        let previousKey = "workspaceSettings"
        guard let data = defaults.data(forKey: previousKey),
              let previous = try? JSONDecoder().decode(PreviousWorkspaceSettings.self, from: data) else { return }

        let authorized = previous.workspaces.filter { $0.remoteStart && $0.path.hasPrefix("/") }
        var identifiers = defaults.dictionary(forKey: Keys.workspaceIDs) as? [String: String] ?? [:]
        for workspace in authorized { identifiers[workspace.path] = workspace.id }
        defaults.set(identifiers, forKey: Keys.workspaceIDs)
        defaults.set(Array(Set(authorized.map(\.id))).sorted(), forKey: Keys.remoteWorkspaceIDs)
        let codex = previous.workspaces.first { $0.id == previous.codexWorkspaceID && $0.path.hasPrefix("/") }
        defaults.set(codex?.path ?? "", forKey: "aiWorkingDirectory")
        defaults.removeObject(forKey: previousKey)
    }

    private enum Keys {
        static let serverURL = "serverURL"
        static let workspaceIDs = "workspaceIDs"
        static let remoteWorkspaceIDs = "remoteWorkspaceIDs"
        static let proxyConfigurations = "toolProxyConfigurations"
        static let toolExecutablePaths = "toolExecutablePaths"
        static let acpSendShortcut = "acpSendShortcut"
        static let dshAPIKeyAccount = "deepseek.dsh.api-key"
        static let clientCredentialPrefix = "termrelay.client-credential."
        static let legacyServerURLs = [
            "ws://localhost:3000/ws/client",
            "ws://127.0.0.1:3000/ws/client",
        ]
    }

    private static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
    }

    private func isPublicClientURL(_ value: String) -> Bool {
        URL(string: value)?.path == "/ws/client-public"
    }

    private func clientCredentialAccount(for value: String) -> String? {
        guard let url = URL(string: value), RemoteClient.supportsDeviceAuthorization(url), let host = url.host else {
            return nil
        }
        let authority = url.port.map { "\(host):\($0)" } ?? host
        return Keys.clientCredentialPrefix + authority.lowercased()
    }

    private func clientCredential(for value: String) throws -> String? {
        guard let account = clientCredentialAccount(for: value) else { return nil }
        return try credentialStore.read(account: account)
    }

    private func refreshClientAuthorizationState() {
        guard clientCredentialAccount(for: serverURL) != nil else {
            clientAuthorizationState = .notRequired
            return
        }
        do {
            clientAuthorizationState = try clientCredential(for: serverURL) == nil
                ? .unauthorized : .authorized
        } catch {
            clientAuthorizationState = .failed(error.localizedDescription)
        }
    }

    private func removeInvalidCredential() {
        guard let account = clientCredentialAccount(for: serverURL) else { return }
        try? credentialStore.delete(account: account)
        clientAuthorizationState = .unauthorized
    }

    private func persistProxyConfigurations() {
        guard let data = try? JSONEncoder().encode(proxyConfigurations) else { return }
        defaults.set(data, forKey: Keys.proxyConfigurations)
    }

    private static func loadProxyConfigurations(
        from defaults: UserDefaults
    ) -> [String: ToolProxyConfiguration] {
        guard let data = defaults.data(forKey: Keys.proxyConfigurations),
              let value = try? JSONDecoder().decode(
                [String: ToolProxyConfiguration].self,
                from: data
              ) else { return [:] }
        return value
    }

    private func configuredExecutableURL(for tool: BuiltInTool) -> URL? {
        let path = executablePath(for: tool).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }
}

private enum ClientAuthorizationError: LocalizedError {
    case denied
    case expired

    var errorDescription: String? {
        switch self {
        case .denied: "此 Mac 的授权请求已被拒绝。"
        case .expired: "授权请求已过期，请重新发起。"
        }
    }
}

private extension SessionState {
    var isActive: Bool { self == .starting || self == .running || self == .stopping }
}

private extension StructuredSessionState {
    var isActive: Bool {
        switch self {
        case .created, .starting, .ready, .running, .awaitingApproval, .awaitingUserInput, .interrupting, .degraded: true
        case .finished, .failed: false
        }
    }
}
