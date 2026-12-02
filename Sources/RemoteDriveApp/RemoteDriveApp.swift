import AppKit
import RemoteDriveCore
import SwiftUI

@main
struct RemoteDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var model = AppModel.shared

    var body: some Scene {
        // A title (not just an icon label) is what the accessibility tree
        // exposes, so the menu extra is addressable by name.
        MenuBarExtra("RemoteDrive", systemImage: "externaldrive.connected.to.line.below") {
            MenuContent(model: model)
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static private(set) var shared: AppDelegate!

    /// Write end of the self-pipe that the signal handler fills. POSIX signal
    /// handlers may only call async-signal-safe functions, so they do not touch
    /// any app state.
    nonisolated(unsafe) private static var quitSignalPipeWrite: Int32 = -1

    private var quitSignalSource: CFRunLoopSource?
    private var quitSignalDescriptor: CFFileDescriptor?
    private var mainWindow: NSWindow?
    private var preferencesWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        NSApp.setActivationPolicy(.accessory)
        Task { @MainActor in
            AppModel.shared.start()
            UpdateController.shared.start()
        }
        if PreferencesModel.shared.values.openMainWindowOnLaunch {
            showMainWindow()
        }

        installQuitSignalHandling()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared.shutdown()
        }
    }

    /// Quitting from the Dock, Activity Monitor or a logout uses SIGTERM, which
    /// Cocoa does not turn into `applicationWillTerminate` by itself.
    ///
    /// A main-queue `DispatchSourceSignal` and `NSApp.terminate` are both
    /// deferred while `NSAlert.runModal` (or `NSOpenPanel`) is up, because the
    /// modal run loop does not drain the main queue, so the app would ignore a
    /// logout for as long as the alert stayed on screen. The signal handler
    /// therefore writes one byte to a self-pipe (async-signal-safe), and a
    /// `CFFileDescriptor` run-loop source performs the shutdown on the main
    /// thread. The source is registered for the default, common and modal panel
    /// modes, so it also fires during a modal alert; it costs nothing while
    /// idle.
    private func installQuitSignalHandling() {
        var fileDescriptors: [Int32] = [-1, -1]
        guard pipe(&fileDescriptors) == 0 else { return }
        // The handler must never block, even if nothing drains the pipe.
        _ = fcntl(fileDescriptors[1], F_SETFL, O_NONBLOCK)
        AppDelegate.quitSignalPipeWrite = fileDescriptors[1]

        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            signal(signalNumber) { _ in
                var byte: UInt8 = 0
                _ = write(AppDelegate.quitSignalPipeWrite, &byte, 1)
            }
        }

        guard let descriptor = CFFileDescriptorCreate(
            kCFAllocatorDefault,
            fileDescriptors[0],
            true,
            { _, _, _ in
                // Do not route through NSApp.terminate: AppKit defers
                // termination while a sheet is up.
                MainActor.assumeIsolated {
                    AppModel.shared.shutdown()
                }
                exit(0)
            },
            nil
        ) else { return }
        CFFileDescriptorEnableCallBacks(descriptor, kCFFileDescriptorReadCallBack)
        guard let source = CFFileDescriptorCreateRunLoopSource(
            kCFAllocatorDefault,
            descriptor,
            0
        ) else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            source,
            CFRunLoopMode(rawValue: RunLoop.Mode.modalPanel.rawValue as CFString)
        )
        quitSignalDescriptor = descriptor
        quitSignalSource = source
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Launching again (`open RemoteDrive.app`, Finder, Spotlight) brings the
    /// window back. Needed because the app is `.accessory` and may start without
    /// a window when `openMainWindowOnLaunch` is off.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        showMainWindow()
        return false
    }

    func showMainWindow() {
        if mainWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 860, height: 540),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "RemoteDrive"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(
                rootView: MainView(model: AppModel.shared)
                    .frame(minWidth: 760, minHeight: 460)
            )
            window.center()
            mainWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    /// Dedicated settings window (Cmd+,). It lives outside the main window so
    /// it stays open while the user edits connections behind it.
    func showPreferences() {
        if preferencesWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 632, height: 462),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = localized("RemoteDrive 设置")
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(
                rootView: PreferencesView(
                    preferences: PreferencesModel.shared,
                    loginItem: LoginItem.shared,
                    model: AppModel.shared
                )
            )
            window.center()
            preferencesWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        preferencesWindow?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Menu bar

struct MenuContent: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var updates = UpdateController.shared

    var body: some View {
        Button("显示 RemoteDrive 窗口") {
            AppDelegate.shared.showMainWindow()
        }
        // The setup page can be left aside on a first launch (see
        // `SetupStatus.canContinueWithoutSSHDependencies`); this keeps it
        // reachable afterwards, including a WebDAV/FTP-only list whose
        // readiness no longer depends on FUSE-T/sshfs.
        Button("环境准备…") {
            model.setupDeferred = false
            model.setupRequested = true
            AppDelegate.shared.showMainWindow()
        }
        Divider()

        if model.connections.isEmpty {
            Text("还没有连接")
        } else {
            ForEach(model.connections) { connection in
                Button {
                    toggle(connection)
                } label: {
                    Text("\(statusSymbol(connection)) \(connection.displayName)")
                }
            }
        }

        Divider()
        Button("在 Finder 中打开 RemoteDrive") {
            model.revealVolume()
        }
        Button("全部连接") { model.connectAll() }
        Button("全部断开") { model.disconnectAll() }
        Divider()
        Button("设置…") {
            AppDelegate.shared.showPreferences()
        }
        .keyboardShortcut(",", modifiers: .command)
        Button("复制诊断信息") { model.copyDiagnostics() }
        Divider()
        Button(
            updates.state == .checking ? "正在检查更新…" : "检查更新…"
        ) {
            updates.checkForUpdates()
        }
        .disabled(updates.state == .checking)
        Button("退出 RemoteDrive") {
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private func statusSymbol(_ connection: Connection) -> String {
        switch model.status(for: connection) {
        case .mounted:
            return "●"
        case .connecting:
            return "◐"
        case .failed:
            return "▲"
        case .idle:
            return "○"
        }
    }

    private func toggle(_ connection: Connection) {
        let status = model.status(for: connection)
        if status.isBusy || status.isMounted {
            model.disconnect(connection)
        } else {
            model.connect(connection)
        }
    }
}

// MARK: - Main window

struct MainView: View {
    @ObservedObject var model: AppModel
    @State private var editing: Connection?
    @State private var isAdding = false
    @State private var selection: UUID?

    var body: some View {
        Group {
            if !model.setup.checked {
                ProgressView("正在检查环境…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.setup.showsSetupPage(
                for: model.connections,
                deferred: model.setupDeferred,
                requested: model.setupRequested
            ) {
                SetupView(model: model)
            } else {
                connectionList
            }
        }
        .alert(
            alertTitle,
            isPresented: Binding(
                get: { alertMessage != nil },
                set: {
                    if !$0 {
                        model.lastError = nil
                        model.lastNotice = nil
                    }
                }
            )
        ) {
            Button("好") {
                model.lastError = nil
                model.lastNotice = nil
            }
        } message: {
            Text(alertMessage ?? "")
        }
        .sheet(item: $model.pendingHostKey) { prompt in
            HostKeySheet(model: model, prompt: prompt)
        }
        .sheet(item: $model.pendingSecret) { prompt in
            SecretSheet(prompt: prompt)
        }
        .sheet(isPresented: $isAdding) {
            ConnectionEditor(
                model: model,
                connection: PreferencesModel.shared.values.newConnection(
                    username: NSUserName()
                ),
                isNew: true
            )
        }
        .sheet(item: $editing) { connection in
            ConnectionEditor(model: model, connection: connection, isNew: false)
        }
    }

    private var connectionList: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                ForEach(model.connections) { connection in
                    ConnectionRow(model: model, connection: connection)
                        .tag(connection.id)
                        .contextMenu {
                            Button("连接") { model.connect(connection) }
                            Button("断开") { model.disconnect(connection) }
                            Button("在 Finder 中显示") { model.reveal(connection) }
                            Button("复制路径") { model.copyPath(connection) }
                            Divider()
                            Button("编辑…") { editing = connection }
                            Button("删除", role: .destructive) {
                                model.deleteConnection(connection)
                            }
                        }
                }
            }
            .listStyle(.inset)

            Divider()
            HStack(spacing: 8) {
                Button {
                    isAdding = true
                } label: {
                    Label("添加连接", systemImage: "plus")
                }
                .accessibilityLabel("添加连接")
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("在 Finder 中打开") { model.revealVolume() }
                Button("全部断开") { model.disconnectAll() }
                Button("全部连接") { model.connectAll() }
                Button {
                    model.copyDiagnostics()
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .help("复制诊断信息")
                .accessibilityLabel("复制诊断信息")
                Button {
                    AppDelegate.shared.showPreferences()
                } label: {
                    Label("设置", systemImage: "gearshape")
                }
                .accessibilityLabel("设置")
            }
            .padding(10)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    isAdding = true
                } label: {
                    Label("添加连接", systemImage: "plus")
                }
            }
        }
        .navigationTitle("RemoteDrive")
    }

    private var alertTitle: LocalizedStringKey {
        model.lastError != nil ? "出错了" : "RemoteDrive"
    }

    private var alertMessage: String? {
        model.lastError ?? model.lastNotice
    }

    private var summary: String {
        let mounted = model.connections.filter { model.status(for: $0).isMounted }.count
        return localized(
            "%lld 个连接，%lld 个已连接 · %@",
            model.connections.count,
            mounted,
            RemoteDrivePaths.volumeRoot.path
        )
    }
}

struct ConnectionRow: View {
    @ObservedObject var model: AppModel
    let connection: Connection

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(color)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(connection.displayName)
                        .fontWeight(.medium)
                    if connection.readOnly {
                        Text("只读")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }
                Text(
                    connection.protocolKind.isNative
                        ? connection.displayDestination
                        : "\(connection.destination):\(connection.remotePath)"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                if case .failed(let message) = model.status(for: connection) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }

            Spacer()

            Text(model.status(for: connection).label)
                .font(.caption)
                .foregroundStyle(.secondary)

            if model.status(for: connection).isBusy {
                // Cancelling reuses the disconnect path: the in-flight engine
                // is dropped and `unmount()` flips its cancelled flag, so the
                // mount stops at the next stage boundary.
                Button {
                    model.disconnect(connection)
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .help("取消连接")
                .accessibilityLabel("取消连接")
            } else {
                Button {
                    if model.status(for: connection).isMounted {
                        model.disconnect(connection)
                    } else {
                        model.connect(connection)
                    }
                } label: {
                    Image(systemName: model.status(for: connection).isMounted
                          ? "eject.fill" : "play.fill")
                }
                .buttonStyle(.borderless)
                .help(model.status(for: connection).isMounted ? "断开" : "连接")
                .accessibilityLabel(model.status(for: connection).isMounted ? "断开" : "连接")
            }

            Button {
                model.reveal(connection)
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .disabled(!model.status(for: connection).isMounted)
            .help("在 Finder 中显示")
            .accessibilityLabel("在 Finder 中显示")
        }
        .padding(.vertical, 4)
    }

    private var color: Color {
        switch model.status(for: connection) {
        case .mounted: return .green
        case .connecting: return .orange
        case .failed: return .red
        case .idle: return Color.secondary.opacity(0.4)
        }
    }
}
