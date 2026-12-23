import SwiftUI
import UniformTypeIdentifiers

// Guided setup: Welcome → Distribution → Install Linux → (restart into it) →
// Account → Desktop → Finish → Open Desktop. Uses the verified installers, the
// native account setup (password hashed in the app; tools installed if absent)
// and the same desktop-profile repair as Open Desktop. It opens by itself only
// when no Linux environment exists; existing environments, homes and accounts
// are never modified, and an existing account can be used as it is.
enum SetupStep: String { case welcome, distribution, install, relaunch, account, desktop, done }

struct SetupWizardView: View {
    @ObservedObject var manager: EnvironmentManager
    var openDesktop: () -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("LinuxRunnerSetup.step") private var stepRaw = SetupStep.welcome.rawValue
    @AppStorage("LinuxRunnerSetup.distribution") private var distribution = "debian"
    @AppStorage("LinuxRunnerSetup.root") private var setupRoot = ""
    @StateObject private var debian = DebianInstaller()
    @StateObject private var arch = ArchInstaller()
    @StateObject private var fedora = FedoraInstaller()
    @StateObject private var kali = KaliInstaller()
    @StateObject private var ubuntu = UbuntuInstaller()
    @StateObject private var voidInstaller = VoidInstaller()
    @StateObject private var nixosInstaller = ImageDistroInstaller(.nixos)
    @StateObject private var manjaroInstaller = ImageDistroInstaller(.manjaro)
    @StateObject private var opensuseInstaller = ImageDistroInstaller(.opensuse)
    @StateObject private var gentooInstaller = ImageDistroInstaller(.gentoo)
    private var imageInstaller: ImageDistroInstaller? { ["nixos": nixosInstaller, "manjaro": manjaroInstaller, "opensuse": opensuseInstaller, "gentoo": gentooInstaller][distribution] }
    @StateObject private var steamos = SteamOSInstaller()
    @State private var steamOSImporter = false
    @State private var username = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var administrator = true
    @State private var working: String?
    @State private var problem: String?
    @State private var desktopReady = false
    @State private var extraDesktops: Set<String> = []
    @State private var chosenDesktop = "linuxrunner"
    private var step: SetupStep { SetupStep(rawValue: stepRaw) ?? .welcome }

    var body: some View {
        NavigationView {
            Form { content }
                .navigationTitle(title)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button(step == .done ? "Close" : "Later") { dismiss() }.disabled(working != nil || debian.running || arch.running || fedora.running || kali.running || ubuntu.running || steamos.running || manager.busy) } }
        }
        .navigationViewStyle(.stack)
        .overlay(alignment: .bottom) { InstallProgressCard() }
        .interactiveDismissDisabled(working != nil || debian.running || arch.running || fedora.running || kali.running || ubuntu.running || steamos.running || manager.busy)
        .onAppear(perform: resume)
        .fileImporter(isPresented: $steamOSImporter, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls): if let source = urls.first { installSteamOS(from: source) }
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }

    private var title: String {
        switch step {
        case .welcome: return "Welcome"; case .distribution: return "Choose Linux"; case .install: return "Install Linux"
        case .relaunch: return "Restart LinuxRunner"; case .account: return "Your Account"; case .desktop: return "Desktop"; case .done: return "Ready"
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome:
            Section { Text("LinuxRunner runs real ARM64 Linux programs on this iPhone with its own interpreter — no virtual machine.")
                Text("设置流程会安装 Linux、创建账户并准备图形桌面；之后所有内容都可在「设置」中调整。").foregroundStyle(.secondary) }
            if !manager.environments.isEmpty { Section { Text("配置现有环境或安装其他发行版。你的文件与账户会保留。").font(.footnote) } }
            Section { Button("继续") { stepRaw = SetupStep.distribution.rawValue } }
        case .distribution:
            Section(footer: Text("Debian is recommended. Arch Linux ARM is a rolling release with pacman and experimental X11/Wayland desktops. Fedora offers experimental DNF userspace with a lightweight X11 desktop. Ubuntu Base uses APT; Pop!_OS and Zorin OS build on it, and Void Linux is an independent, very light rolling release. Kali Linux is the official Kali userspace with its Xfce desktop and optional standard tools; kernel-level features such as monitor-mode Wi-Fi, raw packet capture and kernel modules are not available on iOS. Alpine is small and mainly for the terminal. SteamOS ARM64 is experimental: it is installed from Valve's SteamFrame recovery image (not official SteamOS support; Steam games are not supported). Desktop compatibility varies.")) {
                Picker("发行版", selection: $distribution) { Text("Debian GNU/Linux 13 (ARM64) — 推荐").tag("debian"); Text("Arch Linux ARM (ARM64)").tag("arch"); Text("Fedora Linux 44 (ARM64)").tag("fedora"); Text("Ubuntu \(UbuntuImage.version) (ARM64)").tag("ubuntu"); Text("Pop!_OS 24.04 (ARM64)").tag("pop"); Text("Zorin OS 18 (ARM64)").tag("zorin"); Text("Void Linux (ARM64)").tag("void"); Text("NixOS \(ImageDistribution.nixos.version) (ARM64) — 实验性").tag("nixos"); Text("Manjaro ARM (ARM64) — 实验性").tag("manjaro"); Text("openSUSE Tumbleweed (ARM64) — 实验性").tag("opensuse"); Text("Gentoo (ARM64) — 实验性").tag("gentoo"); Text("Kali Linux \(KaliImage.version) (ARM64)").tag("kali"); Text("Alpine Linux 3.24 (ARM64)").tag("alpine"); Text("SteamOS ARM64 — 实验性").tag("steamos") }.pickerStyle(.inline).labelsHidden()
            }
            let installed = manager.environments.filter { ($0.distributionID ?? "alpine") == distribution }
            if !installed.isEmpty {
                Section("已安装") {
                    ForEach(installed) { environment in
                        Button("配置 " + environment.name) { configureExisting(environment) }
                    }
                    Text("使用现有环境、账户与文件。切换环境在重启后生效。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section { Button(installed.isEmpty ? "继续" : "安装其他环境") { stepRaw = SetupStep.install.rawValue } }
        case .install: install
        case .relaunch:
            Section { Text("Linux is installed and selected. Close LinuxRunner completely (swipe it away in the app switcher) and open it again — setup continues with your account.") }
            Section { Text("iOS 每次启动应用只允许一个 Linux 运行时，因此只需重启这一次。").font(.footnote).foregroundStyle(.secondary) }
        case .account: account
        case .desktop: desktop
        case .done:
            Section { Label("Linux is ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Text("随时可从「软件包 › 应用目录」添加应用。").font(.footnote).foregroundStyle(.secondary) }
            Section { Button { stepRaw = SetupStep.welcome.rawValue; setupRoot = ""; dismiss(); openDesktop() } label: { Label("打开桌面", systemImage: "desktopcomputer").font(.headline) }.disabled(!LRRuntimeBridge.isRunning()) }
        }
        if let working { Section { HStack(spacing: 12) { ProgressView(); Text(working) } } }
        if let problem { Section { Text(problem).foregroundStyle(.red) } }
    }

    @ViewBuilder private var install: some View {
        let free = (try? LRRuntimeBridge.managedStorageURL().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        let manifest = try? DebianManifest.load()
        let steamManifest = try? SteamOSManifest.load()
        let alpineBytes = Int64((try? Bundle.main.url(forResource: "root", withExtension: "tar.gz")?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let download = distribution == "debian" ? (manifest?.downloadBytes ?? 0) : distribution == "fedora" ? FedoraImage.bytes : distribution == "kali" ? KaliImage.bytes : ["ubuntu", "pop", "zorin"].contains(distribution) ? UbuntuImage.bytes : distribution == "void" ? VoidImage.bytes : distribution == "nixos" ? ImageDistribution.nixos.bytes : distribution == "manjaro" ? ImageDistribution.manjaro.bytes : distribution == "opensuse" ? 41_000_000 : distribution == "gentoo" ? 247_000_000 : 0
        let installed = distribution == "debian" ? (manifest?.installedBytes ?? 0) : alpineBytes * 3
        Section("存储") {
            row("下载", distribution == "steamos" ? (steamManifest.flatMap { SteamOSInstaller.downloadedImage($0) } != nil ? "Already downloaded" : ByteCountFormatter.string(fromByteCount: steamManifest?.source?.bytes ?? 0, countStyle: .file) + "来自 Valve") : distribution == "arch" ? "Calculated from the signed package selection" : ["debian", "fedora", "kali", "ubuntu", "pop", "zorin", "void", "nixos", "manjaro", "opensuse", "gentoo"].contains(distribution) ? ByteCountFormatter.string(fromByteCount: download, countStyle: .file) : "无（已包含在 App 内）")
            row(distribution == "debian" || distribution == "steamos" ? "Installed size" : "Installed size (estimate)", distribution == "steamos" ? ByteCountFormatter.string(fromByteCount: steamManifest?.installedBytes ?? 0, countStyle: .file) : distribution == "arch" ? "At least 1.5 GB free for base installation" : distribution == "void" ? "At least 1.5 GB free for base installation" : distribution == "nixos" ? "About 1.1 GB base; packages add more" : distribution == "manjaro" ? "At least 2 GB free for base installation" : distribution == "opensuse" ? "At least 1.5 GB free for base installation" : distribution == "gentoo" ? "About 1.5 GB base with the ebuild tree; at least 3 GB free" : distribution == "fedora" || ["ubuntu", "pop", "zorin"].contains(distribution) ? "基础安装至少需要 2 GB 可用空间" : distribution == "kali" ? "About 0.9 GB base; desktop about 2 GB more; standard tools about 6 GB more" : ByteCountFormatter.string(fromByteCount: installed, countStyle: .file))
            row("Available", ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
        }
        if distribution == "debian" {
            Section {
                if debian.running { Text(debian.message); ProgressView(value: debian.fraction); Button("取消", role: .destructive) { debian.cancel() } }
                else { Button("安装 Debian") { startInstall() }.disabled(free < max(Int64(1 << 30), download + installed)) }
                if let failure = debian.failure { Text(failure).foregroundStyle(.red); Button("重试") { startInstall() } }
            } footer: { Text("官方 Debian 软件包，经 Debian 签名索引校验。桌面、声音与账户工具将在后续步骤中添加。") }
        } else if distribution == "arch" {
            Section {
                if arch.running { Text(arch.message); ProgressView(value: arch.fraction); Button("取消", role: .destructive) { arch.cancel() } }
                else { Button("安装 Arch Linux ARM") { startInstall() }.disabled(free < Int64(1_500_000_000)) }
                if let failure = arch.failure { Text(failure).foregroundStyle(.red); Button("重试") { startInstall() } }
            } footer: { Text("官方签名的 Arch Linux ARM 软件包。已校验的下载会保留以便重试。首次启动配置会在安装桌面包前完成。") }
        } else if distribution == "fedora" {
            Section {
                if fedora.running { Text(fedora.message); ProgressView(value: fedora.fraction); Button("取消", role: .destructive) { fedora.cancel() } }
                else { Button("安装 Fedora Linux") { startInstall() }.disabled(free < Int64(2_000_000_000)) }
                if let failure = fedora.failure { Text(failure).foregroundStyle(.red); Button("重试") { startInstall() } }
            } footer: { Text("校验 Fedora 官方 AArch64 WSL 用户态镜像；由 LinuxRunner 运行，无需 WSL、Linux 内核或 systemd。提供轻量 GTK/X11 桌面与实验性 KDE Plasma。Fedora 的声音尚未验证。") }
        } else if distribution == "kali" {
            Section {
                if kali.running { Text(kali.message); ProgressView(value: kali.fraction); Button("取消", role: .destructive) { kali.cancel() } }
                else { Button("安装 Kali Linux") { startInstall() }.disabled(free < Int64(2_000_000_000)) }
                if let failure = kali.failure { Text(failure).foregroundStyle(.red); Button("重试") { startInstall() } }
            } footer: { Text("Kali 官方 ARM64 根文件系统（\(KaliImage.version)），经其公布的 SHA-256 校验；软件包来自 Kali 签名仓库。镜像预设的 root 与 kali 密码会在首次启动时锁定，接下来创建你自己的账户。由 LinuxRunner 运行，无需 Linux 内核或 systemd。") }
        } else if ["ubuntu", "pop", "zorin"].contains(distribution) {
            let flavor = UbuntuFlavor(rawValue: distribution)
            Section {
                if ubuntu.running { Text(ubuntu.message); ProgressView(value: ubuntu.fraction); Button("取消", role: .destructive) { ubuntu.cancel() } }
                else { Button("安装 \(flavor?.name ?? "Ubuntu")") { startInstall() }.disabled(free < Int64(2_000_000_000)) }
                if let failure = ubuntu.failure { Text(failure).foregroundStyle(.red); Button("重试") { startInstall() } }
            } footer: { Text(flavor.map { "\($0.name) \($0.version) is Ubuntu 24.04 with \($0.vendor) on top. LinuxRunner installs Canonical's official Ubuntu Base ARM64 (verified against its signed checksum), then adds \($0.vendor) (verified with its signing key) during desktop setup." } ?? "官方 Ubuntu Base ARM64，已对照 Canonical 的签名校验和验证") }
        } else if distribution == "void" {
            Section {
                if voidInstaller.running { Text(voidInstaller.message); ProgressView(value: voidInstaller.fraction); Button("取消", role: .destructive) { voidInstaller.cancel() } }
                else { Button("安装 Void Linux") { startInstall() }.disabled(free < Int64(1_500_000_000)) }
                if let failure = voidInstaller.failure { Text(failure).foregroundStyle(.red); Button("重试") { startInstall() } }
            } footer: { Text("Void Linux 官方 ARM64 ROOTFS（\(VoidImage.version)），经 Void 签名校验和验证；软件包来自 Void 签名 xbps 仓库。镜像预设的 root 密码会在首次启动时锁定，接下来创建你自己的账户。由 LinuxRunner 运行，无需 Linux 内核或 runit。") }
        } else if let installer = imageInstaller {
            ImageInstallSection(installer: installer, free: free, note: ["gentoo"].contains(distribution) ? " Terminal environment; desktops are not offered on \(installer.image.name) yet." : "") { startInstall() }
        } else if distribution == "steamos" {
            Section {
                Text(steamos.message)
                if steamos.running {
                    ProgressView(value: steamos.fraction)
                    Button("取消安装", role: .destructive) { steamos.cancel() }
                } else {
                    let required = steamManifest?.directRequiredFreeBytes(imagePresent: steamManifest.flatMap { SteamOSInstaller.downloadedImage($0) } != nil) ?? .max
                    Button(steamos.failure == nil ? "Install SteamOS" : "Try Again") { installSteamOSFromValve() }
                        .disabled(steamManifest?.supportsDirectInstall != true || free < required)
                    if free < required, required != .max {
                        Text("Needs " + ByteCountFormatter.string(fromByteCount: required, countStyle: .file) + " free while installing; about " + ByteCountFormatter.string(fromByteCount: steamManifest?.streamInstalledBytes ?? 0, countStyle: .file) + "此后仍会占用空间").foregroundStyle(.secondary)
                    }
                    if FileManager.default.fileExists(atPath: SteamOSInstaller.preparedArchiveURL.path) {
                        Button("安装已准备的 SteamOS 归档") { installSteamOS(from: SteamOSInstaller.preparedArchiveURL) }
                            .disabled(steamManifest == nil || free < (steamManifest?.requiredFreeBytes ?? Int64.max))
                    }
                }
                if let failure = steamos.failure { Text(failure).foregroundStyle(.red) }
                if steamManifest == nil { Text("This build has no supported SteamOS manifest.").foregroundStyle(.secondary) }
            } footer: { Text("从 Valve 服务器下载 SteamFrame 恢复镜像，校验其公布的 SHA-256，并安装其 ARM64 系统（含终端与 Plasma X11 桌面）。其中两个显示包（x11vnc、libvncserver）来自 Arch Linux ARM，采用固定校验和。安装完成后会删除下载文件。安装期间请保持 LinuxRunner 打开。") }
        } else if distribution == "alpine" {
            Section { if manager.busy { ProgressView("正在解压 Alpine Linux…") } else { Button("安装 Alpine") { startInstall() } }
                if let error = manager.error { Text(error).foregroundStyle(.red) } }
        }
    }

    @ViewBuilder private var account: some View {
        if !LRRuntimeBridge.isRunning() || (!setupRoot.isEmpty && LRRuntimeBridge.activeRootName() != setupRoot) {
            Section { Text("Close LinuxRunner completely and open it again to continue.") }
        } else {
            let existing = LRRuntimeBridge.linuxAccounts().filter { $0["name"] != "root" && ($0["uid"].flatMap(Int.init) ?? 0) >= 1000 }
            if !existing.isEmpty {
                Section("使用现有账户") {
                    ForEach(existing, id: \.self) { account in Button(account["name"] ?? "") { useAccount(account["name"] ?? "") }.disabled(working != nil) }
                }
            }
            Section(existing.isEmpty ? "创建你的账户" : "或创建新账户") {
                TextField("用户名", text: $username).textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.username)
                SecureField("密码", text: $password).textContentType(.newPassword)
                SecureField("确认密码", text: $confirmation).textContentType(.newPassword)
                Toggle("管理员（可使用 sudo）", isOn: $administrator)
                Button("创建账户") { createAccount() }.disabled(working != nil || username.isEmpty || password.isEmpty || password != confirmation)
                if !confirmation.isEmpty && password != confirmation { Text("The passwords do not match.").font(.footnote).foregroundStyle(.orange) }
            }
            Section { Text("小写字母、数字、- 和 _。LinuxRunner 仅保存 Linux 自身的密码哈希，不保存密码。").font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private var desktop: some View {
        if LRRuntimeBridge.activeEnvironmentIsSteamOS() {
            Section {
                Label("SteamOS Plasma X11", systemImage: "desktopcomputer")
                Text("SteamOS 自带 Plasma 桌面；LinuxRunner 补充其显示桥接。此实验使用软件渲染。")
                if desktopReady { Label("桌面组件已检查", systemImage: "checkmark"); Button("继续") { stepRaw = SetupStep.done.rawValue } }
                else { Button("检查 SteamOS 桌面") { prepareDesktop() }.disabled(working != nil) }
            }
        } else {
        let distro = DesktopCatalog.activeDistribution()
        Section(header: Text("选择桌面"), footer: Text("每个桌面都来自 \(DesktopCatalog.distributionName(distro)) 自带软件包（需联网）。会先安装所有桌面共用的显示、输入与文件共享组件。之后可在「设置 › 桌面环境」中添加或切换桌面；现有设置与文件会保留。")) {
            // Only desktops this distribution can install and start are listed.
            ForEach(DesktopCatalog.options.filter { DesktopCatalog.unavailableReason($0.id, distro) == nil }) { option in desktopChoiceRow(option, distro: distro) }
        }
        .onAppear {
            // Each distribution's own desktop is the default: Kali's Xfce, Zorin Desktop on Zorin OS.
            if (distro == "kali" || distro == "void") && chosenDesktop == "linuxrunner" { chosenDesktop = "xfce" }
            if LRRuntimeBridge.activeFlavor() == "zorin" && chosenDesktop == "linuxrunner" { chosenDesktop = "gnome" }
            // Pop!_OS: Xfce until COSMIC's panel and dock are shown (COSMIC stays
            // selectable as experimental).
            if LRRuntimeBridge.activeFlavor() == "pop" && chosenDesktop == "linuxrunner" { chosenDesktop = "xfce" }
        }
        Section {
            let chosen = DesktopCatalog.option(chosenDesktop)
            if let working {
                HStack { ProgressView(); Text(working).font(.callout) }
            } else if desktopReady && DesktopCatalog.isInstalled(chosen.id) {
                Label("\(chosen.title) 已安装并选中", systemImage: "checkmark.circle.fill")
                Button("继续") { stepRaw = SetupStep.done.rawValue }
            } else {
                Button(DesktopCatalog.isInstalled(chosen.id) && desktopReady ? "Use \(chosen.title)" : "安装 \(chosen.title)") { installChosenDesktop() }
                    .disabled(DesktopCatalog.unavailableReason(chosen.id, distro) != nil)
                if problem != nil { Button("Retry") { installChosenDesktop() } }
            }
        } footer: {
            if problem != nil { Text("The package log is kept; Settings › Repair Center can check and repair the package database without deleting your files.") }
        }
        if distro == "kali" && desktopReady {
            Section(header: Text("Kali 工具（可选）"), footer: Text("来自 Kali 签名仓库的标准工具集（kali-linux-default）：约需下载 1.5 GB、安装后占 6 GB。需要内核权限的工具（如 Wi-Fi 监听模式、原始抓包、内核模块）虽可安装，但在 iOS 上无法使用这些功能。")) {
                if LRRuntimeBridge.kaliToolsInstalled() || extraDesktops.contains("kali-tools") { Label("Kali 标准工具已安装", systemImage: "checkmark") }
                else {
                    Button("安装 Kali 标准工具") {
                        problem = nil; working = "Kali 工具：启动中"
                        LRRuntimeBridge.installKaliTools({ working = "Kali tools: \($0)" }) { error in
                            working = nil
                            if let error { problem = error.localizedDescription } else { extraDesktops.insert("kali-tools") }
                        }
                    }.disabled(working != nil)
                }
            }
        }
        }
    }

    @ViewBuilder private func desktopChoiceRow(_ option: DesktopOption, distro: String) -> some View {
        let reason = DesktopCatalog.unavailableReason(option.id, distro)
        let selected = chosenDesktop == option.id && reason == nil
        Button { if reason == nil { chosenDesktop = option.id; problem = nil } } label: {
            HStack(alignment: .top, spacing: 12) {
                DesktopBadge(desktopID: option.id, size: 40)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(option.title).foregroundStyle(reason == nil ? Color.primary : Color.secondary)
                        ForEach(option.badges(distro), id: \.self) { badge in
                            Text(badge).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill((badge == "Recommended" ? Color.accentColor : Color.secondary).opacity(0.15)))
                        }
                        if DesktopCatalog.isInstalled(option.id) && desktopReady { Text("已安装").font(.caption2).foregroundStyle(.green) }
                    }
                    Text(option.detail).font(.caption).foregroundStyle(.secondary)
                    if let reason { Label(reason, systemImage: "info.circle").font(.caption).foregroundStyle(.orange) }
                }
                Spacer(minLength: 4)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(reason == nil ? Color.accentColor : Color.secondary).font(.title3)
            }
        }
        .disabled(working != nil || reason != nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(reason ?? "选择此桌面")
    }

    private func row(_ title: String, _ value: String) -> some View { HStack { Text(title); Spacer(); Text(value).foregroundStyle(.secondary) } }

    private func resume() {
        if step == .relaunch, LRRuntimeBridge.isRunning(), LRRuntimeBridge.activeRootName() == setupRoot { stepRaw = SetupStep.account.rawValue }
    }

    private func configureExisting(_ environment: LinuxEnvironment) {
        problem = nil; desktopReady = false
        setupRoot = environment.rootfsName
        distribution = environment.distributionID ?? "alpine"
        LRRuntimeBridge.setNextRootName(environment.rootfsName)
        stepRaw = manager.active(environment) ? SetupStep.account.rawValue : SetupStep.relaunch.rawValue
    }

    private func startInstall() {
        guard !debian.running, !arch.running, !fedora.running, !kali.running, !ubuntu.running, !steamos.running, !manager.busy else { return }
        problem = nil
        let known = Set(manager.environments.map(\.rootfsName))
        let finish: (String) -> Void = { root in
            setupRoot = root; LRRuntimeBridge.setNextRootName(root)
            stepRaw = (LRRuntimeBridge.isRunning() && LRRuntimeBridge.activeRootName() == root) ? SetupStep.account.rawValue : SetupStep.relaunch.rawValue
        }
        if distribution == "debian" {
            debian.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "arch" {
            arch.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "fedora" {
            fedora.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "kali" {
            kali.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if ["ubuntu", "pop", "zorin"].contains(distribution) {
            ubuntu.flavor = UbuntuFlavor(rawValue: distribution)
            ubuntu.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "void" {
            voidInstaller.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if let installer = imageInstaller {
            installer.install { environment in manager.acceptInstalled(environment); finish(environment.rootfsName) }
        } else if distribution == "alpine" {
            manager.error = nil; manager.create(name: "Alpine Linux")
            Task { @MainActor in
                while manager.busy { try? await Task.sleep(nanoseconds: 300_000_000) }
                if let created = manager.environments.first(where: { !known.contains($0.rootfsName) }) { finish(created.rootfsName) }
            }
        } else { problem = "安装前请先选择受支持的 Linux 发行版" }
    }

    private func installSteamOSFromValve() {
        guard !debian.running, !arch.running, !fedora.running, !kali.running, !ubuntu.running, !steamos.running, !manager.busy else { return }
        problem = nil
        steamos.installFromValve { environment in
            manager.acceptInstalled(environment)
            setupRoot = environment.rootfsName
            LRRuntimeBridge.setNextRootName(environment.rootfsName)
            stepRaw = SetupStep.relaunch.rawValue
        }
    }

    private func installSteamOS(from source: URL) {
        guard !debian.running, !arch.running, !fedora.running, !kali.running, !ubuntu.running, !steamos.running, !manager.busy else { return }
        problem = nil
        steamos.install(source: source) { environment in
            manager.acceptInstalled(environment)
            setupRoot = environment.rootfsName
            LRRuntimeBridge.setNextRootName(environment.rootfsName)
            stepRaw = SetupStep.relaunch.rawValue
        }
    }

    private func createAccount() {
        problem = nil; working = "Preparing"
        LRRuntimeBridge.createLinuxUser(username, password: password, administrator: administrator, progress: { working = $0 }) { error in
            working = nil
            if let error { problem = error.localizedDescription; return }
            password = ""; confirmation = ""
            useAccount(username)
        }
    }

    private func useAccount(_ name: String) {
        do { try LRRuntimeBridge.setDefaultLinuxUser(name); problem = nil; stepRaw = SetupStep.desktop.rawValue }
        catch { problem = error.localizedDescription }
    }

    // Base components first (every desktop session uses them), then the chosen
    // desktop. Stages are numbered so progress is meaningful; failures keep the
    // log and leave the previous desktop selected.
    private func installChosenDesktop() {
        let option = DesktopCatalog.option(chosenDesktop)
        guard DesktopCatalog.unavailableReason(option.id, DesktopCatalog.activeDistribution()) == nil else { return }
        let needsExtra = option.id != "linuxrunner" && !DesktopCatalog.isInstalled(option.id)
        let total = needsExtra ? 2 : 1
        problem = nil; working = "Step 1 of \(total) · Desktop components: starting"
        LRRuntimeBridge.prepareDesktopProfile({ working = "Step 1 of \(total) · Desktop components: \($0)" }) { error in
            if let error { working = nil; problem = error.localizedDescription; return }
            desktopReady = true
            guard needsExtra, let install = DesktopCatalog.installer(option.id) else { selectDesktop(option.id); return }
            working = "Step 2 of 2 · \(option.title): starting"
            install({ working = "Step 2 of 2 · \(option.title): \($0)" }) { error in
                if let error { working = nil; problem = error.localizedDescription; return }
                selectDesktop(option.id)
            }
        }
    }

    // SteamOS: the image already contains Plasma; this only runs its
    // offline profile check (steamos-profile.sh) and selects Plasma.
    private func prepareDesktop() {
        problem = nil; working = "正在检查 SteamOS 桌面"
        LRRuntimeBridge.prepareDesktopProfile({ working = $0 }) { error in
            working = nil
            if let error { problem = error.localizedDescription } else { desktopReady = true; selectDesktop("plasma") }
        }
    }

    private func selectDesktop(_ id: String) {
        working = nil
        // Same per-environment choice as Settings › Desktop Environment.
        UserDefaults.standard.set(id, forKey: "LinuxRunnerDesktop.environment." + LRRuntimeBridge.activeRootName())
        extraDesktops.insert(id)
    }
}

struct DesktopOption: Identifiable {
    let id: String
    let title: String
    let detail: String
    let experimental: Bool
    let lightweight: Bool
    func badges(_ distro: String) -> [String] {
        var b: [String] = []
        if id == "linuxrunner" { b.append("Recommended") }
        if lightweight { b.append("Lightweight") }
        if experimental { b.append("实验性") }
        return b
    }
}

// What each distribution can actually install and start, matching
// desktop-profile.sh. Pickers list only the available ones.
enum DesktopCatalog {
    static var options: [DesktopOption] { [
        DesktopOption(id: "linuxrunner", title: "LinuxRunner 桌面", detail: "Openbox with a panel and file manager. Fastest start and lowest memory use; best for first-time Linux users.", experimental: false, lightweight: true),
        DesktopOption(id: "xfce", title: "Xfce", detail: "Xfce 桌面：面板、菜单、Thunar 文件管理器与设置。在 Kali 上为 Kali 自带桌面，含菜单、主题与壁纸", experimental: false, lightweight: true),
        DesktopOption(id: "lxqt", title: "LXQt", detail: "轻量传统 Qt 桌面，带开始菜单、面板与文件管理器", experimental: false, lightweight: true),
        DesktopOption(id: "i3", title: "i3", detail: "An X11 tiling window manager. Super+Enter opens a terminal; Super+D opens the application launcher.", experimental: true, lightweight: true),
        LRRuntimeBridge.activeFlavor() == "zorin"
            ? DesktopOption(id: "gnome", title: "Zorin Desktop", detail: "Zorin OS 自带桌面：GNOME Shell 搭配 Zorin 菜单、任务栏、桌面图标、平铺与 Zorin 主题，需要普通用户与较大内存", experimental: true, lightweight: false)
            : DesktopOption(id: "gnome", title: "Ubuntu GNOME", detail: "Ubuntu 的 GNOME Shell、Dock、Yaru 主题与壁纸，需要普通用户与较大内存", experimental: true, lightweight: false),
        DesktopOption(id: "wayfire", title: "Wayfire", detail: "运行在 X 显示中的 Wayland 合成器，带面板与 Dock", experimental: false, lightweight: false),
        DesktopOption(id: "enlightenment", title: "Enlightenment", detail: "A distinctive desktop with its own compositor; large download.", experimental: false, lightweight: false),
        DesktopOption(id: "plasma", title: "KDE Plasma", detail: "完整 KDE 桌面，占用最高：启动最慢、内存需求最大", experimental: true, lightweight: false),
        DesktopOption(id: "hyprland", title: "Hyprland", detail: "带 Waybar 的平铺式 Wayland 合成器，适合键盘操作", experimental: true, lightweight: false),
        DesktopOption(id: "mate", title: "MATE", detail: "经典传统桌面（GNOME 2 的延续）：面板、菜单与 Caja 文件管理器，轻量且熟悉", experimental: true, lightweight: true),
        DesktopOption(id: "cinnamon", title: "Cinnamon", detail: "Linux Mint 桌面：类似 Windows 的任务栏与菜单，Metal GPU 启用时由 GPU 合成", experimental: true, lightweight: false),
        DesktopOption(id: "cosmic", title: "COSMIC", detail: "System76 的 Pop!_OS 原生桌面，由 GPU 渲染。实验性：桌面与应用可运行，但面板与 Dock 尚未显示", experimental: true, lightweight: false),
        DesktopOption(id: "budgie", title: "Budgie", detail: "现代优雅的桌面，简洁面板搭配 Raven 侧栏，需要普通用户", experimental: true, lightweight: false),
    ] }
    static func option(_ id: String) -> DesktopOption { options.first { $0.id == id } ?? options[0] }
    static func activeDistribution() -> String {
        if LRRuntimeBridge.activeEnvironmentIsKali() { return "kali" }
        if LRRuntimeBridge.activeEnvironmentIsUbuntu() { return "ubuntu" }
        if LRRuntimeBridge.activeEnvironmentIsDebian() { return "debian" }
        if LRRuntimeBridge.activeEnvironmentIsArch() { return "arch" }
        if LRRuntimeBridge.activeEnvironmentIsFedora() { return "fedora" }
        if LRRuntimeBridge.activeEnvironmentIsVoid() { return "void" }
        if let id = LRRuntimeBridge.activeDistributionID(), ["nixos", "manjaro", "opensuse", "gentoo"].contains(id) { return id }
        return "alpine"
    }
    static func distributionName(_ d: String) -> String {
        if d == "ubuntu", let flavor = LRRuntimeBridge.activeFlavor().flatMap(UbuntuFlavor.init(rawValue:)) { return flavor.name }
        switch d { case "debian": return "Debian"; case "ubuntu": return "Ubuntu"; case "arch": return "Arch Linux ARM"; case "fedora": return "Fedora"; case "kali": return "Kali Linux"; case "void": return "Void Linux"; case "nixos": return "NixOS"; case "manjaro": return "Manjaro ARM"; case "opensuse": return "openSUSE Tumbleweed"; case "gentoo": return "Gentoo"; default: return "Alpine Linux" }
    }
    /// Desktops verified to install, start and take input in LinuxRunner on
    /// each distribution (Ubuntu-based flavors separately). Anything else is
    /// not offered, so nobody downloads a desktop that will not start.
    static let verified: [String: [String]] = [
        "debian": ["linuxrunner", "xfce", "lxqt", "i3", "wayfire", "plasma", "mate", "cinnamon", "budgie"],
        "ubuntu": ["linuxrunner", "gnome", "xfce", "mate", "cinnamon", "budgie"],
        "zorin": ["linuxrunner", "gnome"],
        "pop": ["linuxrunner", "xfce", "cosmic"],
        "kali": ["linuxrunner", "xfce"],
        "arch": ["linuxrunner", "lxqt", "i3", "enlightenment", "wayfire", "hyprland", "plasma", "xfce", "mate"],
        "fedora": ["linuxrunner", "plasma", "xfce", "mate", "i3"],
        "alpine": ["linuxrunner", "lxqt", "i3"],
        "void": ["linuxrunner", "xfce"],
        "nixos": ["linuxrunner", "xfce"],   // installed with Nix (nixos-profile.sh); GPU display on virgl verified on the Mac
        "opensuse": ["linuxrunner", "xfce"],   // software display (xvfb) on openSUSE so far
        "manjaro": ["linuxrunner", "xfce"],
        "gentoo": [],     // terminal only until Gentoo package names are added
    ]
    /// The distribution key for the table: Zorin OS and Pop!_OS have their own lists.
    static func catalogKey(_ d: String) -> String {
        if d == "ubuntu", let flavor = LRRuntimeBridge.activeFlavor(), verified[flavor] != nil { return flavor }
        return d
    }
    static func unavailableReason(_ id: String, _ d: String) -> String? {
        if id == "i3" && LRRuntimeBridge.activeEnvironmentIsSteamOS() { return "此环境不支持安装 i3" }
        let key = catalogKey(d)
        if verified[key]?.contains(id) == true { return nil }
        switch (id, key) {
        case ("gnome", _): return "Ubuntu GNOME and Zorin Desktop are offered on Ubuntu and Zorin OS."
        case ("cosmic", _): return "COSMIC is Pop!_OS's desktop; it is offered on Pop!_OS."
        case ("hyprland", _): return "Hyprland needs Arch Linux ARM, which packages it for this setup."
        case ("enlightenment", "debian"): return "Debian's Enlightenment session stops at its splash screen in LinuxRunner."
        case ("cinnamon", "alpine"), ("budgie", "alpine"): return "Alpine Linux does not package this desktop."
        default: return "Not yet verified on \(distributionName(d)) in LinuxRunner, so it is not offered."
        }
    }
    /// What pickers list: verified desktops, plus any already installed.
    static func offered(_ d: String) -> [DesktopOption] {
        options.filter { unavailableReason($0.id, d) == nil || ($0.id != "linuxrunner" && isInstalled($0.id)) }
    }
    static func isInstalled(_ id: String) -> Bool {
        switch id {
        case "xfce": return LRRuntimeBridge.xfceInstalled()
        case "lxqt": return LRRuntimeBridge.lxqtInstalled()
        case "i3": return LRRuntimeBridge.i3Installed()
        case "gnome": return LRRuntimeBridge.gnomeInstalled()
        case "enlightenment": return LRRuntimeBridge.enlightenmentInstalled()
        case "wayfire": return LRRuntimeBridge.wayfireInstalled()
        case "plasma": return LRRuntimeBridge.plasmaInstalled()
        case "hyprland": return LRRuntimeBridge.hyprlandInstalled()
        case "mate", "cinnamon", "budgie", "cosmic": return LRRuntimeBridge.desktopInstalled(id)
        default: return true // part of the desktop components
        }
    }
    static func installer(_ id: String) -> ((@escaping (String) -> Void, @escaping (Error?) -> Void) -> Void)? {
        switch id {
        case "xfce": return { LRRuntimeBridge.installXfce($0, completion: $1) }
        case "lxqt": return { LRRuntimeBridge.installLXQt($0, completion: $1) }
        case "i3": return { LRRuntimeBridge.installI3($0, completion: $1) }
        case "gnome": return { LRRuntimeBridge.installGnome($0, completion: $1) }
        case "enlightenment": return { LRRuntimeBridge.installEnlightenment($0, completion: $1) }
        case "wayfire": return { LRRuntimeBridge.installWayfire($0, completion: $1) }
        case "plasma": return { LRRuntimeBridge.installPlasma($0, completion: $1) }
        case "hyprland": return { LRRuntimeBridge.installHyprland($0, completion: $1) }
        case "mate", "cinnamon", "budgie", "cosmic": return { LRRuntimeBridge.installDesktop(id, progress: $0, completion: $1) }
        default: return nil
        }
    }
}


/// Install section for distributions that come from one official image.
private struct ImageInstallSection: View {
    @ObservedObject var installer: ImageDistroInstaller
    let free: Int64
    let note: String
    let start: () -> Void
    var body: some View {
        Section {
            if installer.running { Text(installer.message); ProgressView(value: installer.fraction); Button("取消", role: .destructive) { installer.cancel() } }
            else { Button("安装 \(installer.image.name)") { start() }.disabled(free < installer.image.minimumFree) }
            if let failure = installer.failure { Text(failure).foregroundStyle(.red); Button("重试") { start() } }
        } footer: { Text(installer.image.source + note) }
    }
}
