import SwiftUI
import Combine
import UniformTypeIdentifiers
import GameController
import AVFoundation
import Network
import Darwin

// One process-wide gate: scenes and desktop File Sharing own separate managers.
// Each native viewer owns a token, including while its external transport is
// retained after dismissal. Releasing one viewer cannot unpause another one.
@MainActor @objc(LRGraphicalActivity) final class GraphicalActivity: NSObject {
    @objc static let shared = GraphicalActivity()
    @Published private(set) var active = false
    private var sources = Set<UUID>()

    @objc(setActive:forSource:) func setActive(_ active: Bool, forSource source: UUID) {
        if active { sources.insert(source) } else { sources.remove(source) }
        let next = !sources.isEmpty
        if next != self.active { self.active = next }
    }
}


@MainActor final class EnvironmentManager: ObservableObject {
    @Published var environments: [LinuxEnvironment] = []
    @Published var storage: [UUID: Int64] = [:]
    @Published var error: String?
    // Environment create/import/remove/install in progress (also keeps the screen awake).
    @Published var busy = false { didSet { if busy != oldValue { busy ? LRRuntimeBridge.beginAwake("environment-operation") : LRRuntimeBridge.endAwake("environment-operation") } } }
    @Published var detected: [LinuxApplication] = []
    @Published var graphical: [LinuxApplication] = []
    @Published var discovering = false
    @Published var applicationIcons: [String: UIImage] = [:]
    @Published var logs: [String] = []
    private var lastStorageMeasurement = Date.distantPast
    private var measuringStorage = false
    private var storageMeasurement: Task<Void, Never>?
    private var storageGeneration = UUID()
    private var graphicalForeground = false
    private var graphicalActivityObserver: AnyCancellable?
    private var catalogWritable = true
    private var observers: [NSObjectProtocol] = []

    init() {
        do {
            let url = LRRuntimeBridge.catalogURL()
            if FileManager.default.fileExists(atPath: url.path) {
                environments = try EnvironmentCatalog.read(url).environments
            }
            for root in LRRuntimeBridge.rootNames() where !environments.contains(where: { $0.rootfsName == root }) {
                var recovered = LinuxEnvironment(name: root == "default" ? "Alpine Linux" : "Alpine Linux · \(root.prefix(8))", rootfsName: root)
                if let data = try? Data(contentsOf: LRRuntimeBridge.rootURL(root).appendingPathComponent("environment-install.json")),
                   let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
                    recovered.distributionID = metadata["distributionID"]; recovered.distribution = metadata["distribution"] ?? recovered.distribution
                    recovered.name = recovered.distribution; recovered.rootfsVersion = metadata["version"] ?? recovered.rootfsVersion
                    recovered.packageManager = metadata["packageManager"]; recovered.defaultShell = metadata["defaultShell"]
                    recovered.installationState = "Imported"
                }
                environments.append(recovered)
            }
            if let index = environments.firstIndex(where: { $0.rootfsName == LRRuntimeBridge.activeRootName() }), LRRuntimeBridge.isRunning() {
                environments[index].lastBootedAt = Date()
            }
            storage = Dictionary(uniqueKeysWithValues: environments.compactMap { environment in
                environment.storageBytes.map { (environment.id, $0) }
            })
            try persist()
        } catch { catalogWritable = false; self.error = error.localizedDescription }
        observers.append(NotificationCenter.default.addObserver(forName: NSNotification.Name("ProcessExitedNotification"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        graphicalActivityObserver = GraphicalActivity.shared.$active.sink { [weak self] in self?.setGraphicalForeground($0) }
        refresh()
    }
    deinit { storageMeasurement?.cancel(); observers.forEach(NotificationCenter.default.removeObserver) }
    func persist() throws {
        guard catalogWritable else { throw EnvironmentError.invalidMetadata }
        try EnvironmentCatalog(environments: environments).write(LRRuntimeBridge.catalogURL())
    }
    func refresh() {
        if !discovering {
            discovering = true
            let root = LRRuntimeBridge.activeRootName()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let commands = LRRuntimeBridge.isRunning() ? LRRuntimeBridge.discoverApplications() : []
                let entries = LRRuntimeBridge.isRunning() ? LRRuntimeBridge.discoverGraphicalApplications() : []
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.discovering = false
                    guard root == LRRuntimeBridge.activeRootName() else { return }
                    self.detected = commands.compactMap { item in
                        guard let name = item["name"], let command = item["command"] else { return nil }
                        return LinuxApplication(name: name, command: command)
                    }
                    var icons: [String: UIImage] = [:]
                    self.graphical = entries.compactMap { item in
                        guard let name = item["name"] as? String, let executable = item["executable"] as? String,
                              let args = item["arguments"] as? [String], let directory = item["directory"] as? String else { return nil }
                        var app = LinuxApplication(name: name, command: executable, arguments: args)
                        app.workingDirectory = directory
                        app.genericName = item["genericName"] as? String; app.comment = item["comment"] as? String
                        app.icon = item["icon"] as? String; app.categories = item["categories"] as? [String]
                        app.displayMode = (item["terminal"] as? Bool) == true ? .terminal : .application
                        guard (try? app.validate()) != nil else { return nil }
                        if let data = item["iconPNG"] as? Data, let image = UIImage(data: data), image.size.width <= 512, image.size.height <= 512 {
                            icons[app.launchKey] = image
                        }
                        return app
                    }
                    self.applicationIcons = icons
                }
            }
        }
        logs = LRRuntimeBridge.logLines()
        // A rootfs can contain hundreds of thousands of files. Its storage
        // accounting must not compete with an interactive Linux GUI.
        // A full walk of a NixOS store is hundreds of thousands of files: every
        // 30 s kept the CPU busy in the background (iOS CPU-usage report on an
        // iPhone 15 Pro). Every 5 minutes, and never while a distribution is
        // being installed (the walk would race the extraction).
        guard !graphicalForeground, !measuringStorage, !UserDefaults.standard.bool(forKey: "InstallerActive"),
              Date().timeIntervalSince(lastStorageMeasurement) >= 300 else { return }; measuringStorage = true
        let items = environments.map { ($0.id, LRRuntimeBridge.rootURL($0.rootfsName), LRRuntimeBridge.exchangeURL($0.rootfsName)) }
        let generation = storageGeneration
        storageMeasurement = Task.detached(priority: .background) { [weak self] in
            guard let measured = EnvironmentStorage.measure(items), !Task.isCancelled else { return }
            await self?.setStorage(measured, generation: generation)
        }
    }
    private func setGraphicalForeground(_ active: Bool) {
        guard active != graphicalForeground else { return }
        graphicalForeground = active
        if active {
            storageGeneration = UUID()
            storageMeasurement?.cancel(); storageMeasurement = nil; measuringStorage = false
        } else { refresh() }
    }
    private func setStorage(_ measured: [UUID: Int64], generation: UUID) {
        guard generation == storageGeneration, !graphicalForeground else { return }
        storage = measured; measuringStorage = false; storageMeasurement = nil
        lastStorageMeasurement = Date()
        for index in environments.indices {
            environments[index].storageBytes = measured[environments[index].id]
            if active(environments[index]) {
                environments[index].lastBootResult = "Runtime running; application acceptance recorded separately"
                if ["debian", "ubuntu", "arch", "fedora", "kali", "steamos"].contains(environments[index].distributionID ?? "") {
                    environments[index].installationState = FileManager.default.fileExists(atPath: LRRuntimeBridge.rootURL(environments[index].rootfsName).appendingPathComponent("data/var/lib/linuxrunner/initialized").path) ? "基础软件包已配置" : "First-start configuration pending; setup may require repair"
                    let support = LRRuntimeBridge.exchangeURL(environments[index].rootfsName).appendingPathComponent(".linuxrunner/gui")
                    if let profile = try? String(contentsOf: support.appendingPathComponent("profile-check.result"), encoding: .utf8) {
                        let first = profile.components(separatedBy: .newlines).first ?? ""
                        environments[index].desktopAvailability = first == "ready" ? "Components verified; session startup checked separately" : first
                        environments[index].guiAvailability = first == "ready" ? "X11 components verified" : "Desktop profile requires repair"
                    }
                }
            }
        }
        try? persist()
    }

    func acceptInstalled(_ environment: LinuxEnvironment) {
        do { environments.append(environment); try persist(); refresh() } catch { self.error = error.localizedDescription }
    }
    func create(name: String) {
        guard !busy else { return }
        busy = true
        let root = UUID().uuidString.lowercased()
        LRRuntimeBridge.createEnvironment(root) { [weak self] failure in
            Task { @MainActor in
            guard let self else { return }
            self.busy = false
            if let failure { self.error = failure.localizedDescription; return }
            do {
                try FileManager.default.createDirectory(at: LRRuntimeBridge.exchangeURL(root), withIntermediateDirectories: true)
                self.environments.append(LinuxEnvironment(name: name.isEmpty ? "Alpine Linux" : name, rootfsName: root))
                try self.persist()
                self.refresh()
            } catch { self.error = error.localizedDescription }
            }
        }
    }
    func add(application: LinuxApplication, to environment: LinuxEnvironment) {
        do {
            try application.validate()
            guard let index = environments.firstIndex(where: { $0.id == environment.id }) else { return }
            let previous = environments
            environments[index].applications.append(application)
            do { try persist() } catch { environments = previous; throw error }
        } catch { self.error = error.localizedDescription }
    }
    func active(_ environment: LinuxEnvironment) -> Bool {
        environment.rootfsName == LRRuntimeBridge.activeRootName() && LRRuntimeBridge.isRunning()
    }
    func delete(_ environment: LinuxEnvironment) {
        guard !busy else { return }
        do { try persist() } catch { self.error = error.localizedDescription; return }
        busy = true
        LRRuntimeBridge.deleteEnvironment(environment.rootfsName) { [weak self] failure in
            Task { @MainActor in
            guard let self else { return }
            defer { self.busy = false }
            if let failure {
                self.error = failure.localizedDescription
                if LRRuntimeBridge.rootNames().contains(environment.rootfsName) { return }
            }
            self.environments.removeAll { $0.id == environment.id }
            self.storage.removeValue(forKey: environment.id)
            do { try self.persist() } catch { self.error = "Distribution files were deleted, but the catalog could not be saved: \(error.localizedDescription)" }
            self.refresh()
            }
        }
    }
    func size(_ environment: LinuxEnvironment) -> String {
        storage[environment.id].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Calculating…"
    }
}

private enum EnvironmentStorage {
    static func measure(_ items: [(UUID, URL, URL)]) -> [UUID: Int64]? {
        var sizes: [UUID: Int64] = [:]
        for (id, root, exchange) in items {
            guard let rootSize = StorageUsage.measuredBytes(root, isCancelled: { Task.isCancelled }),
                  let exchangeSize = StorageUsage.measuredBytes(exchange, isCancelled: { Task.isCancelled }) else { return nil }
            sizes[id] = rootSize + exchangeSize
        }
        return sizes
    }
}

@MainActor @objc(LinuxRunnerShell) final class LinuxRunnerShell: NSObject {
    @objc static func makeController(terminal: TerminalViewController) -> UIViewController {
        UIHostingController(rootView: ManagerView(terminal: terminal))
    }
    @objc(makeDesktopSettingsWithController:) static func makeDesktopSettings(controller: LRGUIViewController) -> UIViewController { UIHostingController(rootView: DesktopControlSettings(controller: controller)) }
    @objc(makeDesktopLogsController) static func makeDesktopLogsController() -> UIViewController { UIHostingController(rootView: DesktopLogsScreen()) }
    @objc(makeTaskManagerController) static func makeTaskManagerController() -> UIViewController {
        let host = UIHostingController(rootView: TaskManagerView())
        host.overrideUserInterfaceStyle = .dark
        return host
    }
}

// Password entry stays in the distribution's passwd PTY. Native state contains
// account names only; /etc/shadow and password bytes never enter SwiftUI.
private struct PasswordTarget: Identifiable { let name: String; var id: String { name } }
// Native password change: hashed in the app, set with chpasswd -e.
private struct SetPasswordSheet: View {
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var working: String?
    @State private var problem: String?
    var body: some View {
        NavigationView {
            Form {
                SecureField("新密码", text: $password).textContentType(.newPassword)
                SecureField("确认密码", text: $confirmation).textContentType(.newPassword)
                if !confirmation.isEmpty && password != confirmation { Text("The passwords do not match.").foregroundStyle(.orange) }
                if let working { HStack(spacing: 10) { ProgressView(); Text(working) } }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("\(name) 的密码")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(working != nil) }
                ToolbarItem(placement: .confirmationAction) { Button("保存") {
                    working = "Preparing"; problem = nil
                    LRRuntimeBridge.setLinuxPassword(name, password: password, progress: { working = $0 }) { error in
                        working = nil
                        if let error { problem = error.localizedDescription } else { dismiss() }
                    }
                }.disabled(password.isEmpty || password != confirmation || working != nil) }
            }
        }.navigationViewStyle(.stack)
    }
}

private struct LinuxUsersView: View {
    @State private var accounts: [[String: String]] = []
    @State private var selected = "root"
    @State private var username = ""
    @State private var session: TerminalPresentation?
    @State private var error: String?
    @State private var confirmCreate = false
    @State private var confirmRemove = false
    @State private var removeName = ""
    @State private var newPassword = ""
    @State private var newConfirmation = ""
    @State private var newAdministrator = false
    @State private var creating: String?
    @State private var passwordFor: PasswordTarget?
    private var running: Bool { LRRuntimeBridge.isRunning() }
    private func createNative() {
        error = nil; creating = "Preparing"
        LRRuntimeBridge.createLinuxUser(username, password: newPassword, administrator: newAdministrator, progress: { creating = $0 }) { failure in
            creating = nil
            if let failure { error = failure.localizedDescription; return }
            newPassword = ""; newConfirmation = ""; username = ""; refresh()
        }
    }

    var body: some View {
        List {
            Section("当前 Linux 环境") {
                Text(LRRuntimeBridge.activeRootName()).font(.caption).foregroundColor(.secondary)
                Text("新建的普通终端会使用发行版的 su 以所选用户登录。已有终端、受管桌面及管理/软件包启动保持原身份。").font(.footnote)
                Text("Linux UID 权限仅在 LinuxRunner 内部生效。账户不会创建独立的 iOS 安全身份。").font(.footnote).foregroundColor(.secondary)
            }
            Section("默认 Linux 会话用户") {
                Picker("登录账户", selection: $selected) {
                    ForEach(accounts, id: \.self) { account in
                        Text("\(account["name"] ?? "") · UID \(account["uid"] ?? "")").tag(account["name"] ?? "")
                    }
                    if !accounts.contains(where: { $0["name"] == selected }) {
                        Text(selected + " (not available)").tag(selected)
                    }
                }
                Button("用于新会话") {
                    do { _ = try LRRuntimeBridge.setDefaultLinuxUser(selected) }
                    catch { self.error = error.localizedDescription }
                }.disabled(!running || !accounts.contains(where: { $0["name"] == selected }))
                Button("Open Login Terminal") {
                    do { session = TerminalPresentation(controller: try LRRuntimeBridge.terminal(forLinuxUser: selected)) }
                    catch { self.error = error.localizedDescription }
                }.disabled(!running || !accounts.contains(where: { $0["name"] == selected }))
            }
            Section("Create Linux User") {
                TextField("用户名", text: $username).autocorrectionDisabled().textInputAutocapitalization(.never).textContentType(.username)
                SecureField("密码", text: $newPassword).textContentType(.newPassword)
                SecureField("确认密码", text: $newConfirmation).textContentType(.newPassword)
                Toggle("管理员（可使用 sudo）", isOn: $newAdministrator)
                Button("创建账户") { createNative() }
                    .disabled(!running || creating != nil || username.isEmpty || newPassword.isEmpty || newPassword != newConfirmation)
                if let creating { HStack(spacing: 10) { ProgressView(); Text(creating) } }
                Text("若此环境缺少账户工具（管理员还含 sudo），将自动安装。LinuxRunner 只发送 Linux 自身的密码哈希，不保存密码。").font(.caption).foregroundColor(.secondary)
            }
            Section("管理账户") {
                ForEach(accounts, id: \.self) { account in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(account["name"] ?? "").font(.headline)
                        Text("UID \(account["uid"] ?? "") · GID \(account["gid"] ?? "") · \(account["home"] ?? "")").font(.caption)
                        Button("设置密码…") { passwordFor = PasswordTarget(name: account["name"] ?? "") }.disabled(!running)
                        if (Int(account["uid"] ?? "") ?? 0) >= 1000 {
                            Button("移除账户 — 保留主目录…", role: .destructive) {
                                removeName = account["name"] ?? ""
                                confirmRemove = true
                            }.disabled(!running || account["name"] == LRRuntimeBridge.defaultLinuxUser())
                        }
                    }
                }
                Button("刷新账户", action: refresh).disabled(!running)
                Text("无登录 shell 的系统用户不显示。移除账户会保留其主目录与文件及原有数字属主。系统账户与默认登录受保护。").font(.caption).foregroundColor(.secondary)
            }
            if let error { Section("账户操作") { Text(error).foregroundColor(.red) } }
        }
        .navigationTitle("Linux 用户")
        .onAppear(perform: refresh)
        .sheet(item: $passwordFor) { target in SetPasswordSheet(name: target.name) }
        .confirmationDialog("在当前 Linux 环境中创建 \(username)？", isPresented: $confirmCreate, titleVisibility: .visible) {
            Button("创建用户") {
                do { session = TerminalPresentation(controller: try LRRuntimeBridge.createLinuxUser(username)) }
                catch { self.error = error.localizedDescription }
            }
        }
        .confirmationDialog("移除 \(removeName) 并保留其主目录？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("移除账户 — 保留主目录", role: .destructive) {
                do { session = TerminalPresentation(controller: try LRRuntimeBridge.removeLinuxUserKeepingHome(removeName)) }
                catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("发行版会更新其账户数据库。主目录与文件保留，原有数字属主不变。请先关闭该用户的会话。不会强制删除。")
        }
        .sheet(item: $session, onDismiss: refresh) { item in
            TerminalScreen(controller: item.controller)
        }
    }
    private func refresh() {
        accounts = LRRuntimeBridge.linuxAccounts()
        selected = LRRuntimeBridge.defaultLinuxUser()
    }
}

private struct TerminalPresentation: Identifiable {
    let id = UUID()
    let controller: TerminalViewController
}

struct ManagerView: View {
    @StateObject private var manager = EnvironmentManager()
    let terminal: TerminalViewController
    @State private var selectedTab = 0
    @State private var desktopSummary: [String: Any] = [:]
    @State private var confirmStopDesktop = false
    @State private var startingRuntime = false
    @State private var showTaskManager = false
    /// Startup recovery: why Linux was not started (safe mode) or why it stopped.
    @State private var recoveryReason: String? = LRRuntimeBridge.safeModeReason()
    @State private var autoStartRuntime = LRRuntimeBridge.autoStart()
    @AppStorage("LinuxRunner.developerMode") private var developerMode = false
    @AppStorage("LinuxRunner.keepScreenAwake") private var keepScreenAwake = true
    @AppStorage(BackgroundRunner.defaultsKey) private var keepRunningInBackground = false
    @ObservedObject private var backgroundRunner = BackgroundRunner.shared
    @ObservedObject private var updates = UpdateChecker.shared
    @AppStorage("LinuxRunner.experimentalMemoryPCFusion") private var memoryPCFusion = true
    @AppStorage("LinuxRunner.appearance") private var appearance = "dark"
    // One shared timer: a publisher stored on the view struct is rebuilt with
    // every re-render and its subscription was being dropped.
    private static let sharedSessionTimer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()
    private var sessionTimer: Publishers.Autoconnect<Timer.TimerPublisher> { Self.sharedSessionTimer }
    /// What the full-screen graphical cover shows. The request is the cover's
    /// item, so its content receives the request itself: separate @State
    /// flags read only inside the content closure were captured stale, and
    /// Open Desktop showed the Standalone GUI Test (IPA 889–891 device reports).
    @State private var graphical: GraphicalRequest?
    @State private var desktopAfterSetup = false
    @State private var setup = false
    @AppStorage("LinuxRunnerSetup.step") private var setupStep = "welcome"
    @State private var diagnostics = false
    @State private var desktopSettings = false
    @State private var settings = false
    @State private var importer = false
    @State private var session: TerminalPresentation?
    @State private var share: ExportItem?
    @State private var importRoot: String?
    @State private var selectedEnvironment: LinuxEnvironment?
    @State private var pendingDistributionDeletion: LinuxEnvironment?
    @State private var showDetail = false
    @State private var showFiles = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationView { home }.navigationViewStyle(.stack)
                .tabItem { Label("主页", systemImage: "house") }.tag(0)
            NavigationView { distributions }.navigationViewStyle(.stack)
                .tabItem { Label("发行版", systemImage: "square.stack.3d.up") }.tag(1)
            NavigationView { preferences }.navigationViewStyle(.stack)
                .tabItem { Label("设置", systemImage: "slider.horizontal.3") }.tag(3)
        }
        .overlay(alignment: .bottom) { InstallProgressCard() }
        .accentColor(Color(red: 0.36, green: 0.68, blue: 0.98))
        .preferredColorScheme(appearance == "system" ? nil : appearance == "light" ? .light : .dark)
        .onAppear {
            LongTaskCenter.shared.start()
            InstallScreensaver.shared.start()
            // Settings › JIT › Enable at Launch (built-in helper), after the UI is up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { BuiltInJIT.shared.enableAtLaunchIfConfigured() }
            IPhoneBridge.shared.start()   // the `iphone` command in Linux
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
            // First launch without Linux, or setup waiting for its relaunch/account step.
            // Once per launch, so "Later" is respected.
            // Only when there is no Linux at all, or a setup the user started is
            // waiting for its restart; never for an existing, usable installation.
            if !SetupAutoPresentation.shown && !simulatorSuppressesSetup && (manager.environments.isEmpty || (setupStep == "relaunch" && LRRuntimeBridge.isRunning() && LRRuntimeBridge.activeRootName() == UserDefaults.standard.string(forKey: "LinuxRunnerSetup.root"))) { SetupAutoPresentation.shown = true; setup = true }
        }
        #if targetEnvironment(simulator)
        .onAppear { SimulatorWorkflow.start(desktop: openDesktop, guiTest: openGUITest, manager: manager,
                                            terminal: { if let environment = activeEnvironment { openTerminal(environment) } },
                                            type: { terminal.sendSessionInput($0) }, tab: { selectedTab = $0 }) }
        #endif
        // Opening the desktop from the wizard waits until the wizard's cover is
        // gone: a cover presented while another is dismissing is dropped.
        .fullScreenCover(isPresented: $setup, onDismiss: { if desktopAfterSetup { desktopAfterSetup = false; openDesktop() } }) {
            SetupWizardView(manager: manager, openDesktop: { desktopAfterSetup = true })
        }
        .onReceive(sessionTimer) { _ in if phase == .active { desktopSummary = LRRuntimeBridge.desktopSessionSummary() } }
        .alert("删除发行版？", isPresented: Binding(get: { pendingDistributionDeletion != nil }, set: { if !$0 { pendingDistributionDeletion = nil } })) {
            Button("取消", role: .cancel) { pendingDistributionDeletion = nil }
            Button("删除发行版", role: .destructive) {
                if let environment = pendingDistributionDeletion { manager.delete(environment) }
                pendingDistributionDeletion = nil
            }
        } message: {
            Text("Permanently delete \(pendingDistributionDeletion?.name ?? "this distribution"), including its packages, Linux home files and exchange files? Export anything you need first. The Shared folder in iOS Files, linked external folders and other distributions are kept.")
        }
        .alert("停止桌面？", isPresented: $confirmStopDesktop) {
            Button("取消", role: .cancel) { }
            Button("停止", role: .destructive) { LRRuntimeBridge.stopDesktopSession(); desktopSummary = LRRuntimeBridge.desktopSessionSummary() }
        } message: { Text("请先保存文档。此操作会关闭该桌面下的应用；持久文件与终端环境会保留。") }
        .fullScreenCover(item: $graphical, onDismiss: { desktopSummary = LRRuntimeBridge.desktopSessionSummary() }) { request in NativeController(controller: presentedController(request)) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerRuntimeHalted"))) { _ in
            let halt = LRRuntimeBridge.lastHalt() ?? [:]
            let status = (halt["status"] as? Int) ?? 0
            let how = status & 0x7f != 0 ? "was ended by signal \(status & 0x7f)" : "exited with status \((status >> 8) & 255)"
            recoveryReason = "\(halt["name"] as? String ?? "Linux") stopped: its init \(how). LinuxRunner stays open; close and reopen it to start Linux again."
            manager.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerLaunchGraphicalApplication"))) { note in
            // Modes (Arcadia): open an application inside the desktop.
            guard LRRuntimeBridge.isRunning(), let info = note.userInfo, let executable = info["executable"] as? String else { return }
            _ = LRRuntimeBridge.desktopTraceBegin("模式启动")
            graphical = GraphicalRequest(desktop: true, launch: ["requestID": UUID().uuidString, "executable": executable,
                                                                 "arguments": info["arguments"] as? [String] ?? [], "directory": info["directory"] as? String ?? "/root",
                                                                 "environment": [String: String]()])
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LinuxRunnerGraphicalDismissRequested"))) { _ in
            // Return to Home from inside the desktop: close the cover through SwiftUI.
            graphical = nil
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
        }
        .sheet(isPresented: $diagnostics) { DeveloperDiagnosticsView() }
        .sheet(isPresented: $desktopSettings) {
            if let navigation = LRRuntimeBridge.desktopController() as? UINavigationController,
               let viewer = navigation.viewControllers.first as? LRGUIViewController {
                DesktopControlSettings(controller: viewer, openDesktop: openDesktop)
            }
        }
        .fullScreenCover(item: $session) { item in
            TerminalScreen(controller: item.controller)
        }
        .sheet(item: $share) { item in ShareView(item: item) }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            guard let root = importRoot else { return }
            transfer(result: result, root: root)
        }
        .alert("LinuxRunner", isPresented: Binding(get: { manager.error != nil }, set: { if !$0 { DispatchQueue.main.async { manager.error = nil } } })) {
            Button("确定") { manager.error = nil }
        } message: { Text(manager.error ?? "") }
        .onChange(of: phase) { _ in manager.refresh() }
    }
    private var activeEnvironment: LinuxEnvironment? { manager.environments.first(where: manager.active) }
    @AppStorage("LinuxRunnerGraphics.mode") private var graphicsMode = "mesa-metal-resident"
    /// Requested renderer, refined by what the latest session actually reported.
    private var graphicsStatus: String {
        // The Linux GPU device (Metal, virgl) when this run actually has it.
        if LRRuntimeBridge.virglActive() { return "Metal GPU · 实验性" }
        let requested = graphicsMode == "mesa-metal-resident" ? "GPU-Resident Metal" : graphicsMode == "mesa-metal-verify" ? "Metal Verification" : "Software"
        guard let routing = LRRuntimeBridge.graphicsSummary()["routing"] as? String else { return requested }
        if routing.contains("reason=") { return requested + " · 已回退到软件渲染" }
        return routing.contains("active=mesa ") || routing.hasSuffix("active=mesa") ? "Software" : requested + " · active"
    }
    private func statusRow(_ title: String, systemImage: String, value: String, color: Color) -> some View {
        HStack { Label(title, systemImage: systemImage); Spacer(); Text(value).font(.callout).foregroundColor(color).lineLimit(1) }
    }
    private var desktopAlive: Bool { desktopSummary["alive"] as? Bool == true }
    private var recentApplications: [LinuxApplication] {
        let keys = UserDefaults.standard.stringArray(forKey: "LinuxRunner.launcher." + LRRuntimeBridge.activeRootName() + ".recent") ?? []
        return keys.prefix(6).compactMap { key in manager.graphical.first { $0.launchKey == key } }
    }
    private func openDesktop() { _ = LRRuntimeBridge.desktopTraceBegin("打开桌面按钮"); graphical = GraphicalRequest(desktop: true, launch: nil) }
    private func openGUITest() { LRRuntimeBridge.desktopTrace("gui-test", result: "info", detail: "独立 GUI 测试已打开"); graphical = GraphicalRequest(desktop: false, launch: nil) }
    /// Built when the full-screen cover presents; records which controller the
    /// presentation actually received (desktop or GUI Test) for the timeline.
    private func presentedController(_ request: GraphicalRequest) -> UIViewController {
        // SwiftUI rebuilds the content on every refresh; record each request once.
        if GraphicalRequest.lastTraced != request.id {
            GraphicalRequest.lastTraced = request.id
            LRRuntimeBridge.desktopTrace("02 view", result: "info", detail: "full-screen content built desktop=\(request.desktop) application=\(request.launch != nil)")
        }
        return request.desktop ? (request.launch.map { LRRuntimeBridge.desktopController(withConfiguration: $0) } ?? LRRuntimeBridge.desktopController()) : LRRuntimeBridge.guiController()
    }
    private func startRuntime() {
        guard !startingRuntime, LRRuntimeBridge.canStartRuntime() else { return }
        startingRuntime = true
        // Yield once so the native loading state can be drawn before the
        // existing serialized boot path initializes the runtime.
        DispatchQueue.main.async {
            let result = LRRuntimeBridge.startRuntime()
            if LRRuntimeBridge.isRunning() {
                if terminal.sessionTerminalUUID == nil {
                    terminal.loadViewIfNeeded()
                    terminal.startNewSession()
                }
            } else {
                manager.error = "Runtime initialization failed (\(result)). " + LRRuntimeBridge.runtimeStatus()
            }
            startingRuntime = false
            desktopSummary = LRRuntimeBridge.desktopSessionSummary()
            manager.refresh()
        }
    }
    /// Desktop state as the session reports it: Ready only after the window
    /// manager, panel and desktop surface checks pass and a frame was painted.
    private var desktopPhase: HomeStatus.Phase {
        guard LRRuntimeBridge.isRunning() else { return startingRuntime ? .starting : .off }
        let state = desktopSummary["state"] as? String ?? "Stopped"
        if state.hasPrefix("Ready") { return state.contains("degraded") ? .degraded : .ready }
        return desktopAlive ? .starting : .stopped
    }
    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("LinuxRunner").font(.system(size: 30, weight: .bold, design: .rounded))
                        Text(activeEnvironment?.name ?? "未选择 Linux").font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer()
                    HomeStatus(phase: desktopPhase, open: LRRuntimeBridge.isRunning() ? openDesktop : nil, stop: desktopAlive ? { confirmStopDesktop = true } : nil)
                }
                DesktopPreviewCard(phase: desktopPhase, stateText: desktopSummary["state"] as? String ?? "", open: LRRuntimeBridge.isRunning() ? openDesktop : startRuntime)
                primaryAction
                if let reason = recoveryReason {
                    RecoveryCard(reason: reason, halted: LRRuntimeBridge.runtimeHalted(), canStart: LRRuntimeBridge.canStartRuntime(),
                                 environments: manager.environments.map { ($0.name, $0.rootfsName) }, next: LRRuntimeBridge.nextRootName(),
                                 start: { LRRuntimeBridge.clearSafeMode(); recoveryReason = nil; startRuntime() },
                                 choose: { root in LRRuntimeBridge.setNextRootName(root); manager.refresh() },
                                 manage: activeEnvironment.map { AnyView(environmentDetail($0)) },
                                 showDiagnostics: { diagnostics = true },
                                 dismiss: { LRRuntimeBridge.clearSafeMode(); recoveryReason = nil })
                }
                if let warning = desktopUserWarning {
                    Label(warning, systemImage: "person.crop.circle.badge.exclamationmark").font(.footnote).foregroundColor(.orange)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.orange.opacity(0.12)))
                }
                HStack(spacing: 14) {
                    homeTile("Terminal", "terminal.fill", [.gray, .black], large: true, enabled: activeEnvironment != nil) { if let environment = activeEnvironment { openTerminal(environment) } }
                    NavigationLink(destination: AppStoreView(manager: manager, run: run)) { HomeTile(title: "应用商店", symbol: "bag.fill", colors: [.blue, .indigo], large: true) }
                        .buttonStyle(HomeTileStyle()).disabled(activeEnvironment == nil).accessibilityIdentifier("App Store")
                }
                // System tools, as large cards with Terminal and App Store.
                HStack(spacing: 14) {
                    NavigationLink(destination: SystemResourcesView()) { HomeTile(title: "CPU 与内存", symbol: "memorychip.fill", colors: [.purple, .indigo], large: true) }
                        .buttonStyle(HomeTileStyle()).accessibilityIdentifier("CPU 与内存")
                    homeTile("任务管理器", "chart.line.uptrend.xyaxis", [.yellow, .orange], large: true, enabled: LRRuntimeBridge.isRunning()) { showTaskManager = true }
                }
                .fullScreenCover(isPresented: $showTaskManager) { TaskManagerView() }
                // A plain row, not a LazyVGrid: navigation links inside lazily
                // recycled grid cells stop responding after repeated push/pop
                // (the whole row "froze" going GPU -> back -> Devices).
                HStack(alignment: .top, spacing: 14) {
                    if let environment = activeEnvironment {
                        NavigationLink(destination: files(environment)) { HomeTile(title: "文件", symbol: "folder.fill", colors: [.cyan, .blue]) }.buttonStyle(HomeTileStyle())
                    } else { HomeTile(title: "文件", symbol: "folder.fill", colors: [.cyan, .blue]).opacity(0.4) }
                    NavigationLink(destination: GraphicsSettingsView()) { HomeTile(title: "GPU", symbol: "cpu.fill", colors: [.green, .teal], badge: gpuInUse) }.buttonStyle(HomeTileStyle())
                    NavigationLink(destination: DevicesView()) { HomeTile(title: "设备", symbol: "cable.connector", colors: [.orange, .red]) }.buttonStyle(HomeTileStyle())
                    NavigationLink(destination: GuestCrashListView()) { HomeTile(title: "诊断", symbol: "stethoscope", colors: [.pink, .purple]) }.buttonStyle(HomeTileStyle())
                }
                HomeTasks(center: LongTaskCenter.shared)
                if !LRRuntimeBridge.isRunning() && !startingRuntime {
                    Text(LRRuntimeBridge.runtimeStatus()).font(.footnote).foregroundColor(.secondary)
                }
            }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationBarHidden(true)
        .refreshable { manager.refresh(); desktopSummary = LRRuntimeBridge.desktopSessionSummary() }
    }
    @ViewBuilder private var primaryAction: some View {
        let running = LRRuntimeBridge.isRunning()
        Button(action: running ? openDesktop : startRuntime) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.18)).frame(width: 44, height: 44)
                    if startingRuntime { ProgressView().tint(.white) } else { Image(systemName: running ? "desktopcomputer" : "power").font(.title3.weight(.semibold)) }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(running ? (desktopAlive ? "恢复桌面" : "打开桌面") : startingRuntime ? "正在启动 Linux…" : "启动 Linux").font(.headline)
                    Text(running ? (desktopPhase == .starting ? "Starting the desktop" : desktopAlive ? "Continue your Linux session" : "启动图形会话") : "启动 Linux 运行环境").font(.caption).opacity(0.85)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.headline).opacity(0.7)
            }
            .foregroundColor(.white).padding(16)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(LinearGradient(colors: [Color(red: 0.16, green: 0.42, blue: 0.85), Color(red: 0.36, green: 0.24, blue: 0.80)], startPoint: .topLeading, endPoint: .bottomTrailing)))
        }
        .buttonStyle(HomeTileStyle())
        .disabled(running ? false : (startingRuntime || !LRRuntimeBridge.canStartRuntime()))
        .accessibilityIdentifier(running ? "打开桌面" : "启动 Linux 运行环境")
    }
    /// Green only when applications really use Metal: the last session routed
    /// them to the Metal bridge, or GPU mode on a distribution whose Mesa
    /// passed the bridge contract (others run on Mesa). The virgl device alone
    /// serves only the Hyprland/Wayfire compositors, so it does not count here.
    private var gpuInUse: Bool {
        if let routing = LRRuntimeBridge.graphicsSummary()["routing"] as? String { return routing.contains("active=mesa-metal") }
        return graphicsMode != "mesa" && ["debian", "ubuntu", "kali", "fedora", "arch", "archarm"].contains(LRRuntimeBridge.activeDistributionID() ?? "")
    }
    private var desktopUserWarning: String? {
        guard desktopAlive, let user = desktopSummary["user"] as? String else { return nil }
        if user == "root" { return "This desktop runs as root. Apps that need a normal user will refuse to start; choose a Linux user in Settings, then start a new desktop." }
        if user != LRRuntimeBridge.defaultLinuxUser() { return "The selected Linux user changed. Stop this desktop before launching apps as the new user." }
        return nil
    }
    private func homeTile(_ title: String, _ symbol: String, _ colors: [Color], large: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) { HomeTile(title: title, symbol: symbol, colors: colors, large: large) }
            .buttonStyle(HomeTileStyle()).disabled(!enabled).accessibilityIdentifier(title)
    }
    private func desktopName(_ environment: LinuxEnvironment) -> String? {
        guard let id = UserDefaults.standard.string(forKey: "LinuxRunnerDesktop.environment." + environment.rootfsName) else { return nil }
        return DesktopCatalog.option(id).title
    }
    private func startSetup(_ distribution: String) {
        UserDefaults.standard.set(distribution, forKey: "LinuxRunnerSetup.distribution")
        setupStep = "install"; setup = true
    }
    private var distributions: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("已安装").font(.title3.weight(.semibold))
                    if manager.environments.isEmpty {
                        Text("尚未安装 Linux 发行版，请在下方选择。").font(.subheadline).foregroundColor(.secondary)
                            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 14)], spacing: 14) {
                        ForEach(manager.environments) { environment in
                            NavigationLink(destination: environmentDetail(environment)) {
                                InstalledDistributionCard(name: environment.name, distributionID: environment.flavor ?? environment.distributionID,
                                    version: environment.rootfsVersion, size: manager.size(environment), desktop: desktopName(environment),
                                    active: manager.active(environment), nextLaunch: LRRuntimeBridge.nextRootName() == environment.rootfsName && !manager.active(environment))
                            }
                            .buttonStyle(HomeTileStyle())
                            .contextMenu {
                                if !manager.active(environment) { Button { LRRuntimeBridge.setNextRootName(environment.rootfsName); manager.refresh() } label: { Label("下次启动时使用", systemImage: "arrow.uturn.right") } }
                                Button(role: .destructive) { pendingDistributionDeletion = environment } label: { Label("删除…", systemImage: "trash") }
                                    .disabled(manager.busy || LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) != nil)
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("添加发行版").font(.title3.weight(.semibold))
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 14)], spacing: 14) {
                        ForEach(CatalogDistribution.all) { item in
                            Button { startSetup(item.id) } label: {
                                CatalogDistributionCard(item: item, installed: manager.environments.contains { ($0.flavor ?? $0.distributionID) == item.id })
                            }
                            .buttonStyle(HomeTileStyle()).disabled(manager.busy).accessibilityIdentifier("安装 \(item.name)")
                        }
                    }
                    if manager.busy { ProgressView("正在准备环境…") }
                }
                Text("每个发行版各自保存软件包与文件。一次只能运行一个；切换在重新打开 LinuxRunner 后生效。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 96)
            .frame(maxWidth: 980).frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("发行版")
        .toolbar { Button { manager.refresh() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("刷新发行版") }
    }
    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "Version \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
    }
    private var preferences: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    DistroBadge(distributionID: activeEnvironment?.flavor ?? activeEnvironment?.distributionID, size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("LinuxRunner").font(.title3.weight(.semibold))
                        Text(appVersion).font(.subheadline).foregroundColor(.secondary)
                        Text(activeEnvironment.map { "\($0.name) · ARM64" } ?? "Linux 未运行").font(.caption).foregroundColor(.secondary)
                    }
                }.padding(.vertical, 6)
            }
            Section {
                NavigationLink(destination: ModesView()) {
                    HStack {
                        SettingsLabel("LinuxRunner 模式", "sparkles", .purple)
                        Spacer()
                        Text("Agent · RDP · SSH · 更多").font(.caption).foregroundColor(.secondary)
                    }
                }
                Picker(selection: $appearance) { Text("深色").tag("dark"); Text("浅色").tag("light"); Text("跟随系统").tag("system") } label: { SettingsLabel("外观", "circle.lefthalf.filled", .indigo) }
                Toggle(isOn: $keepScreenAwake) { SettingsLabel("保持屏幕常亮", "sun.max.fill", .orange) }
                Toggle(isOn: Binding(get: { LongTaskCenter.notificationsEnabled }, set: { LongTaskCenter.notificationsEnabled = $0 })) { SettingsLabel("任务完成时通知", "bell.badge.fill", .red) }
                Toggle(isOn: $keepRunningInBackground) { SettingsLabel("后台保持 Linux 运行", "infinity", .green) }
                    .onChange(of: keepRunningInBackground) { BackgroundRunner.shared.apply($0) }
                Picker(selection: Binding(get: { InstallScreensaver.minutes }, set: { InstallScreensaver.minutes = $0 })) {
                    Text("关闭").tag(0); Text("3 分钟").tag(3); Text("4 分钟").tag(4); Text("5 分钟").tag(5)
                } label: { SettingsLabel("安装屏幕保护程序", "moon.zzz.fill", .purple) }
            } header: { Text("通用") }
            Section("桌面与显示") {
                Button { desktopSettings = true } label: { SettingsLabel("桌面设置", "display", .blue) }.foregroundColor(.primary)
                NavigationLink(destination: DesktopEnvironmentView()) { SettingsLabel("桌面环境", "macwindow.on.rectangle", .teal) }
                NavigationLink(destination: DesktopPreferencesView()) { SettingsLabel("显示与手势", "hand.tap.fill", .cyan) }
                NavigationLink(destination: AudioSettingsView()) { SettingsLabel("音频", "speaker.wave.2.fill", .pink) }
            }
            Section("图形与性能") {
                NavigationLink(destination: GraphicsSettingsView()) { SettingsLabel("图形", "cpu.fill", .green) }
                NavigationLink(destination: SystemResourcesView()) { SettingsLabel("CPU 与内存", "speedometer", .indigo) }
                if LRRuntimeBridge.jitCompiledIn() {
                    NavigationLink(destination: ExecutionEngineView()) {
                        HStack {
                            SettingsLabel("JIT", "bolt.fill", .yellow)
                            Spacer()
                            Text(JITPresentation(report: LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]).state.title).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
            Section("输入与控制") {
                NavigationLink(destination: TerminalSettingsView()) { SettingsLabel("终端与键盘", "keyboard.fill", .gray) }
            }
            Section("Linux 环境") {
                NavigationLink(destination: LinuxUsersView()) { SettingsLabel("Linux 用户", "person.2.fill", .blue) }
                NavigationLink(destination: ApplicationGridView(manager: manager, run: run)) { SettingsLabel("应用启动器", "square.grid.2x2.fill", .indigo) }
                NavigationLink(destination: FileSharingView(environment: activeEnvironment, manager: manager, share: $share)) { SettingsLabel("文件共享", "folder.fill", .cyan) }
                NavigationLink(destination: DevicesView()) { SettingsLabel("设备", "cable.connector", .orange) }
                NavigationLink(destination: NetworkDiagnosticsView()) { SettingsLabel("网络", "network", .blue) }
            }
            Section("存储与维护") {
                NavigationLink(destination: StorageManagementView(environments: manager.environments)) { SettingsLabel("存储", "internaldrive.fill", .gray) }
                Button { LRRuntimeBridge.exportDesktopReport { url in if let url { share = ExportItem(url: url) } } } label: { SettingsLabel("导出桌面报告", "doc.text.magnifyingglass", .brown) }.foregroundColor(.primary)
            }
            Section {
                Toggle(isOn: $developerMode) { SettingsLabel("开发者模式", "hammer.fill", .gray) }
                if developerMode {
                    Toggle(isOn: $autoStartRuntime) { SettingsLabel("启动时运行环境自动启动", "power", .green) }.onChange(of: autoStartRuntime) { UserDefaults.standard.set($0, forKey: "LinuxRunnerRuntimeAutoStart") }
                    NavigationLink(destination: ExecutionEngineView()) { SettingsLabel("执行引擎（JIT）", "bolt.fill", .yellow) }
                    Toggle(isOn: $memoryPCFusion) { SettingsLabel("内存调度融合", "memorychip.fill", .teal) }
                    Button { diagnostics = true } label: { SettingsLabel("运行环境诊断", "stethoscope", .pink) }.foregroundColor(.primary)
                    Button(action: openGUITest) { SettingsLabel("独立 GUI 测试", "rectangle.dashed", .gray) }.foregroundColor(.primary).disabled(!LRRuntimeBridge.isRunning())
                }
            } header: { Text("高级") } footer: {
                if developerMode { Text("内存调度融合：自 build 884 起默认开启。需彻底关闭并重新打开 LinuxRunner 后生效。使用同一 Asbestos 引擎，但减少每次内存访问的调度步骤（Mac 上 Python 与 Node 启动快 4–5%，ABI 套件与浏览器测试通过）。若某应用异常，可关闭以恢复旧的内存调度路径。") }
            }
            Section("关于") {
                NavigationLink(destination: UpdatesView()) {
                    HStack {
                        SettingsLabel("更新", "arrow.down.circle.fill", .blue)
                        Spacer()
                        if updates.updateAvailable {
                            Text(updates.release?.version ?? "New").font(.caption.weight(.semibold)).foregroundColor(.white)
                                .padding(.horizontal, 8).padding(.vertical, 3).background(Capsule().fill(Color.red))
                        }
                    }
                }
                NavigationLink(destination: LinuxRunnerAboutView()) { SettingsLabel("About LinuxRunner", "info.circle.fill", .blue) }
            }
        }.listStyle(.insetGrouped).navigationTitle("设置")
        .onAppear { updates.checkIfDue() }
    }
    private func openTerminal(_ environment: LinuxEnvironment) {
        guard manager.active(environment) else { return }
        if terminal.sessionTerminalUUID == nil { terminal.loadViewIfNeeded(); terminal.startNewSession() }
        session = TerminalPresentation(controller: terminal)
    }
    private func run(_ application: LinuxApplication) {
        do {
            try application.validate()
            guard LRRuntimeBridge.isRunning() else { manager.error = LRRuntimeBridge.runtimeStatus(); return }
            if application.displayMode == .application {
                _ = LRRuntimeBridge.desktopTraceBegin("应用启动器")
                let launch: [String: Any] = ["requestID": UUID().uuidString, "executable": application.command, "arguments": application.arguments,
                    "directory": application.workingDirectory, "environment": application.environment ?? [:]]
                graphical = GraphicalRequest(desktop: true, launch: launch)
                return
            }
            let controller = LRRuntimeBridge.terminal(forCommand:[application.command] + application.arguments, directory: application.workingDirectory)
            session = TerminalPresentation(controller: controller)
        } catch { manager.error = error.localizedDescription }
    }
    private func environmentDetail(_ environment: LinuxEnvironment) -> some View {
        let active = manager.active(environment)
        return List {
            Section {
                HStack(spacing: 14) {
                    DistroBadge(distributionID: environment.flavor ?? environment.distributionID, size: 54)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(environment.name).font(.title3.weight(.semibold))
                        Text("\(environment.distribution) \(environment.rootfsVersion) · ARM64").font(.subheadline).foregroundColor(.secondary)
                        HStack(spacing: 6) {
                            if active { StatusChip(text: "运行中", color: .green) }
                            else if LRRuntimeBridge.nextRootName() == environment.rootfsName { StatusChip(text: "Next launch", color: .accentColor) }
                            else { StatusChip(text: "已安装", color: .secondary) }
                            Text(manager.size(environment)).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }.padding(.vertical, 4)
                if active {
                    Button { openTerminal(environment) } label: { Label("打开终端", systemImage: "terminal") }
                } else {
                    Button {
                        LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        manager.error = "\(environment.name) will start next time. Close LinuxRunner from the app switcher and open it again. Files are kept."
                    } label: { Label("下次启动时使用", systemImage: "arrow.uturn.right.circle") }
                }
            }
            Section("管理") {
                if active {
                    NavigationLink(destination: DesktopEnvironmentView()) {
                        Label { HStack { Text("桌面"); Spacer(); Text(desktopName(environment) ?? "LinuxRunner 桌面").foregroundColor(.secondary) } } icon: { Image(systemName: "macwindow") }
                    }
                    NavigationLink(destination: PackageView(environment: environment, manager: manager, run: run)) { Label("应用与软件包", systemImage: "shippingbox") }
                    NavigationLink(destination: LinuxUsersView()) { Label("Linux 用户", systemImage: "person.2") }
                }
                NavigationLink(destination: files(environment)) { Label("文件", systemImage: "folder") }
                NavigationLink(destination: StorageManagementView(environments: manager.environments)) { Label("存储", systemImage: "internaldrive") }
                if !active { Text("此发行版运行时可使用桌面、软件包与用户功能。").font(.caption).foregroundColor(.secondary) }
            }
            Section {
                Button {
                    UserDefaults.standard.set(environment.distributionID ?? "alpine", forKey: "LinuxRunnerSetup.distribution")
                    UserDefaults.standard.set(environment.rootfsName, forKey: "LinuxRunnerSetup.root")
                    LRRuntimeBridge.setNextRootName(environment.rootfsName)
                    setupStep = active ? "account" : "relaunch"
                    setup = true
                } label: { Label("继续设置 / 修复", systemImage: "wrench.and.screwdriver") }
            } footer: { Text("重新执行账户与桌面设置，不删除文件。软件包检查位于「应用与软件包」。") }
            Section("高级") {
                DisclosureGroup("安装详情") {
                    detailRow("主页", environment.homePath)
                    if let state = environment.installationState { detailRow("Installation", state) }
                    if let result = environment.lastBootResult { detailRow("上次启动结果", result) }
                    if let gui = environment.guiAvailability { detailRow("图形", gui) }
                    if let desktop = environment.desktopAvailability { detailRow("桌面", desktop) }
                    detailRow("Created", environment.createdAt.formatted(date: .abbreviated, time: .shortened))
                    if let last = environment.lastBootedAt { detailRow("上次启动", last.formatted(date: .abbreviated, time: .shortened)) }
                }
                DisclosureGroup("Launchers") {
                    ForEach(manager.environments.first(where: { $0.id == environment.id })?.applications ?? []) { app in
                        Button { run(app) } label: { VStack(alignment: .leading) { Text(app.name); Text(([app.command] + app.arguments).joined(separator: " ")).font(.caption).foregroundColor(.secondary) } }
                            .disabled(!active).accessibilityIdentifier("run-\(app.name)")
                    }
                    NavigationLink("创建启动器", destination: LauncherEditor { manager.add(application: $0, to: environment) })
                    if active && !manager.detected.isEmpty { ForEach(manager.detected) { app in Button(app.name) { run(app) } } }
                }
            }
            Section {
                Button(role: .destructive) { pendingDistributionDeletion = environment } label: { Label("删除发行版…", systemImage: "trash") }
                    .disabled(manager.busy || LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) != nil)
            } footer: {
                Text(LRRuntimeBridge.environmentDeletionUnavailableReason(environment.rootfsName) ?? "将删除此发行版的软件包与文件，请先导出重要文件")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(environment.name).navigationBarTitleDisplayMode(.inline)
    }
    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) { Text(title).foregroundColor(.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing).textSelection(.enabled) }.font(.callout)
    }
    private func files(_ environment: LinuxEnvironment) -> some View {
        ExchangeFilesView(environment: environment, manager: manager, share: $share)
    }
    private func transfer(result: Result<[URL], Error>, root: String) {
        do {
            guard let source = try result.get().first else { return }
            manager.busy = true
            Task.detached {
                do { try LRRuntimeBridge.importSharedFile(source, relative: "", root: root, control: LRTransferControl()) }
                catch { await MainActor.run { manager.error = error.localizedDescription } }
                await MainActor.run { manager.busy = false; manager.refresh() }
            }
        } catch { manager.error = error.localizedDescription }
    }
}

struct GraphicalRequest: Identifiable {
    static var lastTraced: UUID?
    let id = UUID()
    let desktop: Bool
    let launch: [String: Any]?
}

/// Embeds a long-lived UIKit controller (the desktop viewer, the terminal) in
/// SwiftUI. The same controller is shown again after its cover was dismissed
/// (Home, then back to the desktop). Handing SwiftUI that instance directly
/// left it attached to the torn-down previous container, and UIKit showed a
/// black screen instead of it. A fresh container per presentation detaches it
/// from any earlier parent first and embeds it as a proper child.
struct NativeController: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { NativeContainer(embedding: controller) }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        (uiViewController as? NativeContainer)?.embedIfNeeded()
    }
    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: ()) {
        (uiViewController as? NativeContainer)?.release()
    }
}

final class NativeContainer: UIViewController {
    private let child: UIViewController
    init(embedding child: UIViewController) { self.child = child; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("未使用") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        embedIfNeeded()
    }
    func embedIfNeeded() {
        guard isViewLoaded, child.parent !== self else { return }
        if child.parent != nil || child.view.superview != nil {
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        addChild(child)
        child.view.frame = view.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(child.view)
        child.didMove(toParent: self)
    }
    func release() {
        guard child.parent === self else { return }
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }
    override var childForStatusBarHidden: UIViewController? { child }
    override var childForStatusBarStyle: UIViewController? { child }
    override var childForHomeIndicatorAutoHidden: UIViewController? { child }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { child.supportedInterfaceOrientations }
}

struct TerminalScreen: View {
    let controller: TerminalViewController
    @Environment(\.dismiss) private var dismiss
    private var distributionName: String {
        let root = LRRuntimeBridge.activeRootName()
        let catalog = try? EnvironmentCatalog.read(LRRuntimeBridge.catalogURL())
        return catalog?.environments.first(where: { $0.rootfsName == root })?.name ?? "Linux"
    }
    var body: some View {
        // Minimal chrome: true black and one blue Done (font size is in Settings).
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("完成") { dismiss() }.font(.body.weight(.semibold)).foregroundColor(.accentColor)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            NativeController(controller: controller)
        }.background(Color.black.ignoresSafeArea())
         .onAppear { currentTerminalViewController = controller }
         .onDisappear {
             if currentTerminalViewController === controller { currentTerminalViewController = nil }
         }
    }
}

enum SetupAutoPresentation { static var shown = false }

struct CreateEnvironmentView: View {
    var create: (String) -> Void
    @State private var name = "Alpine Linux"
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
            Form {
                TextField("环境名称", text: $name)
                Text("来自已校验捆绑镜像的 Alpine 3.24.2 ARM64。计划支持 Debian 与 Ubuntu。")
                Button("创建环境") { create(name.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
            }.navigationTitle("新建环境").toolbar { Button("取消") { dismiss() } }
        }.navigationViewStyle(.stack)
    }
}

struct LauncherEditor: View {
    var save: (LinuxApplication) -> Void
    @State private var name = ""
    @State private var command = "/usr/bin/python3"
    @State private var arguments = "[]"
    @State private var directory = "/root"
    @State private var displayMode = LinuxDisplayMode.terminal
    @State private var environment = "{}"
    @State private var graphicsMode = ""
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Form {
            TextField("名称", text: $name)
            TextField("可执行文件的绝对路径", text: $command).autocorrectionDisabled().textInputAutocapitalization(.never)
            TextField("参数（JSON 数组）", text: $arguments).autocorrectionDisabled().textInputAutocapitalization(.never)
            Text("示例：[\"--version\"]。每个字符串为一个参数；不进行 shell 展开。").font(.caption)
            TextField("工作目录", text: $directory).autocorrectionDisabled().textInputAutocapitalization(.never)
            Picker("打开方式", selection: $displayMode) {
                Text("原生终端").tag(LinuxDisplayMode.terminal)
                Text("Linux GUI 查看器").tag(LinuxDisplayMode.application)
            }
            if displayMode == .application {
                TextField("Environment as JSON object", text: $environment).autocorrectionDisabled().textInputAutocapitalization(.never)
                Text("每个 GUI 会话都会设置 DISPLAY 与 Xauthority。启动 X11 应用前请先安装 GUI 支持。").font(.caption)
                Picker("渲染器", selection: $graphicsMode) {
                    Text("跟随设置默认").tag("")
                    Text("软件渲染（Mesa）").tag("software")
                    Text("GPU 常驻 Metal · 实验性").tag("mesa-metal-resident")
                    Text("Metal 验证 · 诊断").tag("mesa-metal-verify")
                }
                Text("「跟随设置默认」采用「设置 › 图形」中的配置。GPU 模式适用于 Debian、Fedora 与 Arch Linux ARM；不支持的绘制仍走软件渲染，无法启动的 GPU 模式会回退到软件渲染。").font(.caption)
            }
            Button("保存启动器") {
                do {
                    let args = try JSONDecoder().decode([String].self, from: Data(arguments.utf8))
                    var app = LinuxApplication(name: name, command: command, arguments: args, workingDirectory: directory)
                    app.displayMode = displayMode
                    if displayMode == .application {
                        app.environment = try JSONDecoder().decode([String: String].self, from: Data(environment.utf8))
                        var launchEnvironment = app.environment ?? [:]
                        // Empty: follow the session default chosen in Settings › Graphics.
                        launchEnvironment["LR_GUI_GPU_MODE"] = graphicsMode.isEmpty ? nil : graphicsMode
                        app.environment = launchEnvironment
                    }
                    try app.validate(); save(app); dismiss()
                } catch { self.error = error.localizedDescription }
            }
            if let error { Text(error).foregroundColor(.red) }
        }.navigationTitle("创建启动器")
    }
}

/// Curated applications with their real Debian package names. Status reflects recorded
/// test evidence only (docs/reports); nothing here is advertised beyond what was tested.
struct CatalogApplication: Identifiable {
    enum Evidence: String { case verified = "Verified on Mac", partial = "Partial", experimental = "实验性", untested = "Untested"
        var color: Color { switch self { case .verified: return .green; case .partial: return .orange; case .experimental: return .blue; case .untested: return .secondary } } }
    let package: String, name: String, executable: String, category: String, summary: String, evidence: Evidence, note: String
    var id: String { package }
    static let debian: [CatalogApplication] = [
        .init(package: "blender", name: "Blender", executable: "blender", category: "图形", summary: "3D 创作套件", evidence: .experimental, note: "可在 iPhone 15 Pro 上运行（首次启动需数分钟）。可尝试「设置 › 图形 › GPU 常驻 Metal」"),
        .init(package: "firefox-esr", name: "Firefox ESR", executable: "firefox-esr", category: "Internet", summary: "Web 浏览器", evidence: .experimental, note: "Multi-tab browsing passes on Mac; occasional shutdown abort inside Firefox. Software rendering."),
        .init(package: "geany", name: "Geany", executable: "geany", category: "Development", summary: "Lightweight IDE", evidence: .verified, note: "在自动化 Mac 套件中打开、编辑并保存"),
        .init(package: "mousepad", name: "Mousepad", executable: "mousepad", category: "Accessories", summary: "文本编辑器", evidence: .verified, note: ""),
        .init(package: "featherpad", name: "FeatherPad", executable: "featherpad", category: "Accessories", summary: "Qt 文本编辑器", evidence: .verified, note: ""),
        .init(package: "xfce4-terminal", name: "Xfce 终端", executable: "xfce4-terminal", category: "跟随系统", summary: "终端模拟器", evidence: .verified, note: ""),
        .init(package: "thunar", name: "Thunar", executable: "thunar", category: "跟随系统", summary: "文件管理器", evidence: .verified, note: ""),
        .init(package: "gnumeric", name: "Gnumeric", executable: "gnumeric", category: "Office", summary: "Spreadsheet", evidence: .verified, note: ""),
        .init(package: "abiword", name: "AbiWord", executable: "abiword", category: "Office", summary: "文字处理", evidence: .partial, note: "Starts and edits; quitting is not fully verified."),
        .init(package: "zathura", name: "Zathura", executable: "zathura", category: "Office", summary: "文档查看器", evidence: .verified, note: ""),
        .init(package: "qpdfview", name: "qpdfview", executable: "qpdfview", category: "Office", summary: "PDF viewer", evidence: .verified, note: ""),
        .init(package: "qalculate-qt", name: "Qalculate!", executable: "qalculate-qt", category: "Accessories", summary: "Calculator", evidence: .verified, note: ""),
        .init(package: "galculator", name: "Galculator", executable: "galculator", category: "Accessories", summary: "Calculator", evidence: .partial, note: "Works; closing the window is not fully verified."),
        .init(package: "ristretto", name: "Ristretto", executable: "ristretto", category: "图形", summary: "图片查看器", evidence: .partial, note: "Works; closing the window is not fully verified."),
        .init(package: "feh", name: "feh", executable: "feh", category: "图形", summary: "图片查看器", evidence: .verified, note: ""),
        .init(package: "libreoffice", name: "LibreOffice", executable: "libreoffice", category: "Office", summary: "办公套件", evidence: .untested, note: "Large install; not covered by automated tests yet."),
        .init(package: "gimp", name: "GIMP", executable: "gimp", category: "图形", summary: "图像编辑器", evidence: .untested, note: "尚未纳入自动化测试"),
        .init(package: "inkscape", name: "Inkscape", executable: "inkscape", category: "图形", summary: "矢量图形编辑器", evidence: .untested, note: "尚未纳入自动化测试"),
    ]
}
private struct CatalogRow: View {
    let item: CatalogApplication
    let installed: LinuxApplication?
    let enabled: Bool
    var install: () -> Void
    var launch: (LinuxApplication) -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) { Text(item.name).font(.headline); Text(item.evidence.rawValue).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2).foregroundColor(item.evidence.color).overlay(Capsule().stroke(item.evidence.color.opacity(0.6))) }
                Text(item.category + " · " + item.summary).font(.caption).foregroundColor(.secondary)
                if !item.note.isEmpty { Text(item.note).font(.caption2).foregroundColor(.secondary) }
            }
            Spacer()
            if let app = installed { Button("打开") { launch(app) }.buttonStyle(.borderedProminent) }
            else { Button("安装", action: install).buttonStyle(.bordered).disabled(!enabled) }
        }.padding(.vertical, 4).accessibilityElement(children: .combine)
    }
}
struct PackageView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    var run: (LinuxApplication) -> Void
    @State private var query = ""
    @State private var packages: [LinuxPackageRecord] = []
    @State private var previousResult = ""
    @State private var resultReadID: UUID?
    @State private var resultsVisible = false
    @State private var details = ""
    @State private var log = ""
    @State private var status = "未请求任何软件包操作"
    @State private var pendingOperation: String?
    @State private var showConfirmation = false
    @State private var error: String?
    @State private var share: ExportItem?
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var enabled: Bool { manager.active(environment) }
    private var apps: [LinuxApplication] { enabled ? manager.graphical : [] }
    private var support: URL { LRRuntimeBridge.exchangeURL(environment.rootfsName).appendingPathComponent(".linuxrunner/gui") }
    var body: some View {
        Form {
            Section("发行版") {
                Text(environment.distribution + " · " + environment.architecture)
                Text(enabled ? "操作使用当前运行环境的真实包管理器执行" : "选择此环境作为下次启动目标，然后重新打开 LinuxRunner").font(.caption)
                Text(status).font(.caption).textSelection(.enabled)
                if environment.distributionID == "steamos" { Text("Experimental SteamOS image: installed-package inspection is available. Repository updates and package changes are not enabled.").font(.caption) }
            }
            if environment.distributionID == "debian" {
                Section {
                    ForEach(CatalogApplication.debian.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.package.contains(query.lowercased()) }) { item in
                        CatalogRow(item: item, installed: apps.first { ($0.command as NSString).lastPathComponent == item.executable }, enabled: enabled,
                                   install: { query = item.package; confirm("install") }, launch: run)
                    }
                } header: { Text("应用目录") } footer: {
                    Text("已验证：通过 LinuxRunner 的 Mac 自动化测试。部分可用：可运行但有已知缺陷。实验性：测试中可运行但仍有未解决问题。未测试：暂无测试证据。安装使用 Linux 终端中的 Debian 包管理器。")
                }
            }
            Section("软件包") {
                Button("已安装软件包") { execute("installed") }
                Button("刷新软件源索引") { execute("update") }
                Button("可用更新") { execute("updates") }
                TextField("软件包名称或搜索词", text: $query).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("搜索") { execute("search") }.disabled(environment.distributionID == "steamos" || !PackageOperation.validName(query))
                Button("软件包详情") { execute("details") }.disabled(!PackageOperation.validName(query))
                Button("安装软件包") { confirm("install") }.disabled(environment.distributionID == "steamos" || !PackageOperation.validName(query))
                Button("查看软件包升级") { confirm("upgrade") }.disabled(environment.distributionID == "steamos" || !PackageOperation.validName(query))
                Button("查看移除", role: .destructive) { confirm("remove") }.disabled(environment.distributionID == "steamos" || !PackageOperation.validName(query))
                Text("输出、依赖方案与进度会在 Linux 终端中显示。移除操作需在该终端中确认。完成后关闭终端，再刷新已安装列表。配置过程中取消可能需要使用修复中心。").font(.caption)
            }.disabled(!enabled)
            if !packages.isEmpty {
                Section("软件包结果") {
                    ForEach(packages) { package in
                        Button { query = package.name; execute("details") } label: {
                            VStack(alignment: .leading) {
                                Text(package.name).font(.headline)
                                Text([package.version, package.architecture, package.status].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption)
                                if !package.summary.isEmpty { Text(package.summary).font(.caption) }
                            }
                        }.disabled(!enabled)
                    }
                }
            }
            if !details.isEmpty { Section("软件包详情") { Text(details).font(.caption).textSelection(.enabled) } }
            Section("已安装的图形应用") {
                Button("刷新应用") { loadApplications() }
                if manager.discovering { ProgressView("正在刷新应用…") }
                ForEach(apps) { app in Button("启动 " + app.name) { run(app) } }
                Text("从本环境的桌面条目检测；能检测到不代表一定兼容运行。没有桌面条目的程序请使用「创建启动器」。").font(.caption)
            }.disabled(!enabled)
            Section("修复中心") {
                Button("诊断软件包状态") { execute("diagnose") }
                Button("检查依赖") { execute("dependencies") }
                if environment.distributionID == "debian" { Button("Configure Interrupted Debian Packages") { confirm("configure") } }
                Button("检查 / 修复软件包状态") { confirm("repair") }.disabled(environment.distributionID == "steamos")
                Button("Reset GUI Sessions") { LRRuntimeBridge.resetGraphicalSessions(); manager.refresh() }
                Text("修复会运行原生维护脚本，并在 Linux 内保留一份包数据库元数据检查点。它不是完整快照，也不支持自动回滚。APT 依赖修复在更改软件包前会请求确认。安全诊断模式：修复前请先使用「诊断」与「检查依赖」。").font(.caption)
            }.disabled(!enabled)
            Section("诊断") {
                if !log.isEmpty { Text(log).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                Button("导出诊断报告") {
                    do { share = ExportItem(url: try LRRuntimeBridge.exportFullDiagnosticBundle()) } catch { self.error = error.localizedDescription }
                }
            }
            if let error { Text(error).foregroundColor(.red) }
        }.navigationTitle("Linux 应用管理器")
        .onAppear { resultsVisible = true; readResults(); loadApplications() }.onReceive(timer) { _ in readResults() }
        .onDisappear { resultsVisible = false; resultReadID = nil }
        .onChange(of: environment.rootfsName) { _ in
            resultReadID = nil; packages = []; details = ""; log = ""; previousResult = ""
            status = "未请求任何软件包操作"; readResults(); loadApplications()
        }
        .confirmationDialog("确认软件包操作", isPresented: $showConfirmation, titleVisibility: .visible) {
            Button("在 Linux 终端中继续") { if let operation = pendingOperation { execute(operation) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(pendingOperation == "install" ? "Install \(query) and its dependencies into \(environment.name)? Arch also synchronizes and upgrades the system to keep rolling dependencies consistent, with a separate pacman confirmation in the terminal." : pendingOperation == "upgrade" ? "Review an upgrade of \(query) and its dependencies. Arch requires a consistent system upgrade and shows that transaction in pacman before confirmation; Debian, Fedora and Alpine upgrade the named package." : pendingOperation == "remove" ? "Review removal of \(query) in \(environment.name). The terminal will list affected packages and ask before removing them. No purge or autoremove is requested." : environment.distributionID == "fedora" ? "Recheck the Fedora RPM database and dependencies. This check reports remaining inconsistencies; it does not automatically reconstruct the database or replace packages." : "Run package configuration/repair in \(environment.name). Maintainer scripts may update system configuration. A metadata checkpoint is saved first; this does not restore arbitrary filesystem changes.")
        }
        .sheet(item: $share) { ShareView(item: $0) }
    }
    private func confirm(_ operation: String) { pendingOperation = operation; showConfirmation = true }
    private func execute(_ operation: String) {
        do {
            guard enabled, LRRuntimeBridge.activeRootName() == environment.rootfsName else { throw EnvironmentError.invalidMetadata }
            _ = try LRRuntimeBridge.prepareApplicationSupport()
            let command = try PackageOperation.command(operation, value: query)
            LRRuntimeBridge.logCategory("PACKAGE", event: "operation=\(operation) root=\(environment.rootfsName) requested")
            run(LinuxApplication(name: "Package " + operation, command: command[0], arguments: Array(command.dropFirst()), workingDirectory: "/root"))
        } catch { self.error = error.localizedDescription }
    }
    private func loadApplications() {
        // Reuse the root-scoped asynchronous discovery shared by the library.
        // Do not rescan guest desktop files/icons on the UI thread here.
        manager.refresh()
    }
    private func readResults() {
        guard resultsVisible && resultReadID == nil else { return }
        let request = UUID(), folder = support
        resultReadID = request
        DispatchQueue.global(qos: .utility).async {
            func read(_ name: String, _ bytes: UInt) -> String {
                LRRuntimeBridge.boundedDiagnosticTail(folder.appendingPathComponent(name), maxBytes: bytes)
            }
            let records = LinuxPackageRecord.parse(read("package-state.tsv", 262144))
            let detailText = read("package-details.txt", 16384)
            let logText = LRRuntimeBridge.redactDiagnosticText(read("package-operation.log", 8192), application: false)
            let code = read("package-result", 128).trimmingCharacters(in: .whitespacesAndNewlines)
            #if targetEnvironment(simulator)
            NotificationCenter.default.post(name: Notification.Name("LRSimulatorPackageResultRead"), object: nil, userInfo: ["mainThread": Thread.isMainThread, "records": records.count])
            #endif
            DispatchQueue.main.async {
                // Closing the screen or changing its environment invalidates
                // old reads; they cannot publish results into another view.
                guard resultReadID == request else { return }
                resultReadID = nil; packages = records; details = detailText; log = logText
                if code != previousResult { previousResult = code; if code == "0" { loadApplications() } }
                if code == "running" { status = "Operation running or interrupted; inspect terminal / Diagnose Package State." }
                else if !code.isEmpty { status = code == "0" ? "Last package operation completed (exit 0)" : "Last operation failed (exit \(code)); inspect logs and Repair Center." }
            }
        }
    }
}

struct ExportItem: Identifiable { let id = UUID(); let url: URL }
struct ShareView: UIViewControllerRepresentable {
    let item: ExportItem
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [item.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in LRRuntimeBridge.deleteExport(item.url) }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// One entry point reuses both the guarded exchange and existing Files bookmarks.
private struct FileSharingView: View {
    let environment: LinuxEnvironment?
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    @State private var folders: [[String: String]] = LRRuntimeBridge.sharedFolders()
    @State private var picking = false
    @State private var message: String?
    @State private var pendingRemoval: [String: String]?
    @State private var checks: [String: String] = [:]
    @State private var checking: String?
    @Environment(\.openURL) private var openURL
    private static let appFolderKey = "\u{1}app"

    /// One line from a check: whether Linux and iOS read, wrote and saw the same files.
    private func verdict(_ summary: String) -> (ok: Bool, text: String) {
        if summary.contains("未运行") { return (false, "启动 Linux 以检查") }
        let failed = summary.contains("=failed") || summary.contains("=NO") || summary.contains("未完成") || summary.contains("exists=0")
        return failed ? (false, "发现问题，详见信息") : (true, "读写与重命名双向同步")
    }
    private func checkButton(_ key: String, run: @escaping (@escaping (String) -> Void) -> Void) -> some View {
        Button {
            checking = key
            run { summary in checks[key] = summary; checking = nil }
        } label: {
            Label(checking == key ? "Checking…" : "Check", systemImage: "checkmark.shield")
        }
        .disabled(checking != nil || !LRRuntimeBridge.isRunning())
    }
    @ViewBuilder private func result(_ key: String) -> some View {
        if let summary = checks[key] {
            let v = verdict(summary)
            Label(v.text, systemImage: v.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").font(.footnote.weight(.medium)).foregroundColor(v.ok ? .green : .orange)
            if !v.ok { LRMoreInfo(title: "详情") { Text(summary).font(.caption.monospaced()).textSelection(.enabled) } }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let environment {
                    // The app's own shared folder, visible in the Files app and in Linux.
                    let iosURL = LRRuntimeBridge.sharedExchangeURL(environment.rootfsName)
                    LRCard(title: "LinuxRunner 共享", symbol: "folder.fill", colors: [.cyan, .blue], value: LRRuntimeBridge.isRunning() ? "Mounted" : "Linux 运行时") {
                        VStack(alignment: .leading, spacing: 8) {
                            Label { Text("/mnt/LinuxRunnerShared  ·  ~/Shared").font(.caption.monospaced()).textSelection(.enabled) } icon: { Image(systemName: "terminal") }
                            Label { Text("文件 › 我的 iPhone › LinuxRunner › 共享 › \(environment.rootfsName)").font(.caption).textSelection(.enabled) } icon: { Image(systemName: "folder") }
                        }.foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button {
                                try? FileManager.default.createDirectory(at: iosURL, withIntermediateDirectories: true)
                                if let url = URL(string: "shareddocuments://" + iosURL.path) { openURL(url) }
                            } label: { Label("文件", systemImage: "arrow.up.forward.app").lineLimit(1) }
                            .accessibilityLabel("在「文件」中打开")
                            .buttonStyle(.borderedProminent)
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) { Label("浏览", systemImage: "list.bullet") }
                                .buttonStyle(.bordered)
                            checkButton(Self.appFolderKey) { done in LRRuntimeBridge.checkAppSharedFolder(done) }.buttonStyle(.bordered)
                        }.font(.subheadline.weight(.semibold)).controlSize(.small)
                        result(Self.appFolderKey)
                    }
                } else {
                    LRCard(title: "LinuxRunner 共享", symbol: "folder.fill", colors: [.cyan, .blue]) {
                        Text("请先安装或选择一个 Linux 环境。").font(.subheadline).foregroundStyle(.secondary)
                    }
                }

                // Folders from the Files app: iCloud Drive, On My iPhone, USB drives, servers.
                LRCard(title: "来自「文件」的文件夹", symbol: "externaldrive.fill.badge.plus", colors: [.orange, .pink], value: folders.isEmpty ? nil : "\(folders.count)") {
                    if folders.isEmpty {
                        Text("链接「文件」应用中的任意文件夹（iCloud 云盘、U 盘、服务器）。Linux 中可通过 /mnt/<名称> 访问。").font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(folders, id: \.self) { folder in
                        let name = folder["name"] ?? "", available = folder["available"] == "yes"
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                Image(systemName: available ? "folder.fill" : "exclamationmark.triangle.fill").foregroundColor(available ? .accentColor : .orange)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder["displayName"] ?? name).font(.subheadline.weight(.semibold))
                                    Text(folder["mountPoint"] ?? "").font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                Spacer()
                                LRStatusPill(text: available ? "Linked" : "Unavailable", color: available ? .green : .orange)
                            }
                            if !available { Text("文件夹已移动、断开或访问被撤销。请重新连接，或移除后重新添加。").font(.caption).foregroundStyle(.orange) }
                            HStack(spacing: 10) {
                                checkButton(name) { done in LRRuntimeBridge.checkSharedFolder(name, completion: done) }
                                Button(role: .destructive) { pendingRemoval = folder } label: { Label("移除", systemImage: "minus.circle") }
                            }.buttonStyle(.bordered).controlSize(.small).font(.caption.weight(.semibold))
                            result(name)
                        }
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
                    }
                    Button { picking = true } label: { Label("添加文件夹…", systemImage: "folder.badge.plus").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent).disabled(!LRRuntimeBridge.isRunning())
                    if !LRRuntimeBridge.isRunning() { Text("请先启动 Linux 再添加文件夹。").font(.caption).foregroundStyle(.secondary) }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                    LRMoreInfo { Text("Linux 程序可在 iOS「文件」允许的范围内读写该文件夹；新建文件归属默认 Linux 用户。iCloud 文件会在打开时下载。移除链接不会删除文件。") }
                }

                if let environment {
                    LRCard(title: "导入与导出", symbol: "arrow.up.arrow.down", colors: [.green, .mint]) {
                        VStack(spacing: 6) {
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) {
                                LRNavRow(title: "导入文件", subtitle: "将 iOS 中的文件复制到 Linux", symbol: "square.and.arrow.down", colors: [.blue, .cyan])
                            }
                            Divider()
                            NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share)) {
                                LRNavRow(title: "导出文件", subtitle: "将 Linux 文件或文件夹（ZIP）保存到「文件」", symbol: "square.and.arrow.up", colors: [.purple, .indigo])
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("文件共享").navigationBarTitleDisplayMode(.inline)
        .onAppear { folders = LRRuntimeBridge.sharedFolders() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do { try LRRuntimeBridge.addSharedFolder(url); folders = LRRuntimeBridge.sharedFolders(); message = "Linked at " + (folders.first { $0["path"] == url.path }?["mountPoint"] ?? "/mnt") + "." }
                catch { message = error.localizedDescription }
            case .failure(let error): message = error.localizedDescription
            }
        }
        .alert("移除已链接文件夹？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("取消", role: .cancel) { pendingRemoval = nil }
            Button("移除", role: .destructive) { if let name = pendingRemoval?["name"] { LRRuntimeBridge.removeSharedFolder(name) }; pendingRemoval = nil; folders = LRRuntimeBridge.sharedFolders() }
        } message: { Text("Linux programs lose access to \(pendingRemoval?["mountPoint"] ?? "this folder"). The files themselves are not deleted.") }
    }
}
private struct DesktopFileSharingDestination: View {
    @StateObject private var manager = EnvironmentManager()
    @State private var share: ExportItem?
    var body: some View { FileSharingView(environment: manager.environments.first { $0.rootfsName == LRRuntimeBridge.activeRootName() }, manager: manager, share: $share).sheet(item: $share) { ShareView(item: $0) } }
}

private struct SharedFileEntry: Identifiable {
    let name: String
    let directory: Bool
    let bytes: Int64
    var id: String { name }
}
private struct SaveToFilesPicker: UIViewControllerRepresentable {
    let url: URL
    let complete: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(complete) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let complete: () -> Void
        init(_ complete: @escaping () -> Void) { self.complete = complete }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete() }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { complete() }
    }
}
struct ExchangeFilesView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    let relative: String
    @State private var entries: [SharedFileEntry] = []
    @State private var importer = false
    @State private var creatingFolder = false
    @State private var folderName = ""
    @State private var failure: String?
    @State private var operation: LRTransferControl?
    @State private var progress: [String: NSNumber] = [:]
    @State private var save: ExportItem?
    @State private var snapshot: URL?
    @State private var selected: SharedFileEntry?
    private let tick = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()
    init(environment: LinuxEnvironment, manager: EnvironmentManager, share: Binding<ExportItem?>, relative: String = "") {
        self.environment = environment; self.manager = manager; _share = share; self.relative = relative
    }
    private var guestPath: String { "/mnt/LinuxRunnerShared" + (relative.isEmpty ? "" : "/" + relative) }
    private func refresh() {
        Task.detached {
            do {
                let records = try LRRuntimeBridge.sharedEntries(relative, root: environment.rootfsName)
                let values = records.compactMap { item -> SharedFileEntry? in
                    guard let record = item as? [String: Any], let name = record["name"] as? String else { return nil }
                    return SharedFileEntry(name: name, directory: record["directory"] as? Bool == true, bytes: (record["bytes"] as? NSNumber)?.int64Value ?? 0)
                }
                await MainActor.run { entries = values }
            } catch { await MainActor.run { failure = error.localizedDescription } }
        }
    }
    private func export(_ entry: SharedFileEntry) {
        guard !manager.busy else { return }; let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
        Task.detached {
            do {
                let url = try LRRuntimeBridge.exportSharedItem(entry.name, relative: relative, root: environment.rootfsName, control: control)
                await MainActor.run { snapshot = url; save = ExportItem(url: url) }
            } catch { await MainActor.run { failure = error.localizedDescription } }
            await MainActor.run { operation = nil; manager.busy = false; refresh() }
        }
    }
    private func imported(_ result: Result<URL, Error>) {
        do {
            let source = try result.get(); let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
            Task.detached {
                do { try LRRuntimeBridge.importSharedFile(source, relative: relative, root: environment.rootfsName, control: control) }
                catch { await MainActor.run { failure = error.localizedDescription } }
                await MainActor.run { operation = nil; manager.busy = false; refresh() }
            }
        } catch { failure = error.localizedDescription }
    }
    var body: some View {
        List {
            Section("Linux 中的目标位置") {
                Text(guestPath).font(.system(.subheadline, design: .monospaced)).textSelection(.enabled)
                Text("若名称未被占用，所选 Linux 用户还会获得 ~/Shared。在 iOS「文件」中：我的 iPhone/iPad → LinuxRunner → 共享 → \(environment.rootfsName)。每个环境各有独立文件夹。").font(.caption).foregroundColor(.secondary)
                Button("导入文件到此处") { importer = true }.disabled(manager.busy)
                Button("新建文件夹") { folderName = ""; creatingFolder = true }.disabled(manager.busy)
                if let operation {
                    let bytes = progress["bytes"]?.int64Value ?? 0, total = progress["total"]?.int64Value ?? 0
                    if total > 0 { ProgressView(value: Double(bytes), total: Double(total)) }
                    Text("已传输 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))").font(.caption)
                    Button("取消传输", role: .cancel) { operation.cancel() }
                }
                if let failure { Text(failure).font(.footnote).foregroundColor(.orange).textSelection(.enabled) }
            }
            Section("文件") {
                ForEach(entries) { entry in
                    if entry.directory {
                        NavigationLink(destination: ExchangeFilesView(environment: environment, manager: manager, share: $share, relative: relative.isEmpty ? entry.name : relative + "/" + entry.name)) {
                            Label(entry.name, systemImage: "folder")
                        }.contextMenu { Button("将文件夹导出为 ZIP") { export(entry) } }
                    } else {
                        Button { selected = entry } label: {
                            HStack { Label(entry.name, systemImage: "doc"); Spacer(); Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)).font(.caption).foregroundColor(.secondary) }
                        }.disabled(manager.busy)
                    }
                }
                if entries.isEmpty { Text("此文件夹中没有可见文件。").foregroundColor(.secondary) }
            }
            if !relative.isEmpty { Section { Button("将此文件夹导出为 ZIP") { let leaf = (relative as NSString).lastPathComponent; exportParent(leaf) }.disabled(manager.busy) } }
            if relative.isEmpty {
                Section("已有文件") { NavigationLink("旧版下载交换区", destination: LegacyExchangeFilesView(environment: environment, manager: manager, share: $share)) }
            }
            Section { Text("传输支持最大 512 MiB 的流式数据，保留已有文件名。导出目录会生成 ZIP；链接与特殊文件会被拒绝。若某文件正被其他应用编辑，请先保存更改再导出。").font(.caption).foregroundColor(.secondary) }
        }.navigationTitle(relative.isEmpty ? "共享文件" : (relative as NSString).lastPathComponent)
            .onAppear(perform: refresh).toolbar { Button("刷新", action: refresh) }
            .onReceive(tick) { _ in if let operation { progress = operation.snapshot() as? [String: NSNumber] ?? [:] } }
            .fileImporter(isPresented: $importer, allowedContentTypes: [.data], onCompletion: imported)
            .sheet(item: $save, onDismiss: { if let snapshot { LRRuntimeBridge.deleteExport(snapshot) }; snapshot = nil }) { item in SaveToFilesPicker(url: item.url) { save = nil } }
            .confirmationDialog("导出文件", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
                if let selected { Button("保存到「文件」…") { export(selected); self.selected = nil } }
                Button("取消", role: .cancel) { selected = nil }
            }
            .alert("新建文件夹", isPresented: $creatingFolder) {
                TextField("文件夹名称", text: $folderName).autocorrectionDisabled().textInputAutocapitalization(.never)
                Button("取消", role: .cancel) { }
                Button("创建") { do { try LRRuntimeBridge.createSharedDirectory(folderName, relative: relative, root: environment.rootfsName); refresh() } catch { failure = error.localizedDescription } }
            }
    }
    private func exportParent(_ leaf: String) {
        // The current directory is explicitly selected, but the native archive
        // API still opens it fd-relative to its parent and refuses symbolic links.
        guard !manager.busy else { return }; let parent = (relative as NSString).deletingLastPathComponent
        let control = LRTransferControl(); operation = control; manager.busy = true; failure = nil
        Task.detached {
            do { let url = try LRRuntimeBridge.exportSharedItem(leaf, relative: parent == "." ? "" : parent, root: environment.rootfsName, control: control); await MainActor.run { snapshot = url; save = ExportItem(url: url) } }
            catch { await MainActor.run { failure = error.localizedDescription } }
            await MainActor.run { operation = nil; manager.busy = false }
        }
    }
}

private struct LegacyExchangeFilesView: View {
    let environment: LinuxEnvironment
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    @State private var leaves: [String] = []
    @State private var importer = false
    var body: some View {
        List {
            Section {
                Text("共享文件夹：/home/mobile/Downloads").font(.subheadline).textSelection(.enabled)
                Text("在 Linux 中将文件复制到此处即可导出。导入支持最大 512 MiB 的普通文件，保留已有文件名。").font(.caption)
                Button("导入文件") { importer = true }.disabled(manager.busy)
            }
            Section("文件 — 轻触以导出") {
                ForEach(leaves, id: \.self) { leaf in
                    Button(leaf) {
                        manager.busy = true
                        Task.detached {
                            do {
                                let url = try LRRuntimeBridge.exportFile(leaf, root: environment.rootfsName)
                                await MainActor.run { share = ExportItem(url: url) }
                            } catch { await MainActor.run { manager.error = error.localizedDescription } }
                            await MainActor.run { manager.busy = false }
                        }
                    }.disabled(manager.busy)
                }
                if leaves.isEmpty { Text("共享文件夹中没有文件。").foregroundColor(.secondary) }
            }
        }.navigationTitle("文件")
         .onAppear(perform: refresh)
         .toolbar { Button("刷新", action: refresh) }
         .fileImporter(isPresented: $importer, allowedContentTypes: [.data]) { result in
             do {
                 let source = try result.get()
                 manager.busy = true
                 Task.detached {
                     do { try LRRuntimeBridge.importFile(source, root: environment.rootfsName) }
                     catch { await MainActor.run { manager.error = error.localizedDescription } }
                     await MainActor.run { manager.busy = false; refresh(); manager.refresh() }
                 }
             } catch { manager.error = error.localizedDescription }
         }
    }
    private func refresh() {
        leaves = ((try? FileManager.default.contentsOfDirectory(at: LRRuntimeBridge.exchangeURL(environment.rootfsName), includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? []).filter {
            guard !$0.lastPathComponent.hasPrefix("."), let info = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return info.isRegularFile == true && info.isSymbolicLink != true
        }.map(\.lastPathComponent).sorted()
    }
}

struct DiagnosticsView: View {
    @ObservedObject var manager: EnvironmentManager
    @Binding var share: ExportItem?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationView {
            List {
                Section("运行时") {
                    Text("App: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))")
                    Text("Source: \(Bundle.main.infoDictionary?["LinuxRunnerSourceCommit"] as? String ?? "unknown") · iSH-derived runtime")
                    Text("Guest：ARM64 · " + ((LRRuntimeBridge.jitStatusReport() as? [String: Any])?["state"] as? String ?? "解释器运行中"))
                    Text("Host：\(UIDevice.current.systemName) \(UIDevice.current.systemVersion) · ARM64")
                    Text(LRRuntimeBridge.runtimeStatus())
                    ForEach(manager.environments.filter(manager.active)) { env in
                        Text("\(env.distribution) \(env.rootfsVersion) · \(manager.size(env))")
                    }
                }
                Section("诊断") {
                    Text("类别：EXEC、SYSCALL、FS、MEMORY、SIGNAL、NETWORK、LOADER、UI。此导出包含应用事件与指令错误元数据。详细系统调用跟踪属于开发者构建选项。").font(.caption)
                    Button("导出诊断") {
                        do {
                            let url = try LRRuntimeBridge.exportLogs()
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { share = ExportItem(url: url) }
                        } catch { manager.error = error.localizedDescription }
                    }
                    ForEach(Array(manager.logs.enumerated()), id: \.offset) { _, line in Text(line).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                }
            }.navigationTitle("诊断").toolbar { Button("完成") { dismiss() } }
        }.navigationViewStyle(.stack)
    }
}

struct DeveloperDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [[String: Any]] = []
    @State private var health: [String: Any] = [:]
    @State private var search = ""
    @State private var category = "全部"
    @State private var severity = "全部"
    @State private var pid = ""
    @State private var syscall = ""
    @State private var level = UserDefaults.standard.object(forKey: "DiagnosticLevel") == nil ? 2 : UserDefaults.standard.integer(forKey: "DiagnosticLevel")
    @State private var retention = UserDefaults.standard.object(forKey: "DiagnosticRetention") == nil ? 4 : UserDefaults.standard.integer(forKey: "DiagnosticRetention")
    @State private var share: ExportItem?
    @State private var failure: String?
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var filtered: [[String: Any]] { entries.filter { entry in
        (category == "All" || entry["category"] as? String == category) &&
        (severity == "All" || entry["level"] as? String == severity) &&
        (pid.isEmpty || (entry["pid"] as? Int) == Int(pid) || (entry["tid"] as? Int) == Int(pid)) &&
        (search.isEmpty || String(describing: entry["message"] ?? "").localizedCaseInsensitiveContains(search))
    } }
    var body: some View {
        NavigationView {
            List {
                Section("运行状态") { ForEach(health.keys.sorted(), id: \.self) { key in HStack { Text(key); Spacer(); Text(String(describing: health[key] ?? "unavailable")).foregroundColor(.secondary).textSelection(.enabled) } } }
                Section("日志") {
                    Picker("级别", selection: $level) { ForEach(DiagnosticLevel.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) } }
                    Text("TRACE 会记录所有成功调用，开销较大。日志按 1 MiB 轮转。").font(.caption)
                    Stepper("历史日志文件：\(retention)", value: $retention, in: 1...16).onChange(of: retention) { value in DiagnosticCenter.setRetention(value) }
                    TextField("Guest PID/TID（可选）", text: $pid).keyboardType(.numberPad)
                    TextField("系统调用号（可选）", text: $syscall).keyboardType(.numberPad)
                    Button("应用跟踪过滤条件") { LRRuntimeBridge.configureDiagnostics(Int32(level), process: Int32(pid) ?? -1, syscall: Int32(syscall) ?? -1, errorsOnly: level < 4) }
                }
                Section("实时日志") {
                    Picker("类别", selection: $category) { Text("全部").tag("全部"); ForEach(Array(Set(entries.compactMap { $0["category"] as? String })).sorted(), id: \.self) { Text($0).tag($0) } }
                    Picker("严重级别", selection: $severity) { Text("全部").tag("全部"); ForEach(DiagnosticLevel.allCases, id: \.rawValue) { Text($0.label).tag($0.label) } }
                    TextField("搜索消息", text: $search)
                    ForEach(Array(filtered.enumerated()), id: \.offset) { _, entry in
                        VStack(alignment: .leading) {
                            Text("\(entry["level"] ?? "") · \(entry["category"] ?? "") · PID \(entry["pid"] ?? 0)").font(.caption).foregroundColor(.secondary)
                            Text(entry["message"] as? String ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
                Section {
                    Button("复制已过滤日志") { UIPasteboard.general.string = filtered.map { String(describing: $0["message"] ?? "") }.joined(separator: "\n") }
                    Button("导出完整诊断包") {
                        Task.detached {
                            do { let url = try LRRuntimeBridge.exportFullDiagnosticBundle(); await MainActor.run { share = ExportItem(url: url) } }
                            catch { await MainActor.run { failure = error.localizedDescription } }
                        }
                    }
                    Text("导出内容包括脱敏诊断记录与近期显示日志。不包含浏览器配置、Cookie、密钥、输入内容及任意应用输出。").font(.caption)
                    if let failure { Text(failure).foregroundColor(.red) }
                }
            }.navigationTitle("开发者诊断").toolbar { Button("完成") { dismiss() } }
        }.navigationViewStyle(.stack).onAppear(perform: refresh).onReceive(tick) { _ in refresh() }.sheet(item: $share) { ShareView(item: $0) }
    }
    private func refresh() { entries = LRRuntimeBridge.diagnosticEntries().compactMap { $0 as? [String: Any] }; health = LRRuntimeBridge.healthSummary() as? [String: Any] ?? [:] }
}

struct StorageManagementView: View {
    let environments: [LinuxEnvironment]
    @State private var usage: [String: Int64] = [:]
    @State private var free: Int64?
    @State private var cleaning = false
    var body: some View {
        List {
            Section("持久存储") { ForEach(usage.keys.sorted(), id: \.self) { key in HStack { Text(key); Spacer(); Text(ByteCountFormatter.string(fromByteCount: usage[key] ?? 0, countStyle: .file)) } } }
            Section { if let free { Text("主机可用：\(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))") }
                Button("清理临时文件") { cleaning = true }
                Text("仅移除 LinuxRunner 未使用的安装暂存文件。用户文件、环境、软件包与浏览器配置会保留。").font(.caption)
            }
        }.navigationTitle("存储").onAppear(perform: measure)
        .confirmationDialog("移除未使用的临时安装文件？", isPresented: $cleaning) { Button("清理临时文件") {
            let staging = LRRuntimeBridge.managedStorageURL().appendingPathComponent("installer-temporary")
            // Installer creates this namespace exclusively; no rootfs/exchange paths.
            if !UserDefaults.standard.bool(forKey: "InstallerActive") { try? FileManager.default.removeItem(at: staging) }
            measure()
        } }
    }
    private func measure() {
        let items = environments
        Task.detached(priority: .utility) {
            var values: [String: Int64] = [:]
            for e in items { values["\(e.name) rootfs"] = StorageUsage.bytes(LRRuntimeBridge.rootURL(e.rootfsName)); values["\(e.name) shared files"] = StorageUsage.bytes(LRRuntimeBridge.exchangeURL(e.rootfsName)); values["\(e.name) package cache (part of rootfs)"] = StorageUsage.bytes(LRRuntimeBridge.rootURL(e.rootfsName).appendingPathComponent("data/var/cache")) }
            let base = LRRuntimeBridge.managedStorageURL()
            values["诊断"] = StorageUsage.bytes(base.deletingLastPathComponent().appendingPathComponent("LinuxRunnerDiagnostics"))
            values["安装下载"] = StorageUsage.bytes(base.appendingPathComponent("downloads"))
            values["安装暂存"] = StorageUsage.bytes(base.appendingPathComponent("installer-temporary"))
            values["持久容器总大小"] = StorageUsage.bytes(base)
            values["内置应用"] = StorageUsage.bytes(Bundle.main.bundleURL)
            let available = try? base.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            await MainActor.run { usage = values; free = available }
        }
    }
}

/// User-facing JIT state, derived only from the runtime's report (which is
/// "JIT Active" only after generated code ran and guest code was installed).
struct JITPresentation {
    enum State { case off, setupRequired, available, activating, active, unavailable, failed
        var title: String {
            switch self {
            case .off: return "Off"
            case .setupRequired: return "Setup Required"
            case .available: return "Available"
            case .activating: return "Activating"
            case .active: return "Active"
            case .unavailable: return "Unavailable"
            case .failed: return "Failed"
            }
        }
        var symbol: String {
            switch self {
            case .active: return "bolt.fill"
            case .available, .activating: return "bolt"
            case .setupRequired: return "wrench.and.screwdriver.fill"
            case .unavailable, .failed: return "exclamationmark.triangle.fill"
            case .off: return "cpu"
            }
        }
        var colors: [Color] {
            switch self {
            case .active: return [.yellow, .orange]
            case .available, .activating: return [.blue, .indigo]
            case .setupRequired: return [.gray, .blue]
            case .unavailable, .failed: return [.orange, .red]
            case .off: return [.gray, .secondary]
            }
        }
    }
    let report: [String: Any]
    var activating = false
    var state: State {
        guard report["compiled"] as? Bool ?? false else { return .unavailable }
        switch report["state"] as? String {
        case "JIT Active", "JIT Initializing": return .active
        case "JIT Failed": return .failed
        case "JIT Unavailable": return activating ? .activating : .unavailable
        case "JIT Available": return activating ? .activating : .available
        case "Interpreter Active": return .off
        default: return activating ? .activating : .setupRequired
        }
    }
}

struct ExecutionEngineView: View {
    @State private var confirmJITRetry = false
    @State private var status = LRRuntimeBridge.executionBackendStatus() as? [String: Any] ?? [:]
    @State private var report = LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]
    @State private var mode = LRRuntimeBridge.executionMode()
    private let ticker = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    @State private var requested = false
    @State private var message: String?
    @State private var copied = false
    @ObservedObject private var builtIn = BuiltInJIT.shared
    @ObservedObject private var pairing = OnDevicePairing.shared
    @State private var importingPairing = false
    private var builtInReady: Bool { BuiltInJIT.unavailableReason == nil && builtIn.hasPairingFile }
    private var compiled: Bool { status["compiled"] as? Bool ?? false }
    private var active: Bool { (status["active"] as? String) == "jit" }
    private var presentation: JITPresentation { JITPresentation(report: report, activating: requested || builtIn.busy == "Enabling") }
    private var stikDebugInstalled: Bool { URL(string: "stikdebug://").map(UIApplication.shared.canOpenURL) ?? false }
    private var vpnInstalled: Bool { URL(string: "localdevvpn://").map(UIApplication.shared.canOpenURL) ?? false }
    private var debugger: Bool { report["debugger"] as? Bool ?? false }
    private var txm: Bool { report["txm"] as? Bool ?? false }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                hero
                if compiled {
                    if presentation.state != .active { activationCard }
                    builtInCard
                    if !builtInReady && (presentation.state == .setupRequired || presentation.state == .unavailable || presentation.state == .failed) { setupCard }
                    modeCard
                    detailsCard
                } else {
                    infoCard("This build is interpreter-only. The JIT-capable LinuxRunner build adds activation here; the interpreter remains available there too.")
                }
                compatibilityCard
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
            .animation(.easeOut(duration: 0.2), value: presentation.state.title)
            .animation(.spring(response: 0.35, dampingFraction: 0.85), value: pairing.phase)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("JIT").navigationBarTitleDisplayMode(.inline)
        .alert("重试激活 JIT？", isPresented: $confirmJITRetry) {
            Button("取消", role: .cancel) { }
            Button("重试 JIT") { activate(retryQuarantined: true) }
        } message: {
            Text("上一次激活在验证前结束。请先保存 Linux 中的工作：再次尝试可能会关闭 LinuxRunner。此操作会针对当前 iOS 版本重试一次该方法；若再次失败，自动重试仍会被阻止。")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if requested { activateWhenAttached() } else { refresh() }
        }
        .onReceive(ticker) { _ in refresh() }
        .fileImporter(isPresented: $importingPairing, allowedContentTypes: [.propertyList, .xml, .data]) { result in
            switch result {
            case .success(let url):
                do { try builtIn.importPairing(from: url) } catch { builtIn.lastOK = false; builtIn.lastMessage = error.localizedDescription }
            case .failure(let error): builtIn.lastOK = false; builtIn.lastMessage = error.localizedDescription
            }
        }
    }

    // MARK: Cards

    private var hero: some View {
        let state = presentation.state
        return VStack(spacing: 10) {
            LRIconTile(symbol: state.symbol, colors: state.colors, size: 60)
            Text(state == .active ? "JIT Active" : "JIT \(state.title)").font(.title3.weight(.semibold))
            Text(heroDetail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if compiled {
                HStack(spacing: 20) {
                    metric("Running", active ? "JIT" : "解释器")
                    metric("Debugger", debugger ? "Attached" : "无")
                    metric("Translated", "\((report["blocks"] as? NSNumber)?.uint64Value ?? 0)")
                }.padding(.top, 4)
            }
        }
        .padding(20).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
    private var heroDetail: String {
        switch presentation.state {
        case .active: return (report["state"] as? String) == "JIT Initializing"
            ? "The code region is verified. Guest code is translated as soon as Linux runs." : "LinuxRunner runs translated ARM64 code; code it cannot translate stays on the interpreter."
        case .available: return "A debugger is attached. Tap Activate JIT to verify and start it."
        case .activating: return builtIn.busy != nil ? "Enabling JIT inside LinuxRunner…" : "Waiting for StikDebug. Return to LinuxRunner when it says JIT was enabled."
        case .setupRequired: return builtInReady ? "Ready to enable. Connect LocalDevVPN, then tap Enable JIT." : "JIT 需要一次性设置：配对文件与 LocalDevVPN。在此期间解释器仍可正常工作。"
        case .unavailable: return "JIT could not be enabled. The interpreter is running."
        case .failed: return "A previous activation ended LinuxRunner, so automatic attempts are paused."
        case .off: return "The interpreter is selected. Choose Automatic below to use the JIT when iOS allows it."
        }
    }
    private func metric(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) { Text(label).font(.caption).foregroundStyle(.secondary); Text(value).font(.subheadline.weight(.semibold).monospacedDigit()) }
    }

    private var activationCard: some View {
        card("Activate", symbol: "bolt.circle.fill", colors: [.yellow, .orange]) {
            if builtInReady {
                Button { enableBuiltIn() } label: {
                    HStack(spacing: 8) {
                        if builtIn.busy != nil { ProgressView().tint(.white) }
                        Label(builtIn.busy == "Enabling" ? "Enabling…" : "Enable JIT", systemImage: "bolt.fill").font(.body.weight(.semibold))
                    }.frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent).tint(.orange)
                .disabled(builtIn.busy != nil)
                if stikDebugInstalled { Button("Use StikDebug Instead") { requestAttachment() }.font(.footnote).frame(maxWidth: .infinity) }
            } else {
                Button { requestAttachment() } label: {
                    Label(debugger ? "Activate JIT" : "使用 StikDebug 激活", systemImage: "bolt.fill").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent).tint(.orange)
                .disabled(presentation.state == .activating)
            }
            Button("Check Again") {
                if report["activationQuarantined"] as? Bool == true { confirmJITRetry = true } else { activate() }
            }
            .frame(maxWidth: .infinity)
            if let message { Label(message, systemImage: "info.circle").font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            Text(txm
                 ? "此设备需要 StikDebug 的 universal.js 脚本。LinuxRunner 会向 StikDebug 请求该脚本，并在 StikDebug 保持附加期间准备其代码区。"
                 : "StikDebug attaches to LinuxRunner and detaches; LinuxRunner then checks that iOS allows its code region.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var builtInCard: some View {
        card("Built-in JIT", symbol: "bolt.badge.checkmark.fill", colors: [.orange, .pink]) {
            if let reason = BuiltInJIT.unavailableReason {
                Text(reason).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("在 LinuxRunner 内部启用 JIT，无需打开其他应用。首次需要本机的配对文件，且在启用 JIT 时需连接 LocalDevVPN。")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                step(1, "Pair with this \(UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")", done: builtIn.hasPairingFile, detail: builtIn.hasPairingFile
                     ? "已配对，配对信息保存在本机"
                     : OnDevicePairing.isSupported
                        ? "直接在此配对，无需电脑"
                        : "机内配对需要 iOS 27。请在电脑上生成一次配对文件（jitterbugpair 或 iloader，或从 SideStore 导出）后导入")
                pairingPanel
                step(2, "LocalDevVPN", done: nil, detail: vpnInstalled ? "已安装。启用 JIT 前请先（在 Wi-Fi 下）连接它" : "Install LocalDevVPN from the App Store and connect it. iOS's developer services are reached through it; nothing leaves the iPhone.")
                if vpnInstalled, let url = URL(string: "localdevvpn://enable") {
                    Button { UIApplication.shared.open(url) } label: { Label("打开 LocalDevVPN", systemImage: "network.badge.shield.half.filled").frame(maxWidth: .infinity, minHeight: 36) }.buttonStyle(.bordered)
                }
                step(3, "开发者模式", done: nil, detail: "设置 › 隐私与安全性 › 开发者模式（若 iOS 显示该项）")
                step(4, "检查并启用", done: presentation.state == .active, detail: "Check Setup mounts Apple's Developer Disk Image the first time (a download of about 20 MB). Enable JIT then attaches and LinuxRunner verifies JIT itself.")
                HStack(spacing: 10) {
                    Button { builtIn.prepare() } label: {
                        HStack(spacing: 6) { if builtIn.busy == "Preparing" { ProgressView() }; Text("Check Setup") }.frame(maxWidth: .infinity, minHeight: 36)
                    }.buttonStyle(.bordered).disabled(!builtIn.hasPairingFile || builtIn.busy != nil)
                    Button { enableBuiltIn() } label: { Text("启用 JIT").frame(maxWidth: .infinity, minHeight: 36) }
                        .buttonStyle(.borderedProminent).tint(.orange).disabled(!builtIn.hasPairingFile || builtIn.busy != nil || presentation.state == .active)
                }
                if let text = builtIn.lastMessage {
                    Label(text, systemImage: builtIn.lastOK ? "checkmark.circle.fill" : (builtIn.busy != nil ? "hourglass" : "exclamationmark.triangle.fill"))
                        .font(.footnote).foregroundStyle(builtIn.lastOK ? .green : (builtIn.busy != nil ? .secondary : .orange)).fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: Binding(get: { builtIn.automatic }, set: { builtIn.automatic = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("启动时自动启用").font(.subheadline.weight(.medium))
                        Text("当 LocalDevVPN 已连接时，每次打开 LinuxRunner 都会启用 JIT。").font(.caption).foregroundStyle(.secondary)
                    }
                }.tint(.orange).disabled(!builtIn.hasPairingFile)
            }
        }
    }
    @ViewBuilder private var pairingPanel: some View {
        switch pairing.phase {
        case .waiting, .pin:
            VStack(spacing: 12) {
                if case .pin(let code) = pairing.phase {
                    Text("在「设置」中输入此代码").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        ForEach(Array(code.enumerated()), id: \.offset) { _, digit in
                            Text(String(digit)).font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                                .frame(width: 40, height: 52)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
                        }
                    }
                    .accessibilityElement(children: .ignore).accessibilityLabel("配对码 \(code)")
                    Button { UIPasteboard.general.string = code } label: { Label("复制代码", systemImage: "doc.on.doc").font(.footnote) }
                } else {
                    ProgressView()
                    Text("等待「设置」中操作").font(.subheadline.weight(.medium))
                }
                VStack(alignment: .leading, spacing: 6) {
                    pairingInstruction("1", "打开「设置 › 隐私与安全性 › 开发者模式」")
                    pairingInstruction("2", "点按「配对设备」并选择 LinuxRunner")
                    pairingInstruction("3", "输入此处显示的代码，LinuxRunner 会自动保存配对信息")
                }
                HStack(spacing: 10) {
                    if let settings = URL(string: UIApplication.openSettingsURLString) {
                        Button { UIApplication.shared.open(settings) } label: { Label("打开「设置」", systemImage: "gear").frame(maxWidth: .infinity, minHeight: 36) }.buttonStyle(.borderedProminent).tint(.orange)
                    }
                    Button("取消", role: .cancel) { pairing.cancel() }.buttonStyle(.bordered)
                }
            }
            .padding(14).frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.orange.opacity(0.08)))
            .transition(.opacity.combined(with: .scale(scale: 0.97)))
        default:
            VStack(spacing: 8) {
                if case .paired(let device) = pairing.phase {
                    Label("已与 \(device) 配对", systemImage: "checkmark.seal.fill").font(.footnote.weight(.semibold)).foregroundStyle(.green)
                }
                if case .failed(let reason) = pairing.phase {
                    Label(reason, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    if OnDevicePairing.isSupported {
                        Button { pairing.start() } label: { Label(builtIn.hasPairingFile ? "重新配对" : "在本机配对", systemImage: "link.badge.plus").frame(maxWidth: .infinity, minHeight: 36) }
                            .buttonStyle(.borderedProminent).tint(builtIn.hasPairingFile ? .gray : .orange)
                    }
                    Button { importingPairing = true } label: { Label(OnDevicePairing.isSupported ? "Import" : (builtIn.hasPairingFile ? "替换文件" : "导入配对文件"), systemImage: "doc.badge.plus").frame(maxWidth: .infinity, minHeight: 36) }
                        .buttonStyle(.bordered)
                    if builtIn.hasPairingFile { Button(role: .destructive) { builtIn.removePairing() } label: { Image(systemName: "trash").frame(minHeight: 36) }.buttonStyle(.bordered).accessibilityLabel("移除配对") }
                }
            }
        }
    }
    private func pairingInstruction(_ number: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(number).font(.caption.weight(.bold)).foregroundColor(.white).frame(width: 18, height: 18).background(Circle().fill(Color.orange))
            Text(text).font(.footnote).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func enableBuiltIn() {
        if mode == "interpreter" { mode = "automatic"; LRRuntimeBridge.setExecutionMode(mode) }
        message = nil
        builtIn.enable { ok, detail in message = ok ? nil : detail; refresh() }
    }

    private var setupCard: some View {
        card("Or Use StikDebug", symbol: "list.number", colors: [.blue, .indigo]) {
            step(1, "Install StikDebug", done: stikDebugInstalled, detail: "免费，来自 stikdebug.xyz。无需越狱即可为 iPhone 上的 App 启用 JIT。")
            step(2, "开启开发者模式", done: nil, detail: "设置 › 隐私与安全性 › 开发者模式，iOS 会重启一次")
            step(3, "在 StikDebug 中导入配对文件", done: nil, detail: "在电脑上生成一次（StikDebug 会说明方法），保存在 iPhone 上")
            step(4, "Connect LocalDevVPN", done: vpnInstalled ? nil : false, detail: "StikDebug 通过该本地 VPN 在 Wi-Fi 下与 iOS 通信，所有数据均不离开 iPhone")
            step(5, "点按「使用 StikDebug 激活」", done: presentation.state == .active, detail: txm ? "StikDebug asks to use universal.js: allow it." : "StikDebug 完成后返回 LinuxRunner")
            if !stikDebugInstalled, let url = URL(string: "https://stikdebug.xyz") {
                Link(destination: url) { Label("获取 StikDebug", systemImage: "safari").frame(maxWidth: .infinity, minHeight: 40) }.buttonStyle(.bordered)
            }
        }
    }
    private func step(_ number: Int, _ title: String, done: Bool?, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(done == true ? Color.green : Color(.tertiarySystemGroupedBackground)).frame(width: 26, height: 26)
                if done == true { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundColor(.white) }
                else { Text("\(number)").font(.caption.weight(.semibold)) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var modeCard: some View {
        card("自动激活", symbol: "gearshape.2.fill", colors: [.indigo, .purple]) {
            Picker("模式", selection: $mode) {
                Text("解释器").tag("interpreter")
                Text("自动").tag("automatic")
                Text("JIT").tag("jit")
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { LRRuntimeBridge.setExecutionMode($0); refresh() }
            Text("「自动」会在每次返回 LinuxRunner 时检查，一旦 iOS 允许即启动 JIT；在此之前使用解释器运行。「解释器」模式始终不使用 JIT。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var detailsCard: some View {
        card("诊断", symbol: "stethoscope", colors: [.pink, .red]) {
            row("运行环境状态", report["state"] as? String ?? "")
            row("原生代码", "\((report["code_kb"] as? NSNumber)?.uint64Value ?? 0) KB")
            row("原生代码段", "\((report["segments"] as? NSNumber)?.uint64Value ?? 0)")
            row("Method", txm ? "已准备代码区（TXM、universal.js）" : "经典模式（调试器辅助）")
            row("StikDebug", stikDebugInstalled ? "已安装" : "未找到")
            row("内置辅助组件", BuiltInJIT.unavailableReason == nil ? (builtIn.hasPairingFile ? "Ready" : "Needs pairing file") : "Unavailable")
            row("iOS", report["os"] as? String ?? "")
            Text(report["detail"] as? String ?? "").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button { UIPasteboard.general.string = diagnosticsText; copied = true } label: {
                Label(copied ? "Copied" : "复制诊断信息", systemImage: copied ? "checkmark" : "doc.on.doc").font(.footnote)
            }
        }
    }
    private var diagnosticsText: String {
        (["LinuxRunner JIT diagnostics", "App: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"))",
          "Device: \(Self.machine)", "StikDebug installed: \(stikDebugInstalled)", "Built-in helper: \(BuiltInJIT.unavailableReason ?? "available") pairing=\(builtIn.hasPairingFile)", "Built-in last: \(builtIn.lastMessage ?? "-")", "LocalDevVPN installed: \(vpnInstalled)"]
         + report.keys.sorted().map { "\($0): \(report[$0] ?? "")" }).joined(separator: "\n")
    }
    private static var machine: String {
        var info = utsname(); uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private var compatibilityCard: some View {
        card("Compatibility", symbol: "iphone.gen3", colors: [.teal, .green]) {
            Text("JIT 适用于 StikDebug 支持的 iOS 版本；iOS 26 及更新的设备使用其 universal.js 脚本。激活时需要 Wi-Fi 并连接 LocalDevVPN；激活成功后持续到 LinuxRunner 关闭。JIT 将来宾代码翻译为原生 ARM64，未覆盖部分回退到解释器，因此程序行为一致，实际加速幅度取决于负载。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func infoCard(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
    private func card<Content: View>(_ title: String, symbol: String, colors: [Color], @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) { LRIconTile(symbol: symbol, colors: colors); Text(title).font(.headline) }
            content()
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }
    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label).foregroundStyle(.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing) }.font(.footnote)
    }

    // MARK: Actions

    private func refresh() {
        status = LRRuntimeBridge.executionBackendStatus() as? [String: Any] ?? [:]
        report = LRRuntimeBridge.jitStatusReport() as? [String: Any] ?? [:]
    }
    private func activate(retryQuarantined: Bool = false) {
        var detail: NSString?
        if mode == "interpreter" { mode = "automatic"; LRRuntimeBridge.setExecutionMode(mode) }
        let ok = retryQuarantined ? LRRuntimeBridge.retryJIT(afterFailure: &detail) : LRRuntimeBridge.activateJIT(&detail)
        message = ok ? nil : detail as String?
        refresh()
    }
    /// Back from StikDebug: its script may still be connecting. On TXM devices
    /// the region request is made only once a debugger is attached (polled for
    /// up to 30 s); asking earlier finds nobody to answer it.
    private func activateWhenAttached() {
        guard txm || LRRuntimeBridge.requiresPreparedJITRegion() else { activate(); requested = false; return }
        let started = Date()
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            Task { @MainActor in
                guard requested else { timer.invalidate(); return }
                if LRRuntimeBridge.debuggerAttached() {
                    timer.invalidate(); activate(); requested = false
                } else if Date().timeIntervalSince(started) > 30 {
                    timer.invalidate(); requested = false
                    message = "StikDebug 未保持附加到 LinuxRunner。请在 StikDebug 中确认 LocalDevVPN 已连接且配对文件为最新，然后再次点按「改用 StikDebug」（universal.js 脚本由 LinuxRunner 自行发送给 StikDebug）。"
                    refresh()
                }
            }
        }
    }
    private func requestAttachment() {
        // Already attached (or Classic permission still valid): verify directly.
        if debugger && !txm { activate(); return }
        guard let url = LRRuntimeBridge.stikDebugRequestURL(), UIApplication.shared.canOpenURL(url) else {
            message = "未安装 StikDebug。请按下方步骤设置后重试"
            return
        }
        requested = true; message = nil
        LRRuntimeBridge.logCategory("JIT", event: "已请求附加 StikDebug")
        UIApplication.shared.open(url, options: [:]) { opened in if !opened { requested = false; message = "无法打开 StikDebug" } }
    }
}

private struct LabeledRow: View {
    let label: String, value: String
    init(_ label: String, _ value: String) { self.label = label; self.value = value }
    var body: some View { HStack { Text(label).foregroundColor(.secondary); Spacer(); Text(value).multilineTextAlignment(.trailing) }.font(.footnote) }
}

private struct ApplicationGridView: View {
    @ObservedObject var manager: EnvironmentManager
    let run: (LinuxApplication) -> Void
    @State private var selectedRoot = LRRuntimeBridge.activeRootName()
    @State private var search = ""
    @State private var category = "全部"
    @State private var favorites = Set<String>()
    @State private var recent = [String]()
    private var environment: LinuxEnvironment? { manager.environments.first { $0.rootfsName == selectedRoot } }
    private var available: [LinuxApplication] {
        guard let environment, manager.active(environment) else { return [] }
        var seen = Set<String>()
        return (manager.graphical + environment.applications.filter { $0.displayMode == .application }).filter { seen.insert($0.launchKey).inserted }
    }
    private var categories: [String] { ["全部", "Favorites", "Recent"] + Set(available.flatMap { $0.categories ?? [] }).sorted() }
    private var filtered: [LinuxApplication] {
        available.filter { app in
            (category == "All" || category == "Favorites" && favorites.contains(app.launchKey) || category == "Recent" && recent.contains(app.launchKey) || (app.categories ?? []).contains(category)) &&
            (search.isEmpty || [app.name, app.genericName ?? "", app.comment ?? ""].contains { $0.localizedCaseInsensitiveContains(search) })
        }.sorted { a, b in
            if category == "Recent" { return (recent.firstIndex(of: a.launchKey) ?? 999) < (recent.firstIndex(of: b.launchKey) ?? 999) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
    private var preferenceKey: String { "LinuxRunner.launcher." + selectedRoot }
    private func loadPreferences() {
        favorites = Set(UserDefaults.standard.stringArray(forKey: preferenceKey + ".favorites") ?? [])
        recent = UserDefaults.standard.stringArray(forKey: preferenceKey + ".recent") ?? []
    }
    private func favorite(_ app: LinuxApplication) {
        if favorites.contains(app.launchKey) { favorites.remove(app.launchKey) } else { favorites.insert(app.launchKey) }
        UserDefaults.standard.set(Array(favorites).sorted(), forKey: preferenceKey + ".favorites")
    }
    private func launch(_ app: LinuxApplication) {
        guard let environment, manager.active(environment) else { return }
        recent.removeAll { $0 == app.launchKey }; recent.insert(app.launchKey, at: 0)
        recent = Array(recent.prefix(20)); UserDefaults.standard.set(recent, forKey: preferenceKey + ".recent")
        run(app)
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker("环境", selection: $selectedRoot) {
                    ForEach(manager.environments) { Text($0.name).tag($0.rootfsName) }
                }.pickerStyle(.menu)
                HStack {
                    Label(environment.map { manager.active($0) ? "运行环境运行中" : "环境已停止" } ?? "No environment", systemImage: "display")
                    Spacer()
                    if manager.discovering { ProgressView() }
                    Button { manager.refresh() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("刷新应用")
                }.font(.caption).foregroundColor(.secondary)
                if let environment, !manager.active(environment) {
                    Text("选择此环境作为下次启动项，然后重新打开 LinuxRunner。已安装的软件包与文件会保留。").font(.callout)
                    Button("下次启动时使用") { LRRuntimeBridge.setNextRootName(environment.rootfsName) }
                } else {
                    Picker("类别", selection: $category) { ForEach(categories, id: \.self) { Text($0).tag($0) } }.pickerStyle(.menu)
                    if filtered.isEmpty && !manager.discovering {
                        Text(available.isEmpty ? "未找到图形桌面条目。请通过「应用管理器」安装应用，或创建高级启动器" : "没有符合此筛选条件的应用").foregroundColor(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 14)], spacing: 14) {
                        ForEach(filtered, id: \.launchKey) { app in
                            Button { launch(app) } label: {
                                VStack(spacing: 12) {
                                    if let image = manager.applicationIcons[app.launchKey] {
                                        Image(uiImage: image).resizable().scaledToFit().frame(width: 48, height: 48)
                                    } else {
                                        Image(systemName: "app.fill").font(.system(size: 38)).frame(width: 48, height: 48).foregroundColor(.accentColor)
                                    }
                                    Text(app.name).font(.headline).foregroundColor(.primary).lineLimit(2)
                                    Text(app.genericName ?? "Linux 应用").font(.caption).foregroundColor(.secondary).lineLimit(1)
                                    if favorites.contains(app.launchKey) { Image(systemName: "star.fill").font(.caption).foregroundColor(.yellow) }
                                }.frame(maxWidth: .infinity, minHeight: 142).padding(12)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
                            }.buttonStyle(.plain).accessibilityIdentifier("launch-" + app.name)
                                .contextMenu {
                                    Button("启动") { launch(app) }
                                    Button(favorites.contains(app.launchKey) ? "取消收藏" : "添加收藏") { favorite(app) }
                                    Text(app.command)
                                }
                        }
                    }
                    Text("检测仅识别已安装的启动器，不保证应用兼容性。应用会启动到共享桌面中。返回 LinuxRunner 会保留其窗口；「停止桌面」会结束对应会话。").font(.footnote).foregroundColor(.secondary)
                    if let environment {
                        NavigationLink("应用管理器", destination: PackageView(environment: environment, manager: manager, run: run))
                        NavigationLink("高级命令启动器", destination: LauncherEditor { manager.add(application: $0, to: environment) })
                    }
                }
            }.padding()
        }.background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("应用").searchable(text: $search, prompt: "搜索已安装应用")
            .onAppear { loadPreferences(); manager.refresh() }
            .onChange(of: selectedRoot) { _ in category = "全部"; loadPreferences(); manager.refresh() }
    }
}

// Desktop controls share the existing viewer/session; this handle never retains it.
@MainActor private final class DesktopControlHandle: ObservableObject {
    weak var controller: LRGUIViewController?
    init(_ controller: LRGUIViewController) { self.controller = controller }
}
private struct DesktopControlSettings: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var handle: DesktopControlHandle
    @State private var state: [String: Any] = [:]
    @State private var health: [String: Any] = [:]
    @State private var pending: String?
    @State private var sharedCapture = LRRuntimeBridge.desktopSharedImagesEnabled()
    @AppStorage("LinuxRunnerDesktop.externalDisplay") private var externalOutput = true
    @AppStorage("LinuxRunnerInput.touchpadGain") private var touchpadGain = 1.5
    @AppStorage("LinuxRunnerInput.mouseGain") private var mouseGain = 1.0
    @AppStorage("LinuxRunnerInput.scrollGain") private var scrollGain = 1.0
    @AppStorage("LinuxRunnerDesktop.portraitTouchpad") private var portraitTouchpad = true
    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    let openDesktop: (() -> Void)?
    init(controller: LRGUIViewController, openDesktop: (() -> Void)? = nil) { _handle = StateObject(wrappedValue: DesktopControlHandle(controller)); self.openDesktop = openDesktop }
    private func action(_ name: String) {
        let controller = handle.controller
        dismiss()
        // Presenting another native sheet waits until this one is dismissed.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { if name == "start", let openDesktop { openDesktop() } else { controller?.performDesktopAction(name) } }
    }
    private func refresh() { state = handle.controller?.desktopControlState() as? [String: Any] ?? [:]; health = LRRuntimeBridge.healthSummary() as? [String: Any] ?? [:]; sharedCapture = LRRuntimeBridge.desktopSharedImagesEnabled() }
    private func value(_ key: String) -> String { state[key] as? String ?? "不可用" }
    private var alive: Bool { state["alive"] as? Bool == true }
    var body: some View {
        NavigationView {
            Form {
                Section("状态") {
                    LabeledContentRow("Session", value: value("state"))
                    LabeledContentRow("主机温度状态", value: health["host_thermal_state"] as? String ?? "未上报")
                    LabeledContentRow("发行版", value: LRRuntimeBridge.activeEnvironmentIsArch() ? "Arch Linux ARM" : LRRuntimeBridge.activeEnvironmentIsKali() ? "Kali Linux ARM64" : LRRuntimeBridge.activeEnvironmentIsUbuntu() ? "Ubuntu ARM64" : LRRuntimeBridge.activeEnvironmentIsDebian() ? "Debian ARM64" : LRRuntimeBridge.activeEnvironmentIsFedora() ? "Fedora ARM64" : "Alpine ARM64")
                    LabeledContentRow("桌面", value: value("desktopEnvironment"))
                    LabeledContentRow("Linux 用户", value: value("user"))
                    LabeledContentRow("显示服务器", value: value("displayServer"))
                    if health["memory_measured"] as? Bool == true, let bytes = health["host_resident_bytes"] as? NSNumber {
                        LabeledContentRow("App 内存", value: ByteCountFormatter.string(fromByteCount: bytes.int64Value, countStyle: .memory))
                        Text("宿主应用常驻内存，包含解释器与来宾负载。").font(.caption).foregroundColor(.secondary)
                    }
                }
                Section("显示") {
                    LabeledContentRow("已接收帧缓冲", value: value("framebuffer"))
                    NavigationLink("分辨率与查看器偏好", destination: DesktopPreferencesView())
                    Toggle("共享图像采集", isOn: Binding(get: { sharedCapture }, set: { value in
                        UserDefaults.standard.set(value, forKey: "LinuxRunnerGUISharedImages")
                        sharedCapture = value
                    }))
                    Text("重启桌面后生效。关闭后改用 socket 采集。若共享采集不可用，会自动使用 socket 采集。").font(.caption).foregroundColor(.secondary)
                    HStack { Button("适应屏幕", action: { action("fit") }); Spacer(); Button("实际大小", action: { action("actual") }); Spacer(); Button("全屏", action: { action("fullscreen") }) }
                    Toggle("外接桌面输出", isOn: $externalOutput)
                    LabeledContentRow("外部场景", value: state["externalConnected"] as? Bool == true ? "Connected" : "Not connected")
                    if let maximum = state["screenMaximumRefresh"] as? Int, maximum > 0 { Text("iOS 屏幕能力：最高 \(maximum) Hz。这不是测得的 Linux 帧率。").font(.caption).foregroundColor(.secondary) }
                    if let modes = state["screenModes"] as? [String], !modes.isEmpty { DisclosureGroup("iOS 屏幕模式 · 只读") { ForEach(modes, id: \.self) { Text($0).font(.caption) }; Text("显示的是宿主屏幕能力，并非额外的来宾分辨率或刷新率控制。").font(.caption).foregroundColor(.secondary) } }
                    Button("无线显示（AirPlay）…") { action("wireless") }
                    Text("「适应屏幕」保持宽高比。来宾分辨率在下次启动桌面时生效；调整查看器缩放不会中断当前 Xvfb 会话。").font(.caption).foregroundColor(.secondary)
                }
                Section("输入") {
                    Button(state["touchpad"] as? Bool == true ? "Show Desktop on This Device" : state["trackpadRequested"] as? Bool == true ? "Cancel Trackpad Connection" : "Use iPhone as Trackpad") { action("touchpad") }
                    if state["trackpadReady"] as? Bool != true { Text("Enables external output and opens trackpad controls when a separate display and desktop frame are available.").font(.caption).foregroundColor(.secondary) }
                    Toggle("竖屏时触控板位于桌面下方", isOn: $portraitTouchpad)
                    Text("利用 iPhone 竖屏时桌面下方的空间。键盘弹出时自动隐藏；横屏与外接显示不受影响。").font(.caption).foregroundColor(.secondary)
                    Text("Touchpad sensitivity: \(touchpadGain, specifier: "%.2g")×").font(.caption)
                    Slider(value: $touchpadGain, in: 0.25...4, step: 0.25).accessibilityLabel("触控板灵敏度")
                    Text("Mouse sensitivity: \(mouseGain, specifier: "%.2g")×").font(.caption)
                    Slider(value: $mouseGain, in: 0.25...4, step: 0.25).accessibilityLabel("鼠标灵敏度")
                    Text("Scrolling sensitivity: \(scrollGain, specifier: "%.2g")×").font(.caption)
                    Slider(value: $scrollGain, in: 0.25...4, step: 0.25).accessibilityLabel("滚动灵敏度")
                    NavigationLink("键盘与终端", destination: TerminalSettingsView())
                    Button("粘贴剪贴板文本") { action("clipboard") }
                    Text("滑动移动、轻点点击、长按滑动拖拽；触控板模式下双指滚动或轻点右键。仅在主动请求时发送剪贴板文本。").font(.caption).foregroundColor(.secondary)
                }
                Section("桌面会话") {
                    Button(alive ? "重新连接查看器" : "启动桌面") { action("start") }.disabled(!LRRuntimeBridge.isRunning())
                    Button("重启桌面") { pending = "restart" }.disabled(!alive)
                    Button("停止桌面", role: .destructive) { pending = "stop" }.disabled(!alive)
                    NavigationLink("桌面环境", destination: DesktopEnvironmentView())
                    Button("安装 / 修复桌面组件") { action("install") }.disabled(LRRuntimeBridge.installationRunning())
                    NavigationLink("桌面日志", destination: DesktopLogsContent())
                }
                Section { NavigationLink("文件共享", destination: DesktopFileSharingDestination()) }
                Section("高级") {
                    LabeledContentRow("Presentation", value: value("presenter"))
                    NavigationLink("来宾图形后端", destination: GraphicsSettingsView())
                    Text(value("statusDetail")).font(.caption).textSelection(.enabled)
                    Text("更换查看器不会替换 X11 或创建另一个 Linux 会话。连接状态不用于推断 GPU 占用或无线性能。").font(.caption).foregroundColor(.secondary)
                }
            }.navigationTitle("桌面设置").toolbar { Button("完成") { dismiss() } }
        }.navigationViewStyle(.stack).onAppear(perform: refresh).onReceive(tick) { _ in refresh() }
            .alert("\(pending == "restart" ? "Restart" : "Stop") Desktop?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })) {
                Button("取消", role: .cancel) { pending = nil }
                Button("继续", role: .destructive) { let operation = pending; pending = nil; if let operation { action(operation) } }
            } message: { Text("请先保存文档。此操作会关闭此桌面中的应用；Linux 文件与其他终端会话会保留。") }
    }
}
private struct LabeledContentRow: View {
    let title: String
    let value: String
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View { HStack(alignment: .firstTextBaseline) { Text(title); Spacer(); Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing).textSelection(.enabled) } }
}
private struct DesktopLogsContent: View {
    @State private var entries: [[String: Any]] = []
    @State private var search = ""
    @State private var component = "全部"
    @State private var severity = "全部"
    @State private var loading = false
    @State private var failure: String?
    @State private var share: ExportItem?
    private var filtered: [[String: Any]] { entries.filter { entry in
        (component == "All" || entry["category"] as? String == component) &&
        (severity == "All" || entry["level"] as? String == severity) &&
        (search.isEmpty || (entry["message"] as? String ?? "").localizedCaseInsensitiveContains(search))
    } }
    private func refresh() {
        guard !loading else { return }; loading = true
        Task.detached {
            let records = LRRuntimeBridge.desktopDiagnosticEntries().compactMap { $0 as? [String: Any] }
            await MainActor.run { entries = records; loading = false }
        }
    }
    private func timestamp(_ entry: [String: Any]) -> String {
        let seconds = (entry["timestamp"] as? NSNumber)?.doubleValue ?? 0
        guard seconds > 0 else { return "时间不可用" }
        let time = Date(timeIntervalSince1970: seconds).formatted(date: .omitted, time: .standard)
        return entry["file_time"] as? Bool == true ? "File updated " + time : time
    }
    private var copiedText: String { filtered.map { "\(timestamp($0)) · \($0["level"] ?? "") · \($0["category"] ?? "")\n\($0["message"] ?? "")" }.joined(separator: "\n\n") }
    var body: some View {
        List {
            Section("过滤") {
                Picker("组件", selection: $component) { Text("全部").tag("全部"); ForEach(Array(Set(entries.compactMap { $0["category"] as? String })).sorted(), id: \.self) { Text($0).tag($0) } }
                Picker("严重级别", selection: $severity) { Text("全部").tag("全部"); ForEach(["ERROR", "WARNING", "INFO", "DEBUG", "TRACE"], id: \.self) { Text($0).tag($0) } }
                if loading { ProgressView("正在读取有限的诊断尾部日志…") }
                Text("应用输出会经过过滤与脱敏。日志尾部时间戳是文件修改时间，并非逐条虚构的事件时间。").font(.caption).foregroundColor(.secondary)
            }
            Section("桌面诊断") {
                ForEach(Array(filtered.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(timestamp(entry)) · \(entry["level"] ?? "") · \(entry["category"] ?? "")").font(.caption).foregroundColor(.secondary)
                        Text(entry["message"] as? String ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                }
                if !loading && filtered.isEmpty { Text("没有匹配的诊断记录。请启动桌面或失败后刷新。").foregroundColor(.secondary) }
            }
            Section("分享") {
                Button("复制已过滤日志") { UIPasteboard.general.string = copiedText }
                Button("导出诊断包") {
                    Task.detached {
                        do { let url = try LRRuntimeBridge.exportFullDiagnosticBundle(); await MainActor.run { share = ExportItem(url: url) } }
                        catch { await MainActor.run { failure = error.localizedDescription } }
                    }
                }
                if let failure { Text(failure).foregroundColor(.orange) }
            }
        }.navigationTitle("桌面日志").searchable(text: $search, prompt: "搜索诊断消息")
            .toolbar { Button("刷新", action: refresh) }.onAppear(perform: refresh)
            .sheet(item: $share) { ShareView(item: $0) }
    }
}
private struct DesktopLogsScreen: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View { NavigationView { DesktopLogsContent().toolbar { Button("完成") { dismiss() } } }.navigationViewStyle(.stack) }
}

private struct DesktopPreferencesView: View {
    @State private var resolution = 3
    @AppStorage("LinuxRunnerDesktop.autoFullscreen") private var autoFullscreen = true
    @State private var metalPresentation = false
    private var key: String { "LinuxRunnerDesktop.resolution." + LRRuntimeBridge.activeRootName() }
    var body: some View { Form {
        Section("下次启动桌面时生效") {
            Picker("分辨率", selection: $resolution) { Text("640 × 480").tag(0); Text("800 × 600").tag(1); Text("1024 × 768").tag(2); Text("960 × 540 · 宽屏").tag(3); Text("适应屏幕").tag(4) }
            Toggle("沉浸横屏", isOn: $autoFullscreen)
            Text("保存文档并停止当前桌面后生效。现有会话不会被调整尺寸或中断。").font(.caption)
        }
        Section("交互") {
            Text("横屏在保持宽高比的前提下使用可用屏幕。双指捏合缩放；缩放后双指平移，适应模式下双指滚动。长按触发右键。")
            Text("「桌面设置」提供适应屏幕、实际大小与全屏。使用恢复按钮可唤回控制栏。")
        }
        Section("帧缓冲呈现") {
            Toggle("Metal 呈现 · 实验性", isOn: $metalPresentation)
            Text("重新打开查看器时生效。通过 Metal 呈现收到的显示更新，Core Graphics 作为回退。iPad 上 SteamOS 且 Linux Metal GPU 激活时默认开启。Linux GPU 与执行引擎在「设置 › 图形」中分别选择。").font(.caption)
        }
        Section("执行") { Text("ARM64 解释器；无需 JIT。Linux 应用的渲染器在「设置 › 图形」中选择。").font(.caption) }
    }.navigationTitle("显示与手势").onAppear { resolution = LRRuntimeBridge.desktopResolutionIndex(); metalPresentation = LRRuntimeBridge.desktopMetalPresentationEnabled() }.onChange(of: resolution) { UserDefaults.standard.set($0, forKey: key) }.onChange(of: metalPresentation) { UserDefaults.standard.set($0, forKey: "LinuxRunnerDesktop.metalPresentation") } }
}
/// Graphics renderer for Linux applications, plus live evidence of what actually ran on the GPU.
// Folders the user picks in Files (iPhone, iCloud Drive, other providers or an
// external drive) appear in Linux at /mnt/<name>. Access is security-scoped and
// remembered with a bookmark; only folders picked here are reachable.
// Public host information only: no SSID entitlement, scan, probe or namespace.
@MainActor private final class HostNetworkStatus: ObservableObject {
    @Published var status = "等待系统路径"
    @Published var connection = "Unknown"
    @Published var details = ""
    @Published var addresses: [String] = []
    @Published var availableInterfaces: [String] = []
    private var monitor: NWPathMonitor?
    private var generation: UInt64 = 0
    func start() {
        guard monitor == nil else { refreshAddresses(); return }
        generation &+= 1; let generation = self.generation
        let monitor = NWPathMonitor(); self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let names: [(NWInterface.InterfaceType, String)] = [(.wifi,"Wi-Fi"),(.cellular,"Cellular"),(.wiredEthernet,"Ethernet"),(.loopback,"Loopback"),(.other,"Other / VPN")]
            let used = names.filter { path.usesInterfaceType($0.0) }.map { $0.1 }.joined(separator: ", ")
            let state = path.status == .satisfied ? "Available" : path.status == .requiresConnection ? "Connection required" : "Unavailable"
            let interfaces = path.availableInterfaces.map { interface in "\(interface.name) · index \(interface.index) · \(names.first(where: { $0.0 == interface.type })?.1 ?? "Other")" }.sorted()
            let details = "IPv4: \(path.supportsIPv4 ? "yes" : "no") · IPv6: \(path.supportsIPv6 ? "yes" : "no") · DNS: \(path.supportsDNS ? "yes" : "no")" + (path.isExpensive ? " · Metered" : "") + (path.isConstrained ? " · 低数据模式" : "")
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.monitor != nil, self.generation == generation else { return }
                self.status = state; self.connection = used.isEmpty ? "未选择接口" : used
                self.details = details; self.availableInterfaces = interfaces; self.refreshAddresses()
            }
        }
        monitor.start(queue: DispatchQueue(label: "dev.linuxrunner.network-status"))
        refreshAddresses()
    }
    func stop() { generation &+= 1; monitor?.cancel(); monitor = nil }
    deinit { monitor?.cancel() }
    func refreshAddresses() {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { addresses = ["Interface snapshot unavailable"]; return }
        defer { freeifaddrs(list) }
        var result = Set<String>(), cursor = list
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let name = entry.pointee.ifa_name, let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) || address.pointee.sa_family == UInt8(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.insert("\(String(cString: name)): \(String(cString: host))")
            }
        }
        addresses = result.sorted()
    }
}
private struct NetworkDiagnosticsView: View {
    @StateObject private var network = HostNetworkStatus()
    var body: some View {
        List {
            Section {
                HStack { Text("系统路径"); Spacer(); Text(network.status).foregroundStyle(.secondary) }
                HStack { Text("连接"); Spacer(); Text(network.connection).foregroundStyle(.secondary) }
                Text(network.details).font(.caption)
            } header: { Text("iOS 网络路径") } footer: { Text("路径可用性并不代表某个服务器可达或已获得本地网络权限。此页面打开时会显示 iOS 上报的变化。") }
            Section {
                ForEach(network.addresses, id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
                Button("刷新地址", action: network.refreshAddresses)
            } header: { Text("主机接口地址") } footer: { Text("这些是真实的宿主地址，与 iOS 及其他应用共享；LinuxRunner 没有独立网络命名空间。分享截图前请检查地址。此页面不会发送任何网络请求。") }
            Section("iOS 可用接口") {
                ForEach(network.availableInterfaces, id: \.self) { Text($0).font(.caption.monospaced()) }
                Text("被 iOS 识别的以太网适配器可通过宿主路由承载 LinuxRunner 的连接。此列表不标识其 USB 芯片型号，也不授予 Linux 对适配器的直接所有权。当前连接类型显示在上方。").font(.caption).foregroundColor(.secondary)
            }
            Section {
                Text("Linux 的 TCP/UDP socket 使用宿主 socket。Linux 接口查询提供只读兼容视图。宿主路由与本地网络权限仍由 iOS 控制。")
                Text("普通公开 iOS API 无法进行附近 Wi-Fi 扫描或原始接口控制。此页面不请求定位权限或 Wi-Fi 权利。")
            } header: { Text("能力") }
        }.navigationTitle("网络").onAppear { network.start() }.onDisappear { network.stop() }
    }
}

// Linux programs' sound plays on the iPhone while a desktop or app session
// runs (PulseAudio in the session → loopback stream → AVAudioEngine).
// What external devices reach Linux, detected live through public iOS APIs.
// iOS gives apps no raw USB access, so each category says which path it uses.
private struct DevicesView: View {
    private struct Row: Identifiable { let id = UUID(); let name: String; let symbol: String; let detected: String; let linux: String; let works: Bool; let connected: Bool }
    @State private var rows: [Row] = []
    @State private var input: [String: Any] = [:]
    @AppStorage("LinuxRunnerInput.mouseMode") private var mouseMode = "auto"
    @AppStorage("LinuxRunnerDesktop.externalDisplay") private var externalOutput = true
    @State private var wirelessHelp = false
    @State private var selected: Row?
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private func tile(_ row: Row) -> some View {
        Button { selected = row } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    LRIconTile(symbol: row.symbol, colors: row.works ? [.blue, .cyan] : [.gray, Color(.darkGray)], size: 34)
                    Spacer()
                    if row.connected { Circle().fill(Color.green).frame(width: 8, height: 8) }
                }
                Text(row.name).font(.subheadline.weight(.semibold)).foregroundColor(.primary).lineLimit(2).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    LRStatusPill(text: row.works ? "Works" : "尚未", color: row.works ? .green : .secondary)
                    Text(row.detected).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                }
            }
            .padding(12).frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
        }.buttonStyle(HomeTileStyle())
    }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Connected and supported devices; tap one for what Linux can do with it.
                let pairs = stride(from: 0, to: rows.count, by: 2).map { Array(rows[$0..<min($0 + 2, rows.count)]) }
                VStack(spacing: 12) {
                    ForEach(pairs.indices, id: \.self) { index in
                        HStack(spacing: 12) {
                            ForEach(pairs[index]) { tile($0) }
                            if pairs[index].count == 1 { Color.clear.frame(maxWidth: .infinity) }
                        }
                    }
                }

                LRCard(title: "开发板", symbol: "memorychip", colors: [.orange, .red]) {
                    VStack(spacing: 6) {
                        NavigationLink(destination: BluetoothSerialView()) { LRNavRow(title: "蓝牙串口", subtitle: "ESP32、Arduino BLE → /dev/ttyBLE", symbol: "dot.radiowaves.left.and.right", colors: [.blue, .indigo]) }
                        Divider()
                        NavigationLink(destination: USBSerialView()) { LRNavRow(title: "USB 串口适配器", subtitle: "Pico、ESP32-S3、Leonardo → /dev/ttyMIDI", symbol: "cable.connector", colors: [.teal, .green]) }
                        Divider()
                        NavigationLink(destination: EmbeddedCompatibilityView()) { LRNavRow(title: "可用功能", subtitle: "在 iPhone 上进行嵌入式开发", symbol: "checklist", colors: [.purple, .pink]) }
                    }.buttonStyle(.plain)
                }

                LRCard(title: "鼠标与指针", symbol: "cursorarrow.rays", colors: [.indigo, .purple]) {
                    LRChoiceList(choices: [
                        LRChoice(id: "auto", title: "自动", subtitle: "鼠标或辅助触控启用时的指针模式", symbol: "wand.and.stars"),
                        LRChoice(id: "touch", title: "触摸手势", subtitle: "轻点点击，长按右键", symbol: "hand.tap"),
                        LRChoice(id: "pointer", title: "鼠标指针", subtitle: "在指针处点击；支持拖拽与双击", symbol: "cursorarrow"),
                    ], selection: $mouseMode)
                    LRMoreInfo(title: "实时输入") {
                        ForEach(inputLines, id: \.self) { line in Text(line).font(.caption.monospaced()) }
                        Text("打开桌面、使用鼠标，然后返回此处查看 iOS 实际投递了哪些事件。")
                    }
                }

                LRCard(title: "外接显示器", symbol: "tv", colors: [.cyan, .blue]) {
                    Toggle("在已连接显示器上显示桌面", isOn: $externalOutput).font(.subheadline)
                    Button { wirelessHelp = true } label: { Label("通过 AirPlay 连接", systemImage: "airplayvideo") }.font(.subheadline.weight(.semibold))
                    LRMoreInfo {
                        Text("USB-C 或 AirPlay 显示器会在独立窗口中显示桌面，输入仍在本机。请在「桌面 → 使用此设备作为触控板」中为独立显示选择触控板；单纯镜像会在两端显示相同画面。")
                        Text("分辨率在桌面启动时选定：更换显示器请用「适应屏幕」重启桌面。软件渲染上限为 1600 × 1200。")
                        Text("Linux 无法控制原始 USB 设备；iOS 支持的设备可通过上述接口使用。")
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("设备").navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: refresh).onReceive(timer) { _ in refresh() }
        .alert(selected?.name ?? "", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            Button("确定", role: .cancel) { selected = nil }
        } message: { Text(selected.map { "\($0.detected)\n\n\($0.linux)" } ?? "") }
        .alert("无线 Linux 桌面", isPresented: $wirelessHelp) {
            Button("确定", role: .cancel) { }
        } message: {
            Text("连接与 AirPlay 兼容电视、Apple TV 或 Mac 相同的 Wi-Fi。打开 iOS 控制中心 → 屏幕镜像并选择设备，然后打开 Linux 桌面。独立显示请使用「外接桌面输出」；否则选择「桌面 → 无线显示 → 使用全屏桌面」。接收端兼容性各异，不支持仅 Miracast 的接收端。")
        }
    }
    private var inputLines: [String] {
        var lines = ["pointer mode: \(input["pointer_mode"] ?? "?")", "AssistiveTouch: \((input["assistive_touch"] as? Bool ?? false) ? "on" : "off")",
                     "GameController mice: \(input["gc_mice"] ?? "none")", "latency (event → X11): \(input["latency_ms"] ?? "none")"]
        if let counts = input["counts"] as? [String: NSNumber] { lines += counts.keys.sorted().map { "\($0): \(counts[$0]!)" } }
        return lines
    }
    private func refresh() {
        input = LRRuntimeBridge.inputDiagnostics() as? [String: Any] ?? [:]
        let folders = LRRuntimeBridge.sharedFolders()
        let available = folders.filter { $0["available"] == "yes" }.count
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portName }.joined(separator: ", ")
        let controllers = GCController.controllers().map { $0.vendorName ?? "Controller" }
        let keyboard = GCKeyboard.coalesced != nil, mouse = !GCMouse.mice().isEmpty
        rows = [
            Row(name: "键盘", symbol: "keyboard", detected: keyboard ? "Connected" : "无", linux: "USB 与蓝牙键盘的按键会发送到 Linux 桌面和终端", works: true, connected: keyboard),
            Row(name: "鼠标与触控板", symbol: "computermouse", detected: mouse ? "Connected" : "无", linux: "通过 iOS 指针事件在桌面上移动指针、点击与滚动。在 iPhone 上，iOS 通过「辅助触控」提供指针", works: true, connected: mouse),
            Row(name: "磁盘与文件夹", symbol: "externaldrive", detected: folders.isEmpty ? "未共享任何内容" : "\(available) / \(folders.count)", linux: "Folders you share in File Sharing (on a drive, iCloud or On My iPhone) appear in Linux at /mnt/<name>.", works: true, connected: available > 0),
            Row(name: "音频输出", symbol: "hifispeaker", detected: outputs.isEmpty ? "无" : outputs, linux: "Linux 的声音由 iOS 当前的音频输出播放，包括 USB 音频接口与耳机", works: true, connected: !outputs.isEmpty),
            Row(name: "麦克风", symbol: "mic", detected: "—", linux: "此版本 Linux 程序无法录音", works: false, connected: false),
            Row(name: "游戏手柄", symbol: "gamecontroller", detected: controllers.isEmpty ? "无" : controllers.joined(separator: ", "), linux: "已被 iOS 识别，但尚未作为手柄传递给 Linux 程序", works: false, connected: !controllers.isEmpty),
            Row(name: "USB 串口与原生 USB", symbol: "cable.connector", detected: "—", linux: "iOS 不允许 App 直接访问 CH340、CP210x 或 FTDI 芯片。请改用 USB 串口适配器（USB MIDI）、蓝牙串口或 Wi-Fi", works: false, connected: false),
        ]
    }
}

// Terminal & Keyboard in LinuxRunner's own design, over the same stored
// terminal preferences the terminal reads (UserPreferences).
// Native screens opened from Objective-C (the terminal's settings button and
// Command-comma), replacing the inherited Linux iOS Kit settings storyboard.
@objc(LRNativeScreens) final class LRNativeScreens: NSObject {
    @objc static func terminalSettings() -> UIViewController {
        let host = UIHostingController(rootView: NavigationView { TerminalSettingsView() }.navigationViewStyle(.stack))
        host.modalPresentationStyle = .formSheet
        return host
    }
}

// Open-source components and their licenses (native; replaces the inherited
// About storyboard). Bundled notice files are shown verbatim.
private struct NoticesView: View {
    @Environment(\.dismiss) private var dismiss
    private let components: [(String, String)] = [
        ("iSH", "LinuxRunner 运行环境派生自 iSH。GNU GPL 第 3 版（0e3a4144 之后的贡献同时采用 GPL 第 2 版），iSH 应用商店条款见 LICENSE.IOS"),
        ("ios-linuxkit（Rui Carmo）", "LinuxRunner 的直接上游，同样派生自 iSH，许可条款与 iSH 相同"),
        ("Linux 内核头文件", "GNU GPL 第 2 版，附 Linux 系统调用说明"),
        ("xterm.js、hterm、ghostty-web", "终端前端：MIT（xterm.js）、BSD 3-Clause（hterm，The Chromium OS Authors）、ghostty-web（见项目声明）"),
        ("Fira Code 与 JetBrains Mono（Nerd Fonts）", "SIL 开放字体许可证 1.1"),
        ("Alpine Linux minirootfs 3.24.2（内置）", "BusyBox, apk-tools, alpine-baselayout, scanelf: GPL-2.0; musl: MIT; OpenSSL: Apache-2.0; zlib: Zlib; ca-certificates: MPL-2.0 and MIT. Source: Alpine aports."),
        ("libarchive", "BSD 2-Clause 许可证。"),
        ("glslang 与 SPIRV-Cross", "BSD 3-Clause / Apache 2.0 (see their notices below)."),
        ("Mesa（guest 图形，从 Debian 安装）", "MIT License."),
        ("Debian 与 Alpine 软件包", "Installed from the distributions' official repositories under each package's own license (/usr/share/doc/<package>/copyright in Linux)."),
    ]
    private var bundled: [(String, String)] {
        guard let support = Bundle.main.url(forResource: "GUISupport", withExtension: "bundle") else { return [] }
        return ["gpu-bridge-notice.txt", "shader-compiler-notices.txt", "mesa-demos-notice.txt", "terminal-notices.txt"].compactMap { name in
            (try? String(contentsOf: support.appendingPathComponent(name))).map { (name, $0) }
        }
    }
    var body: some View {
        NavigationView {
            List {
                Section { ForEach(components, id: \.0) { item in VStack(alignment: .leading, spacing: 4) { Text(item.0).font(.headline); Text(item.1).font(.footnote).foregroundStyle(.secondary) } } }
                ForEach(bundled, id: \.0) { item in Section(item.0) { Text(item.1).font(.caption.monospaced()).textSelection(.enabled) } }
            }
            .navigationTitle("声明与致谢")
            .toolbar { Button("完成") { dismiss() } }
        }.navigationViewStyle(.stack)
    }
}

private struct TerminalSettingsView: View {
    private let prefs = UserPreferences.shared()
    @State private var fontSize = 12.0
    @State private var cursor = 0
    @State private var blink = true
    @State private var scheme = 0
    @State private var capsLock = 0
    @State private var optionEscape = false
    @State private var backtickEscape = false
    @State private var controlSpace = false
    @State private var hideExtraKeys = false
    @AppStorage("LinuxRunnerTerminal.sharpness") private var sharpness = "sharp"
    var body: some View {
        Form {
            Section {
                Picker("文字清晰度", selection: $sharpness) { Text("锐利").tag("sharp"); Text("均衡").tag("balanced"); Text("省电").tag("battery") }
                    // Re-sending a preference makes open terminals apply the new density now.
                    .onChange(of: sharpness) { _ in prefs.fontSize = prefs.fontSize }
            } footer: { Text("「锐利」按屏幕完整分辨率绘制终端文字。「省电」采用每点一像素（与早期 iPhone 版本一致）：更轻快，但在 Retina 屏幕上较模糊。") }
            Section("外观") {
                Stepper(value: $fontSize, in: 8...32, step: 1) { HStack { Text("字号"); Spacer(); Text("\(Int(fontSize)) pt").foregroundStyle(.secondary) } }
                    .onChange(of: fontSize) { prefs.fontSize = NSNumber(value: $0) }
                Picker("光标", selection: $cursor) { Text("块状").tag(0); Text("竖条").tag(1); Text("下划线").tag(2) }
                    .onChange(of: cursor) { if let v = CursorStyle(rawValue: $0) { prefs.cursorStyle = v } }
                Toggle("光标闪烁", isOn: $blink).onChange(of: blink) { prefs.blinkCursor = $0 }
                Picker("配色", selection: $scheme) { Text("跟随系统").tag(0); Text("浅色").tag(1); Text("深色").tag(2) }
                    .onChange(of: scheme) { prefs.colorScheme = .init(rawValue: $0) ?? prefs.colorScheme }
            }
            Section {
                Picker("Caps Lock", selection: $capsLock) { Text("Caps Lock").tag(0); Text("Control").tag(1); Text("Escape").tag(2) }
                    .onChange(of: capsLock) { if let v = CapsLockMapping(rawValue: $0) { prefs.capsLockMapping = v } }
                Toggle("Option 发送 Escape", isOn: $optionEscape).onChange(of: optionEscape) { prefs.optionMapping = $0 ? OptionMapEsc : OptionMapNone }
                Toggle("反引号发送 Escape", isOn: $backtickEscape).onChange(of: backtickEscape) { prefs.backtickMapEscape = $0 }
                Toggle("Ctrl-空格发送给 Linux", isOn: $controlSpace).onChange(of: controlSpace) { prefs.overrideControlSpace = $0 }
                Toggle("连接硬件键盘时隐藏扩展按键", isOn: $hideExtraKeys).onChange(of: hideExtraKeys) { prefs.hideExtraKeysWithExternalKeyboard = $0 }
            } header: { Text("键盘") } footer: { Text("终端按键栏在屏幕上提供 Esc、Tab、Ctrl、Alt 与方向键。更改会应用于已打开的终端。") }
        }
        .navigationTitle("终端与键盘")
        .onAppear {
            fontSize = prefs.fontSize.doubleValue; cursor = prefs.cursorStyle.rawValue; blink = prefs.blinkCursor; scheme = prefs.colorScheme.rawValue
            capsLock = prefs.capsLockMapping.rawValue; optionEscape = prefs.optionMapping == OptionMapEsc; backtickEscape = prefs.backtickMapEscape
            controlSpace = prefs.overrideControlSpace; hideExtraKeys = prefs.hideExtraKeysWithExternalKeyboard
        }
    }
}

private struct AudioSettingsView: View {
    @AppStorage("LinuxRunnerAudio.enabled") private var enabled = true
    @State private var audio: [String: Any] = [:]
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    var body: some View {
        List {
            Section {
                Toggle("Linux 声音", isOn: $enabled)
            } footer: { Text("通过 iPhone 播放 Linux 程序（浏览器、媒体播放器、游戏）的声音，与其他应用混音。适用于下一个桌面或应用会话。LinuxRunner 在后台时声音停止。") }
            Section("当前会话") {
                valueRow("状态", value: audio["state"] as? String ?? "没有运行中的会话")
                if let played = audio["played_ms"] as? Int, played > 0 {
                    valueRow("Played", value: String(format: "%.1f s", Double(played) / 1000))
                    valueRow("已禁用以降低延迟", value: String(format: "%.1f s", Double(audio["dropped_ms"] as? Int ?? 0) / 1000))
                    valueRow("Underruns", value: "\(audio["underruns"] as? Int ?? 0)")
                }
                if let error = audio["last_error"] as? String, !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.orange) }
            }
            Section("麦克风") { Text("尚不可用：此版本中 Linux 程序无法使用 iPhone 麦克风录音。").font(.footnote).foregroundStyle(.secondary) }
        }
        .navigationTitle("音频")
        .onAppear(perform: refresh).onReceive(timer) { _ in refresh() }
    }
    private func valueRow(_ title: String, value: String) -> some View { HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing) } }
    private func refresh() { audio = LRRuntimeBridge.desktopSessionSummary()["audio"] as? [String: Any] ?? [:] }
}

private struct SharedFoldersView: View {
    @State private var folders: [[String: String]] = LRRuntimeBridge.sharedFolders()
    @State private var picking = false
    @State private var message: String?
    @State private var pendingRemoval: [String: String]?
    @State private var checks: [String: String] = [:]
    @State private var checking: String?
    var body: some View {
        List {
            Section {
                Button { picking = true } label: { Label("添加文件夹…", systemImage: "folder.badge.plus") }.disabled(!LRRuntimeBridge.isRunning())
                if !LRRuntimeBridge.isRunning() { Text("请先启动 Linux 运行时再添加文件夹。").font(.footnote).foregroundStyle(.secondary) }
            } footer: { Text("Linux 程序可在显示的路径访问每个文件夹，在「文件」允许范围内读写。其中新建文件归属默认 Linux 用户。此处移除文件夹仅移除链接，文件仍保留在原处。") }
            Section("共享文件夹") {
                if folders.isEmpty { Text("尚未共享任何文件夹。").foregroundStyle(.secondary) }
                ForEach(folders, id: \.self) { folder in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack { Image(systemName: folder["available"] == "yes" ? "folder.fill" : "exclamationmark.triangle.fill").foregroundStyle(folder["available"] == "yes" ? Color.accentColor : Color.orange); Text(folder["displayName"] ?? folder["name"] ?? "") }
                        Text(folder["mountPoint"] ?? "").font(.caption.monospaced()).textSelection(.enabled)
                        if folder["available"] != "yes" { Text("Unavailable: the folder was moved, its drive is disconnected, or access was revoked. Reconnect it, or remove and add it again.").font(.caption).foregroundStyle(.orange) }
                        if let result = checks[folder["name"] ?? ""] { Text(result).font(.caption.monospaced()).foregroundStyle(.secondary) }
                        Button(checking == folder["name"] ? "Checking…" : "Check Access") {
                            let name = folder["name"] ?? ""; checking = name
                            LRRuntimeBridge.checkSharedFolder(name) { summary in checks[name] = summary; checking = nil }
                        }.font(.caption).buttonStyle(.borderless).disabled(checking != nil || !LRRuntimeBridge.isRunning())
                    }.swipeActions { Button("移除", role: .destructive) { pendingRemoval = folder } }
                }
            }
            if let message { Section { Text(message).font(.footnote) } }
        }
        .navigationTitle("共享文件夹")
        .onAppear { folders = LRRuntimeBridge.sharedFolders() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do { try LRRuntimeBridge.addSharedFolder(url); folders = LRRuntimeBridge.sharedFolders(); message = "Shared at " + (folders.first { $0["path"] == url.path }?["mountPoint"] ?? "/mnt") + "." }
                catch { message = error.localizedDescription }
            case .failure(let error): message = error.localizedDescription
            }
        }
        .alert("移除共享文件夹？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("取消", role: .cancel) { pendingRemoval = nil }
            Button("移除", role: .destructive) { if let name = pendingRemoval?["name"] { LRRuntimeBridge.removeSharedFolder(name) }; pendingRemoval = nil; folders = LRRuntimeBridge.sharedFolders() }
        } message: { Text("Linux programs lose access to \(pendingRemoval?["mountPoint"] ?? "this folder"). The files themselves are not deleted.") }
    }
}

private struct DesktopEnvironmentView: View {
    @AppStorage private var environment: String
    @AppStorage private var hyprlandEffects: String
    init() {
        let key = "LinuxRunnerDesktop.environment." + LRRuntimeBridge.activeRootName()
        let previous = LRRuntimeBridge.activeEnvironmentIsDebian() && !LRRuntimeBridge.activeEnvironmentIsKali() && !LRRuntimeBridge.activeEnvironmentIsUbuntu() ? UserDefaults.standard.string(forKey: "LinuxRunnerDesktop.environment") : nil
        _environment = AppStorage(wrappedValue: previous ?? "linuxrunner", key)
        _hyprlandEffects = AppStorage(wrappedValue: "visual", "LinuxRunnerDesktop.hyprland.effects." + LRRuntimeBridge.activeRootName())
    }
    @State private var installed: [String: Bool] = [:]
    @State private var wayfireDisplayReady = LRRuntimeBridge.wayfireBridgeDependenciesInstalled()
    @State private var installing: String?
    @State private var progress: String?
    @State private var failure: String?
    @State private var pendingInstall: DesktopOption?
    private let distro = DesktopCatalog.activeDistribution()
    // Only desktops this distribution can install and start are listed.
    private var options: [DesktopOption] { DesktopCatalog.offered(distro) }
    private var current: DesktopOption { options.first { $0.id == environment } ?? DesktopCatalog.option("linuxrunner") }
    private func isInstalled(_ id: String) -> Bool { installed[id] ?? DesktopCatalog.isInstalled(id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                hero
                Text("适用于 \(DesktopCatalog.distributionName(distro))".uppercased())
                    .font(.caption.weight(.semibold)).foregroundColor(.secondary).padding(.horizontal, 4)
                VStack(spacing: 10) {
                    ForEach(options) { option in
                        DesktopChoiceCard(option: display(option), distro: distro, selected: current.id == option.id,
                                          installed: isInstalled(option.id), progress: installing == option.id ? (progress ?? "Starting") : nil,
                                          enabled: installing == nil && (isInstalled(option.id) || LRRuntimeBridge.isRunning())) { choose(option) }
                    }
                }
                if current.id == "hyprland" { hyprlandEffectsCard }
                if current.id == "wayfire" && isInstalled("wayfire") && !wayfireDisplayReady && ["debian", "arch", "fedora"].contains(distro) {
                    Button { install(DesktopCatalog.option("wayfire")) } label: {
                        Label(installing == "wayfire" ? "Installing…" : "Install Wayfire display components", systemImage: "display.and.arrow.down")
                            .frame(maxWidth: .infinity).padding(12)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
                    }.disabled(installing != nil || !LRRuntimeBridge.isRunning())
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.orange)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.orange.opacity(0.12)))
                }
                Text(LRRuntimeBridge.isRunning()
                     ? "Applies to the next desktop start; stop a running desktop first to switch. Desktops install from \(DesktopCatalog.distributionName(distro))'s own packages (network needed once). The LinuxRunner Desktop always stays installed as the fallback."
                     : "启动 Linux 以安装桌面。已安装的桌面现在即可选择，将在下次启动桌面时生效")
                    .font(.footnote).foregroundColor(.secondary).padding(.horizontal, 4)
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("桌面环境")
        .onAppear(perform: refresh)
        .confirmationDialog(pendingInstall.map { "Install \($0.title)?" } ?? "", isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }), titleVisibility: .visible) {
            if let option = pendingInstall { Button("安装 \(option.title)") { install(option) } }
            Button("取消", role: .cancel) { pendingInstall = nil }
        } message: { Text("Downloads \(pendingInstall?.title ?? "the desktop") from \(DesktopCatalog.distributionName(distro))'s packages and selects it for the next desktop start.") }
    }

    private var hero: some View {
        HStack(spacing: 16) {
            DesktopBadge(desktopID: current.id, size: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text("「打开桌面」将启动").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                Text(display(current).title).font(.title3.weight(.bold)).foregroundColor(.primary)
                HStack(spacing: 6) {
                    DistroBadge(distributionID: distro, size: 18)
                    Text(DesktopCatalog.distributionName(distro)).font(.caption).foregroundColor(.secondary)
                    if (LRRuntimeBridge.gpuStatus() as? [String: Any])?["device"] as? Bool == true {
                        StatusChip(text: "GPU", color: .green)
                    }
                }
            }
            Spacer()
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(LinearGradient(colors: [Color.accentColor.opacity(0.22), Color(.secondarySystemGroupedBackground)], startPoint: .topLeading, endPoint: .bottomTrailing)))
    }

    private var hyprlandEffectsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Hyprland 特效").font(.subheadline.weight(.semibold))
            Picker("特效", selection: $hyprlandEffects) {
                Text("性能").tag("performance"); Text("均衡").tag("balanced"); Text("视觉").tag("visual")
            }.pickerStyle(.segmented)
            Text("下次会话生效。「性能」关闭特效；「均衡」加入轻微阴影与动画；「视觉」加入模糊效果。软件渲染始终关闭特效。其他 Hyprland 设置会保留。")
                .font(.caption).foregroundColor(.secondary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
    }

    /// Distribution-specific wording for the same desktop.
    private func display(_ option: DesktopOption) -> DesktopOption {
        switch (option.id, distro) {
        case ("linuxrunner", "arch"):
            return DesktopOption(id: option.id, title: option.title, detail: "Openbox 搭配 LXQt 面板与 PCManFM-Qt，启动最快、内存占用最低", experimental: false, lightweight: true)
        case ("xfce", "kali"):
            return DesktopOption(id: option.id, title: "Kali 桌面（Xfce）", detail: "Kali 自带桌面（kali-desktop-xfce），含 Kali 菜单、主题与壁纸", experimental: false, lightweight: false)
        case ("gnome", "ubuntu") where LRRuntimeBridge.activeFlavor() == "zorin":
            return DesktopOption(id: option.id, title: "Zorin 桌面", detail: "Zorin OS 自带桌面：GNOME Shell 搭配 Zorin 菜单、任务栏、桌面图标、平铺与 Zorin 主题，需要普通用户与较大内存", experimental: true, lightweight: false)
        case ("xfce", _):
            return DesktopOption(id: option.id, title: option.title, detail: "来自你所用发行版的 Xfce 桌面：面板、Whisker 风格菜单、Thunar 文件管理器与设置，轻量且熟悉", experimental: false, lightweight: true)
        case ("plasma", "arch"), ("plasma", "fedora"):
            return DesktopOption(id: option.id, title: option.title, detail: "KDE Plasma Wayland：KWin、Plasma 面板、Dolphin、Konsole 与系统设置，需要普通 Linux 用户且内存占用最高", experimental: true, lightweight: false)
        default: return option
        }
    }

    private func refresh() {
        var state: [String: Bool] = [:]
        for option in options { state[option.id] = DesktopCatalog.isInstalled(option.id) }
        installed = state
        wayfireDisplayReady = LRRuntimeBridge.wayfireBridgeDependenciesInstalled()
        if !options.contains(where: { $0.id == environment }) { environment = "linuxrunner" }
    }

    private func choose(_ option: DesktopOption) {
        failure = nil
        if isInstalled(option.id) { withAnimation(.easeInOut(duration: 0.2)) { environment = option.id } }
        else { pendingInstall = option }
    }

    private func install(_ option: DesktopOption) {
        pendingInstall = nil
        guard let installer = DesktopCatalog.installer(option.id) else { environment = option.id; return }
        failure = nil; installing = option.id; progress = "Starting"
        installer({ progress = $0 }) { error in
            installing = nil; progress = nil
            refresh()
            if let error { failure = error.localizedDescription }
            else if isInstalled(option.id) { withAnimation { environment = option.id } }
        }
    }
}
private struct GraphicsSettingsView: View {
    @AppStorage("LinuxRunnerGraphics.mode") private var mode = "mesa-metal-resident"
    @State private var gpuMode = LRRuntimeBridge.gpuMode()
    @State private var gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:]
    @State private var vulkan = LRRuntimeBridge.vulkanEnabled()
    @State private var vulkanInstall: String?
    @State private var vulkanFailure: String?
    @AppStorage("LinuxRunner.developerMode") private var developerMode = false
    @State private var summary: [String: Any] = [:]
    private let refresh = Timer.publish(every: 2, on: .main, in: .common).autoconnect()
    private var processes: [[String: String]] { (summary["processes"] as? [[String: String]]) ?? [] }
    private var deviceActive: Bool { gpu["device"] as? Bool ?? false }
    /// "Apple A17 Pro GPU" from ANGLE's renderer string; the raw detail otherwise.
    private var chipName: String? {
        let detail = gpu["detail"] as? String ?? ""
        guard let range = detail.range(of: #"Renderer: ([^,)]+)"#, options: .regularExpression) else { return nil }
        return String(detail[range]).replacingOccurrences(of: "Renderer: ", with: "")
    }
    private var restartNeeded: Bool { (gpu["restartNeeded"] as? Bool ?? false) || (gpuMode != "metal" && gpuMode != "automatic" && deviceActive) }
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Status at a glance.
                HStack(spacing: 14) {
                    LRIconTile(symbol: deviceActive ? "bolt.fill" : "cpu", colors: deviceActive ? [.green, .teal] : [.gray, Color(.darkGray)], size: 56)
                    VStack(alignment: .leading, spacing: 4) {
                        let running = LRRuntimeBridge.isRunning()
                        Text(deviceActive ? "Metal GPU Active" : running ? "Software Rendering" : "Linux Not Running").font(.title3.weight(.bold))
                        Text(chipName ?? (deviceActive ? "virtual GPU through ANGLE" : running ? "Linux graphics run on the CPU" : "The GPU starts together with Linux")).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        HStack(spacing: 6) {
                            if deviceActive { LRStatusPill(text: "virgl", color: .green); LRStatusPill(text: "ANGLE", color: .teal); LRStatusPill(text: "Metal", color: .blue); LRStatusPill(text: "Experimental", color: .orange) }
                            else if running { LRStatusPill(text: "Mesa", color: .secondary) }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))

                if LRRuntimeBridge.virglCompiledIn() {
                    LRCard(title: "Linux GPU", symbol: "cpu.fill", colors: [.green, .teal], value: ["automatic": "Automatic", "metal": "Metal", "software": "Software"][gpuMode]) {
                        LRChoiceList(choices: [
                            LRChoice(id: "automatic", title: "Automatic", subtitle: "Metal GPU when it starts; software otherwise", symbol: "wand.and.stars"),
                            LRChoice(id: "metal", title: "Metal GPU", subtitle: "Virtual GPU on the iPhone's graphics chip", symbol: "bolt.fill"),
                            LRChoice(id: "software", title: "Software", subtitle: "CPU only; most compatible, slowest", symbol: "cpu"),
                        ], selection: $gpuMode)
                        .onChange(of: gpuMode) { LRRuntimeBridge.setGPUMode($0); gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:] }
                        if restartNeeded { Label("Takes effect after LinuxRunner restarts", systemImage: "arrow.clockwise.circle.fill").font(.footnote.weight(.medium)).foregroundColor(.orange) }
                        LRMoreInfo {
                            Text("Linux gets a virtual GPU through Mesa's virgl driver, translated to Metal by ANGLE. Desktops, Hyprland, Plasma and SteamOS composite with it; each application picks its own renderer below. If the GPU does not start, LinuxRunner uses software and says why.")
                            if let detail = gpu["detail"] as? String, !detail.isEmpty { Text(detail).font(.caption.monospaced()).textSelection(.enabled) }
                        }
                    }
                }

                if LRRuntimeBridge.virglCompiledIn() {
                    LRCard(title: "Vulkan", symbol: "cube.transparent.fill", colors: [.purple, .pink],
                           value: !Self.vulkanDistribution ? "Not for this distribution" : !LRRuntimeBridge.vulkanCompiledIn() ? "Unavailable" : LRRuntimeBridge.vulkanActive() ? "Active" : vulkan ? "On" : "Off") {
                      if !Self.vulkanDistribution {
                        Text("Vulkan and OpenGL 4.6 (Zink) work with Arch Linux ARM, Manjaro, Fedora, openSUSE and NixOS. \(DesktopCatalog.distributionName(DesktopCatalog.activeDistribution()))'s Mesa does not run them on LinuxRunner yet; its apps keep using GPU (Metal) below.")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                      } else if !LRRuntimeBridge.vulkanCompiledIn() {
                        Text("This installation has no Vulkan driver (Frameworks/KosmicKrisp.framework). If you re-signed the app, keep its frameworks when signing.")
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                      } else {
                        Toggle(isOn: $vulkan) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Vulkan for Linux").font(.body.weight(.semibold))
                                Text("Venus on KosmicKrisp (Metal 4). Experimental").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .onChange(of: vulkan) { LRRuntimeBridge.setVulkanEnabled($0) }
                        if vulkan != LRRuntimeBridge.vulkanActive() { Label("Takes effect after LinuxRunner restarts", systemImage: "arrow.clockwise.circle.fill").font(.footnote.weight(.medium)).foregroundColor(.orange) }
                        let status = LRRuntimeBridge.vulkanStatus()
                        if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
                        if let vulkanInstall { Label(vulkanInstall, systemImage: "arrow.down.circle").font(.footnote) }
                        if let vulkanFailure { Label(vulkanFailure, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundColor(.orange) }
                        LRMoreInfo {
                            Text("Linux applications get Vulkan through the distribution's own Mesa Venus driver, run on the iPhone GPU by KosmicKrisp (Mesa's Vulkan driver on Metal). With Vulkan (Zink) below, OpenGL applications use it too: OpenGL 4.6 instead of virgl's. Needs Metal 4: an A14 or later GPU and iOS 26. Tested on a Mac; iPhone results are still being collected. If Vulkan does not start, OpenGL keeps working as before.")
                        }
                      }
                    }
                }

                LRCard(title: "Applications", symbol: "square.stack.3d.up.fill", colors: [.blue, .indigo], value: mode == "mesa" ? "Software" : mode == "zink" ? "Vulkan" : "GPU") {
                    LRChoiceList(choices: [
                        LRChoice(id: "mesa-metal-resident", title: "GPU (Metal)", subtitle: "OpenGL draws run on the GPU; recommended", symbol: "bolt.fill"),
                    ] + ((LRRuntimeBridge.vulkanActive() && Self.vulkanDistribution) || mode == "zink" ? [LRChoice(id: "zink", title: "Vulkan (Zink)", subtitle: "OpenGL 4.6 through Vulkan on the GPU; experimental", symbol: "cube.transparent.fill")] : []) + [
                        LRChoice(id: "mesa", title: "Software (Mesa)", subtitle: "Every draw on the CPU; for troubleshooting", symbol: "cpu"),
                    ] + (developerMode || mode == "mesa-metal-verify" ? [LRChoice(id: "mesa-metal-verify", title: "Metal Verification", subtitle: "Compares each draw with Mesa; diagnostics only", symbol: "checkmark.seal")] : []),
                    selection: $mode)
                    .onChange(of: mode) { if $0 == "zink" { installVulkanDriver() } }
                    LRMoreInfo { Text(description + " Applies to the next desktop start and to applications opened from LinuxRunner; browsers keep software rendering.") }
                }

                LRCard(title: "Live", symbol: "waveform.path.ecg", colors: [.pink, .orange], value: summary["session"] as? Bool == true ? "Desktop running" : "Idle") {
                    if summary["session"] as? Bool == true {
                        Label(routingText, systemImage: "dot.radiowaves.left.and.right").font(.subheadline)
                    } else {
                        Text("Start a desktop to see which renderer it uses.").font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(processes.indices, id: \.self) { index in
                        ProcessGraphicsRow(values: processes[index])
                            .padding(10).background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.tertiarySystemGroupedBackground)))
                    }
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 12).padding(.bottom, 96)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Graphics").navigationBarTitleDisplayMode(.inline)
        .onAppear { summary = LRRuntimeBridge.graphicsSummary(); gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:] }
        .onReceive(refresh) { _ in summary = LRRuntimeBridge.graphicsSummary() }
    }
    /// Distributions whose Mesa ran Vulkan (Venus) and Zink on LinuxRunner (Mac
    /// fixtures, docs/development/ZINK_DISTROS_20261129.md). Debian 13's Mesa
    /// crashes in Zink; the others are untested.
    static var vulkanDistribution: Bool { ["arch", "manjaro", "fedora", "opensuse", "nixos"].contains(DesktopCatalog.activeDistribution()) }
    /// Zink needs the distribution's Venus driver; installed once, on choosing it.
    private func installVulkanDriver() {
        guard vulkanInstall == nil else { return }
        vulkanFailure = nil; vulkanInstall = "Installing the Vulkan driver"
        LRRuntimeBridge.installDesktop("vulkan", progress: { vulkanInstall = $0 }) { error in
            vulkanInstall = nil
            if let error { vulkanFailure = "Vulkan driver: " + error.localizedDescription }
        }
    }
    private var description: String {
        switch mode {
        case "zink": return "OpenGL applications use the distribution's Mesa through Zink on Venus Vulkan, drawn by the iPhone GPU through KosmicKrisp. Falls back to GPU (Metal) when Vulkan is off or the driver is missing."
        case "mesa-metal-resident": return "Supported OpenGL draws run on the iPhone GPU through Metal, with images kept on the GPU between draws. Unsupported operations fall back to software Mesa. Tested on Mac with Blender; device results are still being collected."
        case "mesa-metal-verify": return "Development diagnostics: every Metal draw is compared with Mesa. Much slower; use only to investigate rendering differences."
        default: return "All Linux graphics are rendered by Mesa on the CPU. Most compatible; slowest for 3D applications."
        }
    }
    private var routingText: String {
        guard let line = summary["routing"] as? String else { return "Waiting for the session to report its renderer…" }
        let fields = Dictionary(uniqueKeysWithValues: line.split(separator: " ").compactMap { part -> (String, String)? in
            let pair = part.split(separator: "=", maxSplits: 1); return pair.count == 2 ? (String(pair[0]), String(pair[1])) : nil })
        let active = fields["active"] ?? "?"
        if let reason = fields["reason"] { return "Requested \(fields["requested"] ?? "?"), using software: " + reason.replacingOccurrences(of: "-", with: " ") }
        return active == "mesa" ? "Applications render in software (Mesa)" : (active == "mesa-metal-resident" ? "Applications draw on the Metal GPU" : "Metal verification running")
    }
}
private struct ProcessGraphicsRow: View {
    let values: [String: String]
    private func number(_ key: String) -> Double { Double(values[key] ?? "") ?? 0 }
    var body: some View {
        let metal = number("metal_draws"), mesa = number("mesa_draws"), total = metal + mesa
        let age = Date().timeIntervalSince1970 - number("updated_unix")
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(values["command"] ?? "process").font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer()
                Text(age < 5 ? String(format: "%.0f fps", number("fps")) : "idle").font(.caption.monospacedDigit()).foregroundColor(.secondary)
            }
            ProgressView(value: total > 0 ? metal / total : 0).tint(.green)
            Text(String(format: "%.0f%% of draws on the GPU · %@ GPU, %@ software", total > 0 ? 100 * metal / total : 0, format(metal), format(mesa))).font(.caption).foregroundColor(.secondary)
            if let reasons = values["reasons"], reasons != "none" { Text("Software fallbacks: " + reasons.replacingOccurrences(of: ",", with: ", ")).font(.caption2).foregroundColor(.secondary).lineLimit(2) }
        }.accessibilityElement(children: .combine)
    }
    private func format(_ value: Double) -> String { value >= 10_000 ? String(format: "%.0fk", value / 1000) : String(format: "%.0f", value) }
}
private struct LinuxRunnerAboutView: View {
    @State private var notices = false
    var body: some View { List {
        Section { Text("LinuxRunner").font(.system(size: 30, weight: .bold, design: .rounded)); Text("Local Linux ARM64 userspace for iPhone.").foregroundColor(.secondary) }
        Section("Developer Build") {
            Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"))")
            Text("Source: " + (Bundle.main.object(forInfoDictionaryKey: "LinuxRunnerSourceCommit") as? String ?? "unknown")).font(.caption).textSelection(.enabled)
            Text("Linux userspace → ARM64 interpreter → Linux ABI compatibility → iOS/XNU").font(.caption)
        }
        Section { Button("Third-Party Notices & Credits") { notices = true }; Text("LinuxRunner includes open-source components. Their licenses and attribution remain available; no kernel or virtual machine is booted.").font(.caption).foregroundColor(.secondary) }
    }.navigationTitle("About").sheet(isPresented: $notices) { NoticesView() } }
}

struct GuestCrashListView: View {
    @State private var reports: [GuestCrashReport] = []
    var body: some View {
        List {
            if reports.isEmpty { Text("No guest application failures recorded.").foregroundColor(.secondary) }
            ForEach(reports) { report in
                NavigationLink(destination: GuestCrashDetailView(report: report)) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(report.summary).font(.subheadline)
                        Text(report.timestamp, style: .date).font(.caption).foregroundColor(.secondary)
                        Text("PID \(report.metadata["pid"] ?? "?") · TID \(report.metadata["tid"] ?? "?")").font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            Section { Text(GuestCrashCenter.storageStatus()).font(.footnote).foregroundColor(.secondary); Text("Keeps the latest 20 failures across restarts. Handled guest signals are not crashes. Nonzero exits are labeled separately. Reports omit arbitrary application output and webpage contents.").font(.footnote).foregroundColor(.secondary) }
        }.navigationTitle("Application Crashes")
            .onAppear { reports = GuestCrashCenter.reports() }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LRGuestCrashRecorded"))) { _ in reports = GuestCrashCenter.reports() }
    }
}
struct GuestCrashDetailView: View {
    let report: GuestCrashReport
    var dismissible = false
    @Environment(\.dismiss) private var dismiss
    @State private var share: ExportItem?
    @State private var error: String?
    var body: some View {
        List {
            Section {
                Text(report.summary).font(.headline).textSelection(.enabled)
                Button("Copy Error") { UIPasteboard.general.string = report.summary }
                Button("Copy Full Report") { UIPasteboard.general.string = report.fullText }
                Button("Share Report") { do { share = ExportItem(url: try GuestCrashCenter.export(report)) } catch { self.error = error.localizedDescription } }
                if let error = error { Text(error).foregroundColor(.red) }
            }
            Section("Full Report") { Text(report.fullText).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
        }.navigationTitle("Crash Details")
            .toolbar { if dismissible { Button("Done") { dismiss() } } }
            .sheet(item: $share) { ShareView(item: $0) }
    }
}

/// Simulator layout runs (LR_SIM_NO_SETUP=1) open the tabs directly instead
/// of the first-run setup sheet. Always false on devices.
var simulatorSuppressesSetup: Bool {
    #if targetEnvironment(simulator)
    return ProcessInfo.processInfo.environment["LR_SIM_NO_SETUP"] == "1"
    #else
    return false
    #endif
}

#if targetEnvironment(simulator)
/// Simulator-only workflow driver for reproducing user sequences without
/// touches: LR_SIM_SCRIPT="wait:10;desktop;wait:60;report;close;guitest;…".
/// Calls the same functions as the buttons; never compiled for devices.
enum SimulatorWorkflow {
    private static var started = false
    private static var reports = 0
    private static var installer: DebianInstaller?
    private static var fedoraInstaller: FedoraInstaller?
    @MainActor private static func packageDiscoveryContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
              let environment = manager.environments.first(where: { manager.active($0) }) else { return }
        let root = LRRuntimeBridge.activeRootName()
        manager.refresh()
        for _ in 0..<300 {
            if !manager.discovering && !manager.graphical.isEmpty { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let context = LRRuntimeBridge.applicationDiscoveryContextContract()
        let sample = fm.temporaryDirectory.appendingPathComponent("lr-package-tail-" + UUID().uuidString)
        let link = sample.appendingPathExtension("link")
        var bounded: [String: Bool] = [:]
        do {
            guard !fm.fileExists(atPath: sample.path), fm.createFile(atPath: sample.path, contents: nil) else { throw EnvironmentError.invalidMetadata }
            defer { try? fm.removeItem(at: sample); try? fm.removeItem(at: link) }
            let handle = try FileHandle(forWritingTo: sample)
            let marker = Data("☃PACKAGE_TAIL_OK\n".utf8), size: UInt64 = 64 * 1024 * 1024
            try handle.truncate(atOffset: size); try handle.seek(toOffset: size - UInt64(marker.count))
            try handle.write(contentsOf: marker); try handle.close()
            bounded["large_log_tail"] = LRRuntimeBridge.boundedDiagnosticTail(sample, maxBytes: 18) == "PACKAGE_TAIL_OK\n"
            bounded["allocation_cap"] = LRRuntimeBridge.boundedDiagnosticTail(sample, maxBytes: UInt.max).utf8.count <= 262144
            try fm.createSymbolicLink(at: link, withDestinationURL: sample)
            bounded["symlink_refused"] = LRRuntimeBridge.boundedDiagnosticTail(link, maxBytes: 18).isEmpty
            bounded["directory_refused"] = LRRuntimeBridge.boundedDiagnosticTail(fm.temporaryDirectory, maxBytes: 18).isEmpty
        } catch { bounded["fixture_error"] = false }
        var scans: [[String: Any]] = []
        var reads: [[String: Any]] = []
        let observer = NotificationCenter.default.addObserver(forName: Notification.Name("LRSimulatorApplicationDiscovery"), object: nil, queue: .main) { note in
            if let values = note.userInfo as? [String: Any] { scans.append(values) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let readObserver = NotificationCenter.default.addObserver(forName: Notification.Name("LRSimulatorPackageResultRead"), object: nil, queue: .main) { note in
            if let values = note.userInfo as? [String: Any] { reads.append(values) }
        }
        defer { NotificationCenter.default.removeObserver(readObserver) }
        var gaps: [Double] = []
        var previous = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.02, repeats: true) { _ in
            let now = ProcessInfo.processInfo.systemUptime
            gaps.append((now - previous) * 1000); previous = now
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate() }
        var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        let page = PackageView(environment: environment, manager: manager, run: { _ in })
        let host = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
        host.overrideUserInterfaceStyle = .dark
        top?.present(host, animated: false)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        // Cold Simulator presentation can defer onAppear; wait for actual
        // discovery/read events, rather than treating a fixed sleep as proof.
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while (scans.isEmpty || reads.isEmpty) && ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let mainScans = scans.filter { $0["mainThread"] as? Bool == true }
        let contextsRestored = context["terminal_context_restored"] as? Bool == true && context["graphical_context_restored"] as? Bool == true
        let readsOffMain = !reads.isEmpty && reads.allSatisfy { $0["mainThread"] as? Bool == false }
        let pass = mainScans.isEmpty && !scans.isEmpty && !manager.graphical.isEmpty && root == LRRuntimeBridge.activeRootName() && contextsRestored && readsOffMain && bounded.count == 4 && bounded.values.allSatisfy({ $0 })
        let value: [String: Any] = ["status": pass ? "PASS" : "FAIL", "context": context, "bounded_log": bounded, "result_reads": reads, "scope": "Actual native Package Center presentation and guest VFS discovery on Simulator; not physical iPad freeze qualification", "root": root, "cached_applications": manager.graphical.count, "scans": scans, "main_thread_scans": mainScans.count, "main_runloop_max_gap_ms": gaps.max() ?? 0, "main_runloop_samples": gaps.count, "physical_device": false]
        let path = docs.appendingPathComponent("Diagnostics/package-discovery-contract.json")
        try? fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) { try? data.write(to: path, options: .atomic) }
        host.dismiss(animated: false)
    }
    @MainActor private static func desktopSessionContract(desktop: @escaping () -> Void) async {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let folder = docs.appendingPathComponent("Diagnostics")
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let ack = folder.appendingPathComponent("desktop-host-probe.json")
        try? fm.removeItem(at: ack)
        for phase in 1...4 { try? fm.removeItem(at: folder.appendingPathComponent("desktop-native-state-\(phase).json")) }
        try? fm.removeItem(at: folder.appendingPathComponent("desktop-native-contract.json"))
        var checks: [String: Bool] = [:]
        func session() -> [AnyHashable: Any] { LRRuntimeBridge.desktopSessionSummary() }
        func record(_ phase: Int) {
            let value: [String: Any] = ["phase": phase, "session": session(), "input": LRRuntimeBridge.inputDiagnostics(), "application_state": UIApplication.shared.applicationState.rawValue, "graphics": LRRuntimeBridge.graphicsSummary(), "tasks": LRRuntimeBridge.taskSnapshot(), "physical_device": false, "timestamp": Date().timeIntervalSince1970]
            if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) {
                try? data.write(to: folder.appendingPathComponent("desktop-native-state.json"), options: .atomic)
                try? data.write(to: folder.appendingPathComponent("desktop-native-state-\(phase).json"), options: .atomic)
            }
        }
        func waitFor(_ seconds: Int, _ predicate: () -> Bool) async -> Bool {
            let deadline = ProcessInfo.processInfo.systemUptime + Double(seconds)
            while ProcessInfo.processInfo.systemUptime < deadline {
                if predicate() { return true }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            return predicate()
        }
        func ready() -> Bool {
            let s = session()
            return s["alive"] as? Bool == true && s["connected"] as? Bool == true && (s["state"] as? String ?? "").hasPrefix("Ready")
        }
        desktop()
        checks["initial_ready_and_painted"] = await waitFor(300, ready)
        record(1)
        if checks["initial_ready_and_painted"] == true {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            NotificationCenter.default.post(name: Notification.Name("LRSimulatorClose"), object: nil)
            checks["viewer_detach_keeps_desktop"] = await waitFor(20) { session()["alive"] as? Bool == true && session()["connected"] as? Bool == false }
            record(2)
            // Host coordination only: the probe itself must prove typed guest
            // commands, real window movement and a fresh RFB connection.
            checks["host_probe_completed"] = await waitFor(180) { fm.fileExists(atPath: ack.path) }
            let result = (try? Data(contentsOf: ack)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            checks["real_pointer_keyboard_and_rfb_reconnect"] = result?["status"] as? String == "PASS"
            desktop()
            checks["native_reconnect_ready"] = await waitFor(60, ready)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            record(3)
            // Public UIKit responder-chain test, after the host probe leaves a
            // real normal-user xterm focused. This is not physical HID input.
            let token = "keyboard-responder-" + UUID().uuidString.lowercased()
            let account = LRRuntimeBridge.linuxAccounts().first { $0["name"] == LRRuntimeBridge.defaultLinuxUser() }
            let home = account?["home"] ?? ""
            let before = LRRuntimeBridge.inputDiagnostics()
            let command = "printf 'UIKIT_RESPONDER_OK\\n' >~/\(token)\n"
            let accepted = UIApplication.shared.sendAction(NSSelectorFromString("insertText:"), to: nil, from: command, for: nil)
            let proof = LRRuntimeBridge.rootURL(LRRuntimeBridge.activeRootName()).appendingPathComponent("data" + home).appendingPathComponent(token)
            var executed = false
            if !home.isEmpty { executed = await waitFor(20) { (try? String(contentsOf: proof, encoding: .utf8)) == "UIKIT_RESPONDER_OK\n" } }
            let keyboard: [String: Any] = ["status": before["keyboard_first_responder"] as? Bool == true && accepted && executed ? "PASS" : "FAIL", "surface_first_responder": before["keyboard_first_responder"] as? Bool ?? false, "responder_action_accepted": accepted, "typed_guest_command_executed": executed, "physical_keyboard": false, "scope": "UIKit responder action through production text input and RFB to a normal-user X11 terminal"]
            if let data = try? JSONSerialization.data(withJSONObject: keyboard, options: .prettyPrinted) { try? data.write(to: folder.appendingPathComponent("keyboard-responder-contract.json"), options: .atomic) }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            LRRuntimeBridge.stopDesktopSession()
            checks["explicit_stop"] = await waitFor(60) { session()["alive"] as? Bool == false }
            record(4)
            let displayNames: Set<String> = ["Xvfb", "x11vnc", "openbox", "lxpanel", "pcmanfm", "xterm"]
            checks["owned_display_children_cleaned"] = !LRRuntimeBridge.taskSnapshot().contains { displayNames.contains($0["name"] as? String ?? "") && $0["state"] as? String != "Z" }
        }
        let value: [String: Any] = ["status": checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "physical_device": false]
        if let data = try? JSONSerialization.data(withJSONObject: value, options: .prettyPrinted) {
            try? data.write(to: folder.appendingPathComponent("desktop-native-contract.json"), options: .atomic)
        }
    }
    @MainActor private static func fedoraContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        var checks: [String: Bool] = [:]
        var failure: String?
        let root = LRRuntimeBridge.activeRootName()
        let exchange = LRRuntimeBridge.exchangeURL(root)
        let proof = "fedora-native-" + UUID().uuidString.lowercased()
        do {
            guard LRRuntimeBridge.activeEnvironmentIsFedora() else { throw FedoraInstallError.failure("The active environment is not Fedora.") }
            checks["fedora_identity"] = true
            if let expected = ProcessInfo.processInfo.environment["LR_SIM_EXPECT_DEFAULT_USER"] {
                checks["default_user_survived_relaunch"] = LRRuntimeBridge.defaultLinuxUser() == expected
            }
            let initialized = LRRuntimeBridge.rootURL(root).appendingPathComponent("data/var/lib/linuxrunner/initialized")
            for _ in 0..<180 {
                if fm.fileExists(atPath: initialized.path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            checks["first_start_validated"] = fm.fileExists(atPath: initialized.path)
            guard checks["first_start_validated"] == true else { throw FedoraInstallError.failure("Fedora first-start validation did not complete.") }
            let user = "lrfedora902"
            if !LRRuntimeBridge.linuxAccounts().contains(where: { $0["name"] == user }) {
                let error: Error? = await withCheckedContinuation { continuation in
                    LRRuntimeBridge.createLinuxUser(user, password: "simulator-test-password", administrator: true, progress: { _ in }) { continuation.resume(returning: $0) }
                }
                if let error { throw error }
            }
            try LRRuntimeBridge.setDefaultLinuxUser(user)
            checks["default_user"] = LRRuntimeBridge.defaultLinuxUser() == user
            _ = try LRRuntimeBridge.prepareApplicationSupport()
            let script = """
            set -eu
            cd /home/mobile/Downloads/.linuxrunner/gui
            /bin/sh ./package-manager.sh diagnose
            /bin/sh ./package-manager.sh installed
            grep -q '^bash' package-state.tsv
            /bin/sh ./package-manager.sh search bash
            grep -q '^bash' package-state.tsv
            /bin/sh ./package-manager.sh details bash
            rpm -q bash
            curl --fail --silent --show-error --max-time 45 https://example.com/ >/home/mobile/Downloads/fedora-https.html
            printf 'PACKAGE_CHECKS_OK\\n' >/home/mobile/Downloads/\(proof)-packages.ok
            """
            let process = LRRuntimeBridge.terminal(forCommand: ["/bin/sh", "-ec", script], directory: "/")
            for _ in 0..<300 {
                if fm.fileExists(atPath: exchange.appendingPathComponent(proof + "-packages.ok").path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            _ = process
            checks["native_package_operations_and_https"] = (try? String(contentsOf: exchange.appendingPathComponent(proof + "-packages.ok"), encoding: .utf8)) == "PACKAGE_CHECKS_OK\n"
            let login = try LRRuntimeBridge.terminal(forLinuxUser: user)
            login.sendSessionInput("test \"$(id -u)\" -ge 1000 && printf 'NORMAL_USER_OK\\n' >\"$HOME/\(proof)-user.ok\"; exit\n")
            let userFile = LRRuntimeBridge.rootURL(root).appendingPathComponent("data/home/\(user)/\(proof)-user.ok")
            for _ in 0..<60 {
                if fm.fileExists(atPath: userFile.path) { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            _ = login
            checks["normal_user_interactive_login"] = (try? String(contentsOf: userFile, encoding: .utf8)) == "NORMAL_USER_OK\n"
            manager.refresh()
            checks["catalog_identity"] = manager.environments.contains { $0.rootfsName == root && $0.distributionID == "fedora" && $0.packageManager == "dnf" }
        } catch { failure = error.localizedDescription }
        let result: [String: Any] = ["status": failure == nil && !checks.isEmpty && checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "error": failure ?? "", "physical_device": false]
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
            let url = documents.appendingPathComponent("Diagnostics/fedora-native-contract.json")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
    @MainActor private static func deletionContract(_ manager: EnvironmentManager) async {
        let fm = FileManager.default
        let root = "delete-test-" + UUID().uuidString.lowercased()
        let original = Set(LRRuntimeBridge.rootNames())
        let next = LRRuntimeBridge.nextRootName()
        var checks: [String: Bool] = [:]
        do {
            let failure: Error? = await withCheckedContinuation { continuation in
                LRRuntimeBridge.createEnvironment(root) { continuation.resume(returning: $0) }
            }
            if let failure { throw failure }
            let environment = LinuxEnvironment(name: "Deletion contract fixture", rootfsName: root)
            manager.acceptInstalled(environment)
            let exchange = LRRuntimeBridge.exchangeURL(root)
            try fm.createDirectory(at: exchange, withIntermediateDirectories: true)
            let shared = fm.temporaryDirectory.appendingPathComponent(root + "-external")
            try fm.createDirectory(at: shared, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: shared) }
            let sentinel = shared.appendingPathComponent("keep.txt")
            try Data("USER_SHARED_DATA".utf8).write(to: sentinel)
            let appShared = LRRuntimeBridge.sharedExchangeURL(root)
            try fm.createDirectory(at: appShared, withIntermediateDirectories: true)
            let appSentinel = appShared.appendingPathComponent("keep.txt")
            try Data("APP_SHARED_DATA".utf8).write(to: appSentinel)
            defer { try? fm.removeItem(at: appShared) }
            try fm.createSymbolicLink(at: exchange.appendingPathComponent("linked-folder"), withDestinationURL: shared)
            try fm.createSymbolicLink(at: LRRuntimeBridge.rootURL(root).appendingPathComponent("data/linked-folder"), withDestinationURL: shared)
            checks["mounted_root_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason(LRRuntimeBridge.activeRootName()) != nil
            checks["path_traversal_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason("../" + root) != nil
            LRRuntimeBridge.setNextRootName(root)
            checks["selected_next_root_blocked"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) != nil
            LRRuntimeBridge.setNextRootName(next)
            checks["inactive_root_allowed"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) == nil
            manager.delete(environment)
            for _ in 0..<600 {
                if !manager.busy { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            checks["root_removed"] = !fm.fileExists(atPath: LRRuntimeBridge.rootURL(root).path)
            checks["exchange_removed"] = !fm.fileExists(atPath: exchange.path)
            checks["other_roots_kept"] = Set(LRRuntimeBridge.rootNames()) == original
            checks["shared_target_kept"] = (try Data(contentsOf: sentinel)) == Data("USER_SHARED_DATA".utf8)
            checks["ios_files_shared_folder_kept"] = (try Data(contentsOf: appSentinel)) == Data("APP_SHARED_DATA".utf8)
            checks["catalog_updated"] = !(try EnvironmentCatalog.read(LRRuntimeBridge.catalogURL())).environments.contains { $0.rootfsName == root }
            checks["repeated_delete_rejected"] = LRRuntimeBridge.environmentDeletionUnavailableReason(root) != nil
            checks["next_launch_preserved"] = LRRuntimeBridge.nextRootName() == next
        } catch { checks["exception_free"] = false }
        let result: [String: Any] = ["status": !checks.isEmpty && checks.values.allSatisfy({ $0 }) ? "PASS" : "FAIL", "checks": checks, "physical_device": false]
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first,
           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
            let url = documents.appendingPathComponent("Diagnostics/distribution-delete-contract.json")
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
    static func start(desktop: @escaping () -> Void, guiTest: @escaping () -> Void, manager: EnvironmentManager,
                      terminal: @escaping () -> Void = {}, type: @escaping (String) -> Void = { _ in }, tab: @escaping (Int) -> Void = { _ in }) {
        guard !started, let script = ProcessInfo.processInfo.environment["LR_SIM_SCRIPT"] else { return }
        started = true
        var delay = 0.0
        for step in script.split(separator: ";").map(String.init) {
            if step.hasPrefix("wait:") { delay += Double(step.dropFirst(5)) ?? 0; continue }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "workflow step \(step)")
                if step.hasPrefix("tab:") { tab(Int(step.dropFirst(4)) ?? 0); return }
                if step.hasPrefix("type:") { type(String(step.dropFirst(5)) + "\n"); return }
                switch step {
                case "distribution-delete-contract":
                    Task { @MainActor in await deletionContract(manager) }
                case "fedora-contract":
                    Task { @MainActor in await fedoraContract(manager) }
                case "fedora-desktop-install":
                    guard LRRuntimeBridge.activeEnvironmentIsFedora() else { break }
                    LRRuntimeBridge.prepareDesktopProfile({ stage in
                        LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "Fedora desktop: " + stage)
                    }) { error in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                        let result: [String: Any] = ["status": error == nil ? "PASS" : "FAIL", "error": error?.localizedDescription ?? "", "scope": "Production desktop profile installer; rendering tested separately", "physical_device": false]
                        let url = documents.appendingPathComponent("Diagnostics/fedora-desktop-install.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) { try? data.write(to: url, options: .atomic) }
                    }
                case "network-contract":
                    let model = HostNetworkStatus(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "before start"); model.start(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "after start")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        var result: [String: Any] = ["environment": "iOS Simulator native public Network/getifaddrs APIs", "status": model.status == "Waiting for system path" || model.addresses.isEmpty ? "FAIL" : "PASS", "path": model.status, "connection": model.connection, "address_count": model.addresses.count, "available_interface_count": model.availableInterfaces.count, "details": model.details, "physical_device": false]
                        let abi = LRRuntimeBridge.networkABIContract(); result["linuxABI"] = abi
                        if abi["status"] as? String != "PASS" { result["status"] = "FAIL" }
                        LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "timer fired"); model.stop(); LRRuntimeBridge.desktopTrace("network-test", result: "info", detail: "monitor stopped")
                        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                           let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) {
                            let url = documents.appendingPathComponent("Diagnostics/network-contract.json")
                            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try? data.write(to: url, options: .atomic)
                        }
                    }
                case "desktop-files-contract":
                    LRRuntimeBridge.runDesktopFilesContract { result in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first, let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) else { return }
                        let url = documents.appendingPathComponent("Diagnostics/desktop-files-contract.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? data.write(to: url, options: .atomic)
                    }
                case "external-contract":
                    LRRuntimeBridge.runExternalDisplayContract { result in
                        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                              let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) else { return }
                        let url = documents.appendingPathComponent("Diagnostics/external-display-contract.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? data.write(to: url, options: .atomic)
                        LRRuntimeBridge.desktopTrace("simulator", result: result["status"] as? String == "PASS" ? "ok" : "fail", detail: "external display component contract completed")
                    }
                case "terminal": terminal()
                case "taskmanager":
                    // The desktop menu's Task Manager, over whatever is in front.
                    var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
                    while let next = top?.presentedViewController { top = next }
                    top?.present(LinuxRunnerShell.makeTaskManagerController(), animated: true)
                case "jit-status", "gpu-status":
                    // Settings › Execution Engine or › Graphics, over whatever is in front.
                    var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
                    while let next = top?.presentedViewController { top = next }
                    let page: AnyView = step == "jit-status" ? AnyView(ExecutionEngineView()) : AnyView(GraphicsSettingsView())
                    let host = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
                    host.overrideUserInterfaceStyle = .dark
                    top?.present(host, animated: true)
                case "desktop": desktop()
                case "desktop-session-contract":
                    Task { @MainActor in await desktopSessionContract(desktop: desktop) }
                case "package-discovery-contract":
                    Task { @MainActor in await packageDiscoveryContract(manager) }
                case "desktop-stop": LRRuntimeBridge.stopDesktopSession()
                case "desktop-state":
                    if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                        let result: [String: Any] = ["session": LRRuntimeBridge.desktopSessionSummary(), "graphics": LRRuntimeBridge.graphicsSummary(), "tasks": LRRuntimeBridge.taskSnapshot(), "physical_device": false, "timestamp": Date().timeIntervalSince1970]
                        let url = documents.appendingPathComponent("Diagnostics/desktop-native-state.json")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if let data = try? JSONSerialization.data(withJSONObject: result, options: .prettyPrinted) { try? data.write(to: url, options: .atomic) }
                    }
                case "guitest": guiTest()
                case "install-fedora":
                    let fedora = FedoraInstaller(); fedoraInstaller = fedora
                    fedora.install { environment in
                        manager.acceptInstalled(environment); LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "fedora installed root=\(environment.rootfsName)")
                    }
                case "install-debian":
                    // The app's own Debian installer (download, verify, bootstrap), then
                    // selected for the next launch, as the setup wizard does.
                    let debian = DebianInstaller(); installer = debian
                    debian.install { environment in
                        manager.acceptInstalled(environment); LRRuntimeBridge.setNextRootName(environment.rootfsName)
                        LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "debian installed root=\(environment.rootfsName)")
                    }
                case "close": NotificationCenter.default.post(name: Notification.Name("LRSimulatorClose"), object: nil)
                case "retry": NotificationCenter.default.post(name: Notification.Name("LRSimulatorRetry"), object: nil)
                case "share":
                    // Same call the Files picker result goes to (the picker UI itself is skipped).
                    if let path = ProcessInfo.processInfo.environment["LR_SIM_SHARE_PATH"] {
                        do { try LRRuntimeBridge.addSharedFolder(URL(fileURLWithPath: path, isDirectory: true)); LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "shared \(path)") }
                        catch { LRRuntimeBridge.desktopTrace("simulator", result: "fail", detail: "share failed: \(error.localizedDescription)") }
                    }
                case "user":
                    // A normal default Linux user, as on the iPhone (account tools install if missing).
                    let name = ProcessInfo.processInfo.environment["LR_SIM_USER"] ?? "lrsim"
                    LRRuntimeBridge.createLinuxUser(name, password: "lrsim-password", administrator: false, progress: { _ in }) { error in
                        if let error { LRRuntimeBridge.desktopTrace("simulator", result: "fail", detail: "user failed: \(error.localizedDescription)"); return }
                        try? LRRuntimeBridge.setDefaultLinuxUser(name); LRRuntimeBridge.desktopTrace("simulator", result: "ok", detail: "default user \(name)")
                    }
                case "checkshare":
                    for folder in LRRuntimeBridge.sharedFolders() {
                        let name = folder["name"] ?? ""
                        LRRuntimeBridge.checkSharedFolder(name) { summary in
                            guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                            let line = "\(folder["mountPoint"] ?? "") available=\(folder["available"] ?? "?")\n\(summary)\n"
                            let file = documents.appendingPathComponent("Diagnostics/share-check-\(name).txt")
                            try? line.write(to: file, atomically: true, encoding: .utf8)
                            LRRuntimeBridge.desktopTrace("simulator", result: "info", detail: "share check \(name) done")
                        }
                    }
                case "report":
                    LRRuntimeBridge.exportDesktopReport { url in
                        guard let url, let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                        reports += 1
                        let destination = documents.appendingPathComponent("Diagnostics/simulator-report-\(reports).txt")
                        try? FileManager.default.removeItem(at: destination)
                        try? FileManager.default.copyItem(at: url, to: destination)
                    }
                default: break
                }
            }
            delay += 0.5
        }
    }
}
#endif

// MARK: - Installation progress (account tools, desktop components, KDE Plasma)
// LRRuntimeBridge posts LRInstallProgressNotification from the real installer
// state: stage lines, Debian's configured/total packages, apt's own percentages.
// The card shows a percentage only when the installer measured one.
final class InstallMonitor: ObservableObject {
    struct State {
        var title: String, stage: String, detail: String, fraction: Double, elapsed: Double, phase: String, error: String?, log: String?
        var steps: [String] = [], kind: String = ""
    }
    static let shared = InstallMonitor()
    @Published var state: State?
    private var hide: DispatchWorkItem?
    private init() {
        NotificationCenter.default.addObserver(forName: Notification.Name("LRInstallProgressNotification"), object: nil, queue: .main) { [weak self] note in
            guard let self, let info = note.userInfo else { return }
            let state = State(title: info["title"] as? String ?? "Installing", stage: info["stage"] as? String ?? "",
                              detail: info["detail"] as? String ?? "", fraction: (info["fraction"] as? NSNumber)?.doubleValue ?? -1,
                              elapsed: (info["elapsed"] as? NSNumber)?.doubleValue ?? 0, phase: info["phase"] as? String ?? "running",
                              error: info["error"] as? String, log: info["log"] as? String,
                              steps: info["steps"] as? [String] ?? [], kind: info["kind"] as? String ?? "")
            self.hide?.cancel()
            self.state = state
            if state.phase == "succeeded" {
                let work = DispatchWorkItem { [weak self] in if self?.state?.phase == "succeeded" { self?.state = nil } }
                self.hide = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
            }
        }
    }
    func dismiss() { state = nil }
}

// Installation progress: a compact floating card. Collapsed it is one line
// (step, percentage ring); tap to expand for the package being processed,
// download/install segments and the finished steps. Every number comes from
// the package manager (see RuntimeBridge runSupportInstall); without one the
// bar shows activity instead of a guess.
struct InstallProgressCard: View {
    @ObservedObject private var monitor = InstallMonitor.shared
    @State private var expanded = false
    @State private var showLog = false
    @State private var sweep = false
    private func clock(_ seconds: Double) -> String { String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60) }
    private func tint(_ state: InstallMonitor.State) -> Color { state.phase == "failed" ? .orange : state.phase == "succeeded" ? .green : .accentColor }

    @ViewBuilder private func ring(_ state: InstallMonitor.State) -> some View {
        ZStack {
            Circle().stroke(tint(state).opacity(0.18), lineWidth: 4)
            if state.phase == "succeeded" {
                Image(systemName: "checkmark").font(.system(size: 14, weight: .bold)).foregroundColor(.green)
            } else if state.phase == "failed" {
                Image(systemName: "exclamationmark").font(.system(size: 15, weight: .bold)).foregroundColor(.orange)
            } else if state.fraction >= 0 {
                Circle().trim(from: 0, to: max(0.02, state.fraction)).stroke(tint(state), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90)).animation(.easeOut(duration: 0.4), value: state.fraction)
                Text("\(Int(state.fraction * 100))").font(.system(size: 11, weight: .semibold).monospacedDigit())
            } else {
                Circle().trim(from: 0, to: 0.28).stroke(tint(state), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(sweep ? 360 : 0))
                    .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: sweep)
                    .onAppear { sweep = true }
            }
        }
        .frame(width: 34, height: 34)
    }

    // Download and install are separate phases with their own real percentage;
    // two segments show which one is running instead of a bar that restarts.
    @ViewBuilder private func bar(_ state: InstallMonitor.State) -> some View {
        let downloading = state.kind == "download", installing = state.kind == "install"
        HStack(spacing: 4) {
            segment(fill: installing ? 1 : downloading ? state.fraction : -1, label: "Download", active: downloading, done: installing)
            segment(fill: installing ? state.fraction : downloading ? 0 : -1, label: "Install", active: installing, done: false)
        }
    }
    @ViewBuilder private func segment(fill: Double, label: String, active: Bool, done: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    if fill >= 0 {
                        Capsule().fill(LinearGradient(colors: [.accentColor, .accentColor.opacity(0.7)], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(fill > 0 ? 6 : 0, geo.size.width * fill)).animation(.easeOut(duration: 0.4), value: fill)
                    }
                }
            }
            .frame(height: 6)
            HStack(spacing: 3) {
                if done { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
                Text(label)
            }
            .font(.caption2.weight(active ? .semibold : .regular)).foregroundColor(active || done ? .primary : .secondary)
        }
    }

    var body: some View {
        if let state = monitor.state {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ring(state)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(state.phase == "succeeded" ? "Installation complete" : state.phase == "failed" ? "Stopped: \(state.stage)"
                             : (state.stage == state.title && !state.detail.isEmpty) ? state.detail : state.stage)
                            .font(.caption).foregroundColor(.secondary).lineLimit(expanded ? 3 : 1)
                    }
                    Spacer(minLength: 4)
                    Text(clock(state.elapsed)).font(.caption.monospacedDigit()).foregroundColor(.secondary).accessibilityLabel("Elapsed \(Int(state.elapsed)) seconds")
                    if state.phase != "succeeded" {
                        Image(systemName: "chevron.up").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { expanded.toggle() } }

                if state.phase == "running" && expanded {
                    if state.fraction >= 0 && !state.kind.isEmpty { bar(state) }
                    if !state.detail.isEmpty {
                        Label(state.detail, systemImage: state.kind == "download" ? "arrow.down.circle" : "shippingbox")
                            .font(.caption.monospacedDigit()).foregroundColor(.secondary).lineLimit(2)
                    }
                    let finished = state.steps.dropLast()
                    if !finished.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(finished.suffix(4).enumerated()), id: \.offset) { _, step in
                                Label(step, systemImage: "checkmark.circle.fill").font(.caption2).foregroundColor(.secondary).lineLimit(1)
                                    .labelStyle(TintedIconLabel(tint: .green))
                            }
                        }
                    }
                    Label("Keep LinuxRunner open until it finishes", systemImage: "iphone").font(.caption2).foregroundColor(.secondary)
                }
                if let error = state.error {
                    Text(error).font(.footnote).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 16) {
                        if let log = state.log, !log.isEmpty { Button(showLog ? "Hide Details" : "Show Details") { showLog.toggle() } }
                        Button("Dismiss") { monitor.dismiss() }
                    }.font(.footnote.weight(.semibold))
                    if showLog, let log = state.log { ScrollView { Text(log).font(.caption2.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 160) }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.primary.opacity(0.06)))
            .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
            .padding(.horizontal, 14).padding(.bottom, 92)
            .accessibilityElement(children: .contain)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .onChange(of: state.phase) { phase in if phase == "failed" { expanded = true } }
        }
    }
}
private struct TintedIconLabel: LabelStyle {
    let tint: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.foregroundColor(tint); configuration.title }
    }
}

// MARK: - Task Manager
// Live guest processes from the runtime's own process table (LRRuntimeBridge
// taskSnapshot). CPU: change in each process's user+system time over the
// sampling interval, as a percentage of one CPU core (host-measured thread
// time). Memory: private anonymous guest pages per process (shared mappings
// are listed separately because every process mapping them would count them),
// plus the whole app's footprint as iOS accounts it. No value is estimated.
// The app's own dark style: black background, iOS dark grouped cards, white
// text and the app accent blue.
private enum TaskStyle {
    static let base = Color.black
    static let panel = Color(red: 0x1c / 255, green: 0x1c / 255, blue: 0x1e / 255)
    static let line = Color(red: 0x2c / 255, green: 0x2c / 255, blue: 0x2e / 255)
    static let text = Color.white
    static let dim = Color(red: 0x8e / 255, green: 0x8e / 255, blue: 0x93 / 255)
    static let frost = Color(red: 0.36, green: 0.68, blue: 0.98)
    static let blue = Color(red: 0.12, green: 0.30, blue: 0.52)
    static let green = Color(red: 0x30 / 255, green: 0xd1 / 255, blue: 0x58 / 255)
    static let yellow = Color(red: 0xff / 255, green: 0xd6 / 255, blue: 0x0a / 255)
    static let red = Color(red: 0xff / 255, green: 0x45 / 255, blue: 0x3a / 255)
}

private struct GuestProcess: Identifiable {
    let id: Int, ppid: Int, uid: Int, name: String, state: String, threads: Int
    let cpuMs: Int, privateKB: Int, sharedKB: Int, mappedKB: Int
    var cpuPercent: Double = 0
    init(_ d: [String: Any]) {
        id = d["pid"] as? Int ?? 0; ppid = d["ppid"] as? Int ?? 0; uid = d["uid"] as? Int ?? 0
        name = d["name"] as? String ?? "?"; state = d["state"] as? String ?? "?"; threads = d["threads"] as? Int ?? 0
        cpuMs = d["cpu_ms"] as? Int ?? 0; privateKB = d["anonymous_kb"] as? Int ?? 0
        sharedKB = d["shared_kb"] as? Int ?? 0; mappedKB = d["mapped_kb"] as? Int ?? 0
    }
    var stateName: String { ["R": "Running", "S": "Sleeping", "T": "Stopped", "Z": "Zombie"][state] ?? state }
}

@MainActor private final class TaskSampler: ObservableObject {
    @Published var processes: [GuestProcess] = []
    @Published var cpuHistory: [Double] = []
    @Published var memoryHistory: [Double] = []
    @Published var footprint: UInt64 = 0
    private var previous: [Int: Int] = [:]
    private var previousTime = Date()
    static let interval = 2.0
    func sample() {
        let now = Date(), elapsedMs = max(now.timeIntervalSince(previousTime) * 1000, 1)
        var list = LRRuntimeBridge.taskSnapshot().map(GuestProcess.init)
        for i in list.indices {
            if let before = previous[list[i].id] { list[i].cpuPercent = max(0, Double(list[i].cpuMs - before) / elapsedMs * 100) }
        }
        previous = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0.cpuMs) })
        previousTime = now
        processes = list
        footprint = LRRuntimeBridge.appFootprintBytes()
        cpuHistory = Array((cpuHistory + [list.reduce(0) { $0 + $1.cpuPercent }]).suffix(60))
        memoryHistory = Array((memoryHistory + [Double(list.reduce(0) { $0 + $1.privateKB }) / 1024]).suffix(60))
    }
}

/// Line chart with a soft gradient fill; scales to its own peak (minimum 1).
private struct AreaChart: View {
    let values: [Double]; let color: Color
    var body: some View {
        GeometryReader { geo in
            let top = max(values.max() ?? 1, 1)
            let points = values.enumerated().map { i, v in
                CGPoint(x: geo.size.width * CGFloat(i) / CGFloat(max(values.count - 1, 1)), y: geo.size.height * (1 - CGFloat(v / top)) )
            }
            ZStack {
                // Grid
                Path { p in for f in [0.25, 0.5, 0.75] { p.move(to: CGPoint(x: 0, y: geo.size.height * f)); p.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height * f)) } }
                    .stroke(TaskStyle.line, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                if points.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: geo.size.height)); points.forEach { p.addLine(to: $0) }
                        p.addLine(to: CGPoint(x: points[points.count - 1].x, y: geo.size.height)); p.closeSubpath()
                    }.fill(LinearGradient(colors: [color.opacity(0.35), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    Path { p in p.move(to: points[0]); points.dropFirst().forEach { p.addLine(to: $0) } }
                        .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    Circle().fill(color).frame(width: 7, height: 7).position(points[points.count - 1])
                }
            }
        }
    }
}

/// Circular gauge: fraction 0...1 of the ring, value text in the middle.
private struct RingGauge: View {
    let fraction: Double; let value: String; let label: String; let colors: [Color]
    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle().stroke(TaskStyle.line, lineWidth: 10)
                Circle().trim(from: 0, to: CGFloat(min(max(fraction, 0), 1)))
                    .stroke(AngularGradient(colors: colors + [colors[0]], center: .center), style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.6), value: fraction)
                Text(value).font(.system(.title3, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.text).minimumScaleFactor(0.6).padding(12)
            }
            .frame(width: 104, height: 104)
            Text(label).font(.caption).foregroundColor(TaskStyle.dim).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Rounded tile identifying a process: a symbol for well-known programs,
/// otherwise its initial on a colour derived from the name.
private struct ProcessGlyph: View {
    let name: String
    private var symbol: String? {
        let n = name.lowercased()
        if ["bash", "sh", "zsh", "dash", "fish", "ash", "login", "su", "sudo"].contains(n) { return "terminal.fill" }
        if n.hasPrefix("xorg") || n.hasPrefix("xvfb") || n == "x11vnc" || n.hasPrefix("xwayland") { return "display" }
        if n.contains("firefox") || n.contains("chrom") || n.contains("browser") { return "globe" }
        if n.hasPrefix("python") || n.hasPrefix("node") || n.hasPrefix("ruby") || n.hasPrefix("perl") || n == "java" { return "chevron.left.forwardslash.chevron.right" }
        if n.contains("gnome-shell") || n.contains("kwin") || n.contains("plasma") || n.contains("openbox") || n.contains("xfwm") || n.contains("hyprland") || n.contains("wayfire") || n == "i3" { return "macwindow" }
        if n.contains("dbus") || n.contains("systemd") || n.contains("logind") { return "gearshape.2.fill" }
        if n.contains("pulse") || n.contains("pipewire") { return "speaker.wave.2.fill" }
        if n.contains("pcmanfm") || n.contains("nautilus") || n.contains("dolphin") || n.contains("thunar") { return "folder.fill" }
        if n == "apt" || n == "apt-get" || n == "dpkg" || n == "pacman" || n == "dnf" || n == "apk" { return "shippingbox.fill" }
        return nil
    }
    private var color: Color {
        let palette: [Color] = [TaskStyle.frost, TaskStyle.green, Color(red: 0.75, green: 0.45, blue: 1), Color(red: 1, green: 0.6, blue: 0.25), Color(red: 1, green: 0.4, blue: 0.55), Color(red: 0.3, green: 0.8, blue: 0.85)]
        return palette[name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % palette.count]
    }
    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(color.opacity(0.18))
            .frame(width: 38, height: 38)
            .overlay(Group {
                if let symbol { Image(systemName: symbol).font(.system(size: 16, weight: .semibold)) }
                else { Text(String(name.prefix(1)).uppercased()).font(.system(size: 17, weight: .bold, design: .rounded)) }
            }.foregroundColor(color))
    }
}

struct TaskManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var sampler = TaskSampler()
    @State private var tab = 0
    @State private var search = ""
    @State private var sort = 0   // 0 CPU, 1 memory, 2 PID, 3 name
    @State private var selected: GuestProcess?
    private let timer = Timer.publish(every: TaskSampler.interval, on: .main, in: .common).autoconnect()
    private let cores = Double(max(Int(ProcessInfo.processInfo.environment["LINUXRUNNER_CPU_CORES"] ?? "") ?? 4, 1))

    private var shown: [GuestProcess] {
        let filtered = search.isEmpty ? sampler.processes : sampler.processes.filter { $0.name.localizedCaseInsensitiveContains(search) || String($0.id) == search }
        switch sort {
        case 1: return filtered.sorted { $0.privateKB > $1.privateKB }
        case 2: return filtered.sorted { $0.id < $1.id }
        case 3: return filtered.sorted { $0.name.lowercased() < $1.name.lowercased() }
        default: return filtered.sorted { $0.cpuPercent > $1.cpuPercent }
        }
    }
    private var totalCPU: Double { sampler.cpuHistory.last ?? 0 }
    private var privateKB: Double { Double(sampler.processes.reduce(0) { $0 + $1.privateKB }) }
    private var memoryLimitKB: Double {
        let configured = Double(ProcessInfo.processInfo.environment["LINUXRUNNER_MEMORY_MB"] ?? "") ?? 0
        return (configured > 0 ? configured : 4096) * 1024
    }

    var body: some View {
        NavigationView {
            ZStack {
                TaskStyle.base.ignoresSafeArea()
                VStack(spacing: 12) {
                    tabBar
                    switch tab {
                    case 1: processList
                    case 2: performance
                    default: overview
                    }
                }.padding(.top, 8)
            }
            .navigationTitle("Task Manager").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .onAppear { sampler.sample() }
        .onReceive(timer) { _ in sampler.sample() }
        .sheet(item: $selected) { ProcessDetailView(process: $0, sampler: sampler) }
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(Array(["Overview", "Processes", "Performance"].enumerated()), id: \.offset) { index, title in
                Button { withAnimation(.easeInOut(duration: 0.2)) { tab = index } } label: {
                    Text(title).font(.subheadline.weight(.semibold))
                        .foregroundColor(tab == index ? .white : TaskStyle.dim)
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(Capsule().fill(tab == index ? TaskStyle.frost.opacity(0.35) : Color.clear))
                }.buttonStyle(.plain)
            }
        }
        .padding(4).background(Capsule().fill(TaskStyle.panel)).padding(.horizontal)
    }

    private func card<Content: View>(_ title: String, systemImage: String? = nil, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let systemImage { Image(systemName: systemImage).font(.caption.weight(.bold)).foregroundColor(TaskStyle.frost) }
                Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundColor(TaskStyle.dim)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(TaskStyle.panel))
    }
    private func tile(_ value: String, _ label: String, _ systemImage: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: systemImage).font(.system(size: 15, weight: .semibold)).foregroundColor(color)
                .frame(width: 30, height: 30).background(Circle().fill(color.opacity(0.16)))
            Text(value).font(.system(.title3, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.text).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.caption).foregroundColor(TaskStyle.dim).lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(TaskStyle.panel))
    }
    private static func bytes(_ kb: Double) -> String { kb >= 1024 * 1024 ? String(format: "%.1f GB", kb / 1048576) : kb >= 1024 ? String(format: "%.0f MB", kb / 1024) : String(format: "%.0f KB", kb) }

    private var overview: some View {
        let execution = LRRuntimeBridge.executionBackendStatus()
        let jit = (execution["active"] as? String) == "jit"
        let gpu = LRRuntimeBridge.gpuStatus() as? [String: Any] ?? [:]
        return ScrollView { VStack(spacing: 12) {
            card("Linux right now", systemImage: "waveform.path.ecg") {
                HStack {
                    RingGauge(fraction: totalCPU / (cores * 100), value: String(format: "%.0f%%", totalCPU), label: String(format: "CPU · %.0f cores = %.0f%%", cores, cores * 100), colors: [TaskStyle.frost, Color(red: 0.55, green: 0.45, blue: 1)])
                    RingGauge(fraction: privateKB / memoryLimitKB, value: Self.bytes(privateKB), label: "Memory · of \(Self.bytes(memoryLimitKB))", colors: [TaskStyle.green, Color(red: 0.3, green: 0.8, blue: 0.85)])
                }
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                tile("\(sampler.processes.count)", "Processes", "square.stack.3d.up.fill", TaskStyle.frost)
                tile("\(sampler.processes.reduce(0) { $0 + $1.threads })", "Threads", "point.3.connected.trianglepath.dotted", Color(red: 0.75, green: 0.45, blue: 1))
                tile(sampler.footprint > 0 ? Self.bytes(Double(sampler.footprint) / 1024) : "—", "App memory (iOS)", "memorychip", TaskStyle.yellow)
                tile((gpu["device"] as? Bool ?? false) ? "Metal GPU" : "Software", "Graphics", "cube.transparent.fill", (gpu["device"] as? Bool ?? false) ? TaskStyle.green : TaskStyle.dim)
            }
            card("Top processes", systemImage: "flame.fill") {
                ForEach(sampler.processes.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(4)) { p in
                    Button { selected = p } label: { processRow(p, compact: true) }.buttonStyle(.plain)
                }
                if sampler.processes.isEmpty { Text("Linux is not running.").font(.callout).foregroundColor(TaskStyle.dim) }
            }
            card("LinuxRunner", systemImage: "cpu") {
                row("Distribution", LRRuntimeBridge.activeRootName() ?? "None")
                row("Execution", (LRRuntimeBridge.jitStatusReport() as? [String: Any])?["state"] as? String ?? (jit ? "JIT" : "Interpreter"))
                row("Renderer", gpu["active"] as? String ?? "Software")
            }
        }.padding(.horizontal).padding(.bottom, 16) }
    }
    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label).foregroundColor(TaskStyle.dim); Spacer(); Text(value).foregroundColor(TaskStyle.text).lineLimit(1) }.font(.callout)
    }

    private func processRow(_ p: GuestProcess, compact: Bool = false) -> some View {
        HStack(spacing: 12) {
            ProcessGlyph(name: p.name)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name).foregroundColor(TaskStyle.text).font(.body.weight(.medium)).lineLimit(1)
                if !compact { Text("PID \(p.id) · \(p.stateName) · \(p.threads) thread\(p.threads == 1 ? "" : "s")").font(.caption).foregroundColor(TaskStyle.dim) }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(TaskStyle.line)
                        Capsule().fill(p.cpuPercent > 50 ? TaskStyle.yellow : TaskStyle.frost)
                            .frame(width: geo.size.width * CGFloat(min(p.cpuPercent / 100, 1)))
                    }
                }.frame(height: 4)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                Text(String(format: "%.1f%%", p.cpuPercent)).foregroundColor(p.cpuPercent > 50 ? TaskStyle.yellow : TaskStyle.frost).font(.callout.monospacedDigit().weight(.semibold))
                Text(Self.bytes(Double(p.privateKB))).font(.caption.monospacedDigit()).foregroundColor(TaskStyle.dim)
            }
        }
        .padding(.vertical, compact ? 2 : 4)
        .contentShape(Rectangle())
    }

    private var processList: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(TaskStyle.dim)
                TextField("Search name or PID", text: $search).foregroundColor(TaskStyle.text).autocapitalization(.none).disableAutocorrection(true)
                if !search.isEmpty { Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundColor(TaskStyle.dim) } }
            }
            .padding(10).background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(TaskStyle.panel)).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(["CPU", "Memory", "PID", "Name"].enumerated()), id: \.offset) { index, title in
                        Button { sort = index } label: {
                            Text(title).font(.caption.weight(.semibold)).padding(.horizontal, 12).padding(.vertical, 6)
                                .foregroundColor(sort == index ? .black : TaskStyle.text)
                                .background(Capsule().fill(sort == index ? TaskStyle.frost : TaskStyle.panel))
                        }.buttonStyle(.plain)
                    }
                    Text("\(shown.count) of \(sampler.processes.count)").font(.caption).foregroundColor(TaskStyle.dim).padding(.leading, 4)
                }.padding(.horizontal)
            }
            List(shown) { p in
                Button { selected = p } label: { processRow(p) }
                    .listRowBackground(TaskStyle.panel)
            }
            .listStyle(.insetGrouped)
        }
    }

    private var performance: some View {
        ScrollView { VStack(spacing: 12) {
            card("CPU · last 2 minutes", systemImage: "cpu") {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.0f%%", totalCPU)).font(.system(.largeTitle, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.frost)
                    Spacer()
                    Text(String(format: "peak %.0f%%", sampler.cpuHistory.max() ?? 0)).font(.caption).foregroundColor(TaskStyle.dim)
                }
                AreaChart(values: sampler.cpuHistory, color: TaskStyle.frost).frame(height: 120)
                Text(String(format: "100%% = one core · %.0f guest cores", cores)).font(.caption).foregroundColor(TaskStyle.dim)
            }
            card("Memory · last 2 minutes", systemImage: "memorychip") {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.0f MB", sampler.memoryHistory.last ?? 0)).font(.system(.largeTitle, design: .rounded).weight(.bold)).foregroundColor(TaskStyle.green)
                    Spacer()
                    Text(String(format: "peak %.0f MB", sampler.memoryHistory.max() ?? 0)).font(.caption).foregroundColor(TaskStyle.dim)
                }
                AreaChart(values: sampler.memoryHistory, color: TaskStyle.green).frame(height: 120)
                Text("Private guest memory (shared mappings counted separately)").font(.caption).foregroundColor(TaskStyle.dim)
            }
            card("Notes", systemImage: "info.circle") {
                Text("GPU utilisation cannot be measured through public iOS APIs and is not shown. Values refresh every \(Int(TaskSampler.interval)) seconds.").font(.caption).foregroundColor(TaskStyle.dim)
            }
        }.padding(.horizontal).padding(.bottom, 16) }
    }
}

private struct DetailRow: View {   // LabeledContent needs iOS 16
    let label: String, value: String
    init(_ label: String, value: String) { self.label = label; self.value = value }
    var body: some View { HStack { Text(label); Spacer(); Text(value).foregroundColor(.secondary) } }
}

private struct ProcessDetailView: View {
    let process: GuestProcess
    @ObservedObject var sampler: TaskSampler
    @Environment(\.dismiss) private var dismiss
    @State private var confirm: Bool?   // false: terminate, true: force
    @State private var result: String?
    var body: some View {
        NavigationView {
            List {
                Section("Process") {
                    DetailRow("Name", value: process.name); DetailRow("PID", value: "\(process.id)")
                    DetailRow("Parent PID", value: "\(process.ppid)"); DetailRow("User ID", value: "\(process.uid)")
                    DetailRow("State", value: process.stateName); DetailRow("Threads", value: "\(process.threads)")
                }
                Section("Resources") {
                    DetailRow("CPU now", value: String(format: "%.1f%% of a core", process.cpuPercent))
                    DetailRow("CPU time", value: String(format: "%.1f s", Double(process.cpuMs) / 1000))
                    DetailRow("Private memory", value: "\(process.privateKB / 1024) MB")
                    DetailRow("Shared mappings", value: "\(process.sharedKB / 1024) MB")
                    DetailRow("Mapped address space", value: "\(process.mappedKB / 1024) MB")
                }
                Section {
                    Button("End Process (SIGTERM)") { confirm = false }.disabled(process.id <= 1)
                    Button("Force Kill (SIGKILL)", role: .destructive) { confirm = true }.disabled(process.id <= 1)
                    if let result { Text(result).font(.caption).foregroundColor(.secondary) }
                } footer: { Text(process.id <= 1 ? "PID 1 runs the Linux session and cannot be ended here." : "Ending a desktop component (window manager, panel, compositor) can close the desktop session.") }
            }
            .navigationTitle(process.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog(confirm == true ? "Force kill \(process.name)?" : "End \(process.name)?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible) {
                Button(confirm == true ? "Force Kill" : "End Process", role: .destructive) {
                    let force = confirm == true
                    result = LRRuntimeBridge.terminateProcess(Int32(process.id), force: force) ? (force ? "SIGKILL sent." : "SIGTERM sent.") : "The process has already exited."
                    sampler.sample()
                }
            } message: { Text(confirm == true ? "The process stops immediately without saving." : "The process is asked to quit and may save its state.") }
        }
    }
}


/// Safe mode / stopped-Linux card on the home screen. A failed distribution
/// start never locks the user out: Settings and environments stay reachable,
/// Linux starts only when the user asks, and diagnostics are one tap away.
private struct RecoveryCard: View {
    let reason: String
    let halted: Bool
    let canStart: Bool
    let environments: [(String, String)]
    let next: String?
    let start: () -> Void
    let choose: (String) -> Void
    let manage: AnyView?   // the environment's page: Continue Setup / Repair, Delete (each confirmed there)
    let showDiagnostics: () -> Void
    let dismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(halted ? "Linux stopped" : "Safe Mode", systemImage: halted ? "exclamationmark.octagon.fill" : "lifepreserver.fill")
                .font(.headline).foregroundColor(halted ? .red : .orange)
            Text(reason).font(.subheadline)
            Text(halted
                 ? "LinuxRunner stays open and your files are kept. Close and reopen LinuxRunner to start Linux again. If Linux stopped while starting, the next launch opens in Safe Mode so you can choose another environment first."
                 : "Linux was not started automatically so you can choose what to do. Your files are kept.")
                .font(.footnote).foregroundColor(.secondary)
            if environments.count > 1 {
                Menu {
                    ForEach(environments, id: \.1) { item in
                        Button { choose(item.1) } label: { Label(item.0, systemImage: next == item.1 ? "checkmark" : "circle") }
                    }
                } label: {
                    Label("Start with: " + (environments.first { $0.1 == next }?.0 ?? "current"), systemImage: "arrow.triangle.swap").font(.subheadline)
                }
            }
            if let manage = manage {
                NavigationLink(destination: manage) { Label("Repair or Reset This Environment", systemImage: "wrench.and.screwdriver").font(.subheadline) }
            }
            HStack(spacing: 10) {
                if canStart && !halted {
                    Button(action: start) { Label("Start Linux", systemImage: "play.fill") }.buttonStyle(.borderedProminent)
                }
                Button(action: showDiagnostics) { Label("Diagnostics", systemImage: "stethoscope") }.buttonStyle(.bordered)
                Spacer()
                if !halted { Button("Dismiss", action: dismiss).font(.footnote) }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill((halted ? Color.red : Color.orange).opacity(0.12)))
        .accessibilityIdentifier("RecoveryCard")
    }
}
