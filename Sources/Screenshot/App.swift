import AppKit
import Carbon
import KirkLogging
import ServiceManagement
import UniformTypeIdentifiers

enum ApplicationFlavor {
    static func isDevelopment(_ identifier: String?) -> Bool { identifier == "com.kirktools.screenshot.dev" }
    static var isDevelopment: Bool { isDevelopment(Bundle.main.bundleIdentifier) }
    static var name: String { isDevelopment ? "Screenshot Dev" : "Screenshot" }
}

// SwiftPM 的独立可执行文件查找位置与标准 .app/Contents/Resources 不同。
// 安装版必须显式使用包内资源，不能依赖开发机或 CI 的 .build 目录。
enum AppLocalization {
    static let embeddedBundle: Bundle? = Bundle.main.resourceURL
        .flatMap { Bundle(url: $0.appendingPathComponent("Screenshot_Screenshot.bundle")) }
    static var bundle: Bundle {
        if Bundle.main.bundleURL.pathExtension == "app" { return embeddedBundle ?? .main }
        // SwiftPM 的生成访问器含绝对构建路径；命令行开发也只按运行位置寻找资源。
        let name = "Screenshot_Screenshot.bundle"
        let candidates = [Bundle.main.bundleURL.appendingPathComponent(name),
                          Bundle.main.resourceURL?.appendingPathComponent(name),
                          Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent(name)]
        return candidates.compactMap { $0 }.compactMap { Bundle(url: $0) }.first ?? .main
    }
    static func verifyPackagedResources() throws {
        guard let bundle = embeddedBundle else { throw CaptureError.message("安装包缺少语言资源包") }
        for (language, expected) in [("en", "Capture Region"), ("zh-Hans", "区域截图")] {
            guard let path = bundle.paths(forResourcesOfType: "lproj", inDirectory: nil).first(where: { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent.caseInsensitiveCompare(language) == .orderedSame }),
                  let languageBundle = Bundle(path: path),
                  languageBundle.localizedString(forKey: "capture.normal", value: nil, table: nil) == expected else {
                throw CaptureError.message("安装包语言资源无效：\(language)")
            }
        }
        guard Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String == ApplicationFlavor.name, Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String == ApplicationFlavor.name else { throw CaptureError.message("应用展示名称未统一") }
        guard let licenseURL = Bundle.main.resourceURL?.appendingPathComponent("LICENSE.txt"),
              let license = try? String(contentsOf: licenseURL, encoding: .utf8),
              license.hasPrefix("MIT License"), license.contains("Permission is hereby granted"), license.contains("kirktools") else { throw CaptureError.message("安装包缺少完整的 MIT 许可证") }
        guard let resources = Bundle.main.resourceURL,
              FileManager.default.fileExists(atPath: resources.appendingPathComponent("CocoaLumberjack_CocoaLumberjack.bundle/PrivacyInfo.xcprivacy").path)
        else { throw CaptureError.message("安装包缺少日志依赖的隐私清单") }
        for name in ["KirkLogging", "KirkTranslation", "CocoaLumberjack", "swift-log"] {
            let url = resources.appendingPathComponent("ThirdPartyLicenses/\(name).txt")
            guard let license = try? Data(contentsOf: url), !license.isEmpty
            else { throw CaptureError.message("安装包缺少依赖许可证：\(name)") }
        }
        guard localized("capture.normal") != "capture.normal" else { throw CaptureError.message("菜单语言资源加载失败") }
    }
}
func localized(_ key: String) -> String { NSLocalizedString(key, bundle: AppLocalization.bundle, comment: "") }

/// 将系统调用集中在一处，回归测试可替换为无权限副作用的实现。
struct ScreenPermissionAccess {
    var isAuthorized: () -> Bool = { CGPreflightScreenCaptureAccess() }
    var request: () -> Bool = { CGRequestScreenCaptureAccess() }
    var openSettings: () -> Void = {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
    }
    var wasRequested: () -> Bool = { UserDefaults.standard.bool(forKey: "permission.screen.requested") }
    var recordRequest: () -> Void = { UserDefaults.standard.set(true, forKey: "permission.screen.requested") }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var item: NSStatusItem!
    let hotkeys = HotkeyRegistry()
    private var selector: RegionSelector?
    private var session: ScrollSession?
    private var provider: MacCaptureProvider?
    private var editor: EditorController?
    private var settings: NSWindow?
    private var permissionHint: PassivePanel?
    private var permissionHintTimer: Timer?
    private var updateController: AppUpdateController?
    private var busy = false
    private var gifRecorder: GIFRecorder?
    private var gifPreview: GIFPreview?
    private var installingUpdate = false
    private var normal = Shortcut.normal
    private var scroll = Shortcut.scroll
    private var previousApp: NSRunningApplication?
    private var lastExternalApp: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?
    private var hotkeyWarnings: [String] = []
    private weak var scrollRecorder: ShortcutRecorder?
    private var scrollShortcutEnabled: Bool { (UserDefaults.standard.object(forKey: "hotkeys.scroll.enabled") as? Bool) ?? true }
    var permissionAccess = ScreenPermissionAccess()
    // 先拍下桌面，再允许选区窗口激活；测试可替换成合成快照，不读取屏幕。
    var snapshotWindowCandidates: (Set<CGWindowID>) -> [CGRect] = WindowPreselection.snapshot(including:)
    var freezeSelection: (Set<CGWindowID>) async throws -> FrozenCapture = { includedWindows in
        let provider = MacCaptureProvider()
        try await provider.prepareForSelection(including: includedWindows)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else {
            throw CaptureError.message("当前没有可捕获的显示器")
        }
        do { return try await provider.frozenCapture(containing: screen.frame) }
        catch { MacCaptureProvider.invalidateSelectionContent(); throw error }
    }
    var diagnosticEditor: EditorController? { editor }
    var schedulePermissionRequest: (@escaping () -> Void) -> Void = { action in DispatchQueue.main.async(execute: action) }
    private var permissionRequestPending = false
    private var requestedPermissionThisProcess = false
    private var hasRequestedPermission: Bool { requestedPermissionThisProcess || permissionAccess.wasRequested() }
    private weak var permissionButton: NSButton?
    private weak var launchAtLoginButton: NSButton?
    private weak var loginItemApprovalButton: NSButton?
    private var permissionStatusLabel: NSTextField?
    private var hotkeyStatusLabel: NSTextField?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        #if SCREENSHOT_DOCUMENTATION_DEMO
        if CommandLine.arguments.contains("--documentation-features-demo") {
            Task { @MainActor in
                do {
                    guard let path = ProcessInfo.processInfo.environment["SCREENSHOT_DOCUMENTATION_DIR"] else { throw CaptureError.message("请指定文档素材目录") }
                    try await writeFeatureDemonstration(to: URL(fileURLWithPath: path)); NSApp.terminate(nil)
                } catch { fputs("功能演示导出失败：\(error)\n", stderr); exit(1) }
            }
            return
        }
        #endif
        #if SCREENSHOT_DOCUMENTATION_DEMO
        if CommandLine.arguments.contains("--overlay-demo") {
            buildMainMenu()
            let screen = NSScreen.main!.visibleFrame
            let demo = makeDemoImage()
            let image = ProcessInfo.processInfo.environment["SCREENSHOT_DOCUMENTATION_DIR"] != nil
                ? demo.cropping(to: CGRect(x: 0, y: 0, width: demo.width, height: Int(Double(demo.width) * 0.54)))! : demo
            present(image, region: CGRect(x: screen.midX - 300, y: screen.midY - 150, width: 600, height: 420), allowScroll: true)
            if let directory = ProcessInfo.processInfo.environment["SCREENSHOT_DOCUMENTATION_DIR"], let editor {
                do {
                    try writeDocumentationEditor(editor, to: URL(fileURLWithPath: directory).appendingPathComponent("editor.png"))
                    NSApp.terminate(nil)
                } catch { fputs("文档界面导出失败：\(error)\n", stderr); exit(1) }
                return
            }
            if let number = editor?.diagnosticToolbarViews.first?.window?.windowNumber { print("OVERLAY TOOLBAR WINDOW: \(number)"); fflush(stdout) }
            return
        }
        #endif
        if CommandLine.arguments.contains("--startup-smoke-test") {
            Task { @MainActor in
                do { try await runStartupSmokeTest(self); print("STARTUP SMOKE PASSED"); NSApp.terminate(nil) }
                catch { fputs("STARTUP SMOKE FAILED: \(error)\n", stderr); exit(1) }
            }
            return
        }
        #if SCREENSHOT_DOCUMENTATION_DEMO
        if CommandLine.arguments.contains("--documentation-scroll-demo") {
            Task { @MainActor in
                do {
                    guard let path = ProcessInfo.processInfo.environment["SCREENSHOT_DOCUMENTATION_DIR"] else { throw CaptureError.message("请指定文档素材目录") }
                    try await writeDocumentationScroll(to: URL(fileURLWithPath: path)); NSApp.terminate(nil)
                } catch { fputs("文档滚动演示失败：\(error)\n", stderr); exit(1) }
            }
            return
        }
        #endif
        if CommandLine.arguments.contains("--live-scroll-self-test") {
            Task { @MainActor in
                do { try await runLiveScrollSelfTest(); NSApp.terminate(nil) }
                catch { fputs("LIVE SCROLL FAILED: \(error)\n", stderr); exit(1) }
            }
            return
        }
        if CommandLine.arguments.contains("--scroll-session-self-test") {
            Task { @MainActor in
                do { try await runScrollSessionSelfTest(); print("SCROLL SESSION SELF-TEST PASSED"); NSApp.terminate(nil) }
                catch { fputs("SCROLL SESSION SELF-TEST FAILED: \(error)\n", stderr); exit(1) }
            }
            return
        }
        if CommandLine.arguments.contains("--capture-smoke-test") {
            Task { @MainActor in
                do { try await runCaptureSmokeTest(); NSApp.terminate(nil) }
                catch { fputs("CAPTURE SMOKE FAILED: \(error)\n", stderr); exit(1) }
            }
            return
        }
        if CommandLine.arguments.contains("--hotkey-smoke-test") {
            do { try runHotkeySmokeTest(hotkeys); NSApp.terminate(nil) }
            catch { fputs("HOTKEY SMOKE FAILED: \(error)\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--update-network-self-test") {
            Task { @MainActor in
                do { try await runUpdateNetworkSelfTest(); NSApp.terminate(nil) }
                catch { fputs("UPDATE NETWORK SELF-TEST FAILED: \(error)\n", stderr); exit(1) }
            }
            return
        }
        if CommandLine.arguments.contains("--self-test") {
            Task { @MainActor in
                do { try await runSelfTest(); print("SELF-TEST PASSED"); NSApp.terminate(nil) }
                catch { fputs("SELF-TEST FAILED: \(error)\n", stderr); exit(1) }
            }
            return
        }
        UpdateRelaunchResult.from(arguments: CommandLine.arguments)?.record()
        lastExternalApp = NSWorkspace.shared.frontmostApplication
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let running = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, running.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.lastExternalApp = running }
        }
        normal = load("screenshot.region", fallback: ApplicationFlavor.isDevelopment ? .fallbackNormal : .normal); scroll = load("screenshot.scroll", fallback: ApplicationFlavor.isDevelopment ? .fallbackScroll : .scroll)
        PinnedImage.editHandler = { [weak self] state, region, session in
            self?.presentPinnedEdit(state, region: region, session: session)
        }
        configureMenuBar(); registerTools(); refreshMenu()
        #if SCREENSHOT_DOCUMENTATION_DEMO
        if CommandLine.arguments.contains("--demo-editor") { present(makeDemoImage()); return }
        #endif
        // 菜单栏工具启动时保持安静；设置只由明确的菜单或快捷键动作打开。
        CaptureTextRecognition.scheduleWarmupIfNeeded()
    }
    func configureMenuBar() {
        guard item == nil else { return }
        item = NSStatusBar.system.statusItem(withLength: ApplicationFlavor.isDevelopment ? NSStatusItem.variableLength : NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "viewfinder", accessibilityDescription: ApplicationFlavor.name)
        if ApplicationFlavor.isDevelopment {
            item.button?.title = "DEV"
            item.button?.font = NSFont.systemFont(ofSize: 9, weight: .bold)
            item.button?.imagePosition = .imageLeading
        }
        item.button?.toolTip = "\(ApplicationFlavor.name) · 点击开始截图或打开设置"
        buildMainMenu(); refreshMenu()
    }
    func showPermissionHint() {
        let panel = permissionHint ?? PassivePanel(contentRect: CGRect(x: 0, y: 0, width: 288, height: 112), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating; panel.isReleasedWhenClosed = false; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let label = NSTextField(wrappingLabelWithString: "尚未取得录屏权限。可直接申请，或打开系统录屏设置。")
        let request = NSButton(title: "申请权限", target: self, action: #selector(permissionGuide))
        let settings = NSButton(title: "系统录屏设置", target: self, action: #selector(openPrivacy))
        let close = NSButton(title: "关闭", target: self, action: #selector(dismissPermissionHint))
        let actions = NSStackView(views: [request, settings, close]); actions.spacing = 10
        let stack = NSStackView(views: [label, actions]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        label.widthAnchor.constraint(equalToConstant: 260).isActive = true
        panel.contentView = stack
        // 使用与长图提示相同的非激活面板，避免依赖菜单栏宿主和弹出框焦点。
        let point = NSEvent.mouseLocation
        let bounds = (NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 800, height: 600)
        panel.setFrame(CGRect(x: bounds.maxX - 304, y: bounds.maxY - 128, width: 288, height: 112), display: true)
        permissionHint = panel; panel.orderFrontRegardless()
        permissionHintTimer?.invalidate()
        permissionHintTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissPermissionHint() }
        }
    }
    var menuBarMenu: NSMenu? { item?.menu }
    var permissionHintDiagnostics: String { "hint=\(String(describing: permissionHint?.frame)) visible=\(String(describing: permissionHint?.isVisible)) settings=\(String(describing: settings?.isVisible))" }
    var hasVisiblePermissionHint: Bool { permissionHint?.isVisible == true }
    @objc func dismissPermissionHint() { permissionHintTimer?.invalidate(); permissionHintTimer = nil; permissionHint?.orderOut(nil) }
    private func load(_ key: String, fallback: Shortcut) -> Shortcut {
        guard let data = UserDefaults.standard.data(forKey: key), let value = try? JSONDecoder().decode(Shortcut.self, from: data) else { return fallback }; return value
    }
    private func registerTools() {
        for (name, requested, fallback, scrolling) in [
            ("screenshot.region", normal, Shortcut.fallbackNormal, false),
            ("screenshot.scroll", scroll, Shortcut.fallbackScroll, true)
        ] {
            if scrolling && !scrollShortcutEnabled { hotkeys.unregister(name); continue }
            let action: () -> Void = { [weak self] in self?.capture(scrolling: scrolling) }
            if hotkeys.register(name, shortcut: requested, action: action) { continue }
            let reason = hotkeys.lastError ?? "快捷键不可用"
            if !requested.hasSameBinding(as: fallback), hotkeys.register(name, shortcut: fallback, action: action) {
                if scrolling { scroll = fallback } else { normal = fallback }
                UserDefaults.standard.set(try? JSONEncoder().encode(fallback), forKey: name)
                hotkeyWarnings.append("\(reason)，已改用 \(fallback.label)。")
            } else { hotkeyWarnings.append("\(reason)。请点击截图按钮，或在设置中重新配置。") }
        }
    }
    private func refreshMenu() {
        guard item != nil else { return }
        let menu = NSMenu()
        let title = NSMenuItem(title: ApplicationFlavor.name, action: nil, keyEquivalent: ""); menu.addItem(title)
        menu.addItem(.separator())
        add(menu, "\(localized("capture.normal"))   \(normal.label)", #selector(normalCapture))
        add(menu, localized("capture.scroll") + (scrollShortcutEnabled ? "   \(scroll.label)" : ""), #selector(scrollCapture))
        add(menu, "录制 GIF…", #selector(recordGIF))
        if editor != nil { add(menu, "打开上次预览", #selector(showEditor)) }
        menu.addItem(.separator()); if !ApplicationFlavor.isDevelopment { add(menu, "检查更新…", #selector(checkForUpdates)) }; add(menu, localized("settings"), #selector(openSettings))
        add(menu, localized("quit"), #selector(quit)); item.menu = menu
    }
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) { let i = NSMenuItem(title: title, action: action, keyEquivalent: ""); i.target = self; menu.addItem(i) }
    private func buildMainMenu() {
        let menu = NSMenu(), app = NSMenu(), edit = NSMenu()
        let appItem = NSMenuItem(); appItem.submenu = app; menu.addItem(appItem)
        let settings = NSMenuItem(title: localized("settings"), action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self; app.addItem(settings); app.addItem(.separator())
        let quit = NSMenuItem(title: "退出 \(ApplicationFlavor.name)", action: #selector(quit), keyEquivalent: "q"); quit.target = self; app.addItem(quit)
        let editItem = NSMenuItem(title: "编辑", action: nil, keyEquivalent: ""); editItem.submenu = edit; menu.addItem(editItem)
        edit.addItem(withTitle: "撤销", action: #selector(EditorCanvas.undo(_:)), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: #selector(EditorCanvas.redo(_:)), keyEquivalent: "z"); redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "保存 PNG", action: #selector(EditorCanvas.saveDocument(_:)), keyEquivalent: "s")
        NSApp.mainMenu = menu
    }
    @objc private func recordGIF() {
        guard !busy, !installingUpdate else { return }
        guard permissionAccess.isAuthorized() else { requestScreenPermission(); return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        previousApp = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? lastExternalApp : frontmost
        busy = true; settings?.orderOut(nil); editor?.window?.orderOut(nil)
        let selector = RegionSelector(); self.selector = selector
        selector.completion = { [weak self] region in
            guard let self else { return }; self.selector = nil
            guard let region else { self.busy = false; return }
            self.previousApp?.activate(options: [])
            Task { @MainActor in
                do { try await self.beginGIF(in: region) }
                catch { self.gifRecorder = nil; self.busy = false; showError(error) }
            }
        }
        selector.begin()
    }
    private func beginGIF(in region: CGRect) async throws {
        guard region.width >= 32, region.height >= 32, NSScreen.screens.contains(where: { $0.frame.contains(region) }) else { throw CaptureError.message("GIF 录制区域需在同一显示器内，且至少 32 × 32 点") }
        let provider = MacCaptureProvider(); try await provider.prepare()
        let recorder = GIFRecorder(provider: provider, region: region, hotkeys: self.hotkeys)
        self.gifRecorder = recorder
        recorder.completion = { [weak self] data in
            guard let self else { return }; self.gifRecorder = nil; self.busy = false
            if let data {
                self.gifPreview?.close()
                let preview = GIFPreview(data: data); self.gifPreview = preview
                preview.closed = { [weak self] in self?.gifPreview = nil }
                NSApp.activate(ignoringOtherApps: true); preview.showWindow(nil)
            }
        }
        try recorder.show()
    }
    @objc private func normalCapture() { capture(scrolling: false) }
    @objc private func scrollCapture() { capture(scrolling: true) }
    func capture(scrolling: Bool) {
        let timing = CaptureTiming.current ?? CaptureTiming(source: scrolling ? "action.scroll" : "action.normal")
        timing.mark("capture.enter")
        guard !busy && !installingUpdate else { timing.finish("busy"); return }
        timing.mark("permission.begin")
        guard permissionAccess.isAuthorized() else {
            timing.finish("permission_required", error: "permission_required", level: .warning)
            // 明确按下截图键就直接请求系统，不在桌面叠加自建权限提示。
            // 仅合并尚在调度的请求；不启动计时重试或自动打开任何设置。
            requestScreenPermission()
            return
        }
        timing.mark("permission.end")
        busy = true
        let frontmost = NSWorkspace.shared.frontmostApplication
        previousApp = frontmost?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? lastExternalApp : frontmost
        settings?.orderOut(nil); editor?.window?.orderOut(nil)
        let includedWindows: Set<CGWindowID>
        if !scrolling, let window = updateController?.window, window.isVisible, !window.isMiniaturized, window.windowNumber > 0 {
            includedWindows = [CGWindowID(window.windowNumber)]
        } else {
            includedWindows = []
        }
        // 候选列表和像素都以快捷键触发时的桌面为准。浮层可能在异步采集期间关闭。
        timing.mark("selector.window_list_begin")
        let candidates = snapshotWindowCandidates(includedWindows)
        timing.mark("selector.window_list_end")
        Task { @MainActor [self] in
            do {
                // 切勿在拍下悬浮提示之前显示选区或激活本应用。
                timing.mark("freeze.begin")
                let frozen: FrozenCapture? = try await CaptureTiming.$current.withValue(timing) {
                    scrolling ? nil : try await freezeSelection(includedWindows)
                }
                timing.mark("freeze.end")
                let selector = RegionSelector(); self.selector = selector
                selector.completion = { [weak self] rect in
                    guard let self else { return }
                    self.selector = nil
                    guard let rect else { self.previousApp?.activate(options: []); self.busy = false; return }
                    if !scrolling {
                        guard let frozen, let image = frozen.crop(rect) else {
                            self.busy = false
                            showError(CaptureError.message("选区超出已冻结的屏幕范围或像素上限，请在鼠标所在显示器缩小选区后重试。")); return
                        }
                        self.busy = false
                        self.present(image, region: rect, allowScroll: true, frozenCapture: frozen)
                        return
                    }
                    self.previousApp?.activate(options: [])
                    guard NSScreen.screens.contains(where: { $0.frame.contains(rect) }) else {
                        self.busy = false; showError(CaptureError.message("长截图需在同一块显示器内选择单一滚动区域。普通截图支持跨屏。")); return
                    }
                    Task { @MainActor [self] in
                        do {
                            let provider = MacCaptureProvider(); self.provider = provider
                            try await provider.prepare()
                            try await Task.sleep(for: .milliseconds(250))
                            guard rect.height >= 100, rect.width >= 80 else { throw CaptureError.message("长截图区域至少需要 80 × 100 点，请框选正文内容。") }
                            try self.beginScroll(rect, provider: provider)
                        } catch { self.busy = false; self.provider = nil; showError(error) }
                    }
                }
                timing.mark("selector.begin")
                selector.begin(candidates: candidates, frozenCapture: frozen, timing: timing)
                timing.mark("selector.begin_returned")
            } catch {
                timing.finish("capture_failed", error: "capture_failed")
                self.busy = false
                showError(CaptureError.message("\(error.localizedDescription)\n若刚授予屏幕录制权限，请退出应用后重新打开。"))
            }
        }
    }

    private func beginScroll(_ region: CGRect, provider: MacCaptureProvider) throws {
        let session = ScrollSession(provider: provider, region: region, hotkeys: hotkeys)
        self.session = session
        session.completion = { [weak self] image, action in
            self?.session = nil; self?.provider = nil; self?.busy = false
            guard let image else { return }
            switch action {
            case .copy: break
            case .edit: self?.present(image, region: region)
            case .save:
                NSApp.activate(ignoringOtherApps: true)
                let panel = NSSavePanel(); panel.allowedContentTypes = [.png]
                panel.nameFieldStringValue = "Screenshot-\(Date.now.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")).png"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                do { try image.png().write(to: url, options: .atomic) } catch { showError(error) }
            }
        }
        guard session.start() else { self.session = nil; throw CaptureError.message("无法注册回车/Esc 会话快捷键") }
    }
    private func present(_ image: CGImage, region: CGRect? = nil, allowScroll: Bool = false, frozenCapture: FrozenCapture? = nil) {
        let previousEditor = editor
        let controller = EditorController(image: image, region: region, allowScroll: allowScroll, frozenCapture: frozenCapture)
        editor = controller
        previousEditor?.close()
        controller.dismissed = { [weak self, weak controller] in
            guard let self, self.editor === controller else { return }
            self.busy = false
        }
        controller.requestGIF = { [weak self] region in
            guard let self else { return }
            self.busy = true; self.previousApp?.activate(options: [])
            Task { @MainActor in
                do { try await self.beginGIF(in: region) }
                catch { self.gifRecorder = nil; self.busy = false; showError(error) }
            }
        }
        controller.requestScroll = { [weak self, weak controller] in
            guard let self, let region = controller?.captureRegion ?? region else { return }
            guard region.width >= 80, region.height >= 100, NSScreen.screens.contains(where: { $0.frame.contains(region) }) else {
                self.busy = false; showError(CaptureError.message("长截图需在单一显示器内框选至少 80 × 100 点的正文区域。")); return
            }
            self.previousApp?.activate(options: [])
            Task { @MainActor in
                do {
                    let provider = MacCaptureProvider(); self.provider = provider
                    try await provider.prepare()
                    try await Task.sleep(for: .milliseconds(250))
                    try self.beginScroll(region, provider: provider)
                } catch { self.busy = false; self.provider = nil; showError(error) }
            }
        }
        showEditor(); refreshMenu()
    }
    @discardableResult
    private func presentPinnedEdit(_ state: EditState, region: CGRect, session pinnedSession: EditorController.PinnedEditSession) -> EditorController? {
        guard !installingUpdate, selector == nil, self.session == nil, gifRecorder == nil, (!busy || editor != nil) else {
            pinnedSession.cancel()
            return nil
        }
        let previousEditor = editor
        let controller = EditorController(state: state, region: region, pinnedSession: pinnedSession)
        editor = controller
        previousEditor?.close()
        controller.dismissed = { [weak self, weak controller] in
            guard let self else { return }
            if self.editor === controller {
                self.editor = nil
                self.busy = false
                self.refreshMenu()
            }
        }
        showEditor(); refreshMenu()
        return controller
    }
    @objc private func showEditor() { guard !installingUpdate else { return }; busy = true; NSApp.activate(ignoringOtherApps: true); editor?.showWindow(nil) }
    @objc private func quit() { session?.cancelCapture(); NSApp.terminate(nil) }
    @objc private func permissionGuide() {
        dismissPermissionHint()
        requestScreenPermission()
    }
    private func requestScreenPermission() {
        guard !permissionRequestPending else { return }
        guard !permissionAccess.isAuthorized() else { refreshSettingsStatus(); return }
        // 明确点击可重新调用系统接口；只合并尚在执行的请求，不用历史记录封锁重试。
        requestedPermissionThisProcess = true; permissionAccess.recordRequest(); permissionRequestPending = true
        refreshSettingsStatus()
        // 先退出按钮/辅助功能的 action 调用栈，再交给系统显示原生授权。
        schedulePermissionRequest { [weak self] in
            guard let self else { return }
            let granted = self.permissionAccess.request()
            self.permissionRequestPending = false; self.permissionButton?.isEnabled = true
            self.refreshSettingsStatus()
            if granted && !self.permissionAccess.isAuthorized() {
                self.permissionStatusLabel?.stringValue = "系统已接受授权，请退出并重新打开当前路径的应用。"
            }
            // 返回 false 只说明当前未获授权，系统提示此时可能仍在屏幕上。
            // 不把它当作用户已经拒绝，也不立即叠加本应用的提示。
            if !granted && !self.permissionAccess.isAuthorized() {
                self.permissionStatusLabel?.stringValue = "已向系统发送授权请求，请处理 macOS 的提示；是否可直接允许由系统决定。"
            }
        }
    }
    func reserveUpdateInstallation() -> Bool {
        guard !busy, !installingUpdate else { return false }
        installingUpdate = true; return true
    }
    func releaseUpdateInstallation() { installingUpdate = false }
    @objc private func checkForUpdates() {
        guard !ApplicationFlavor.isDevelopment else { return }
        if updateController == nil { updateController = AppUpdateController(canInstall: { [weak self] in self?.busy == false && self?.installingUpdate == false }, beginInstall: { [weak self] in
            self?.reserveUpdateInstallation() ?? false
        }, endInstall: { [weak self] in self?.releaseUpdateInstallation() }) }
        updateController?.show()
    }
    @objc private func openPrivacy() { permissionAccess.openSettings() }
    @objc func openSettings() {
        dismissPermissionHint()
        if let settings { refreshSettingsStatus(); NSApp.activate(ignoringOtherApps: true); settings.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 610, height: 770), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "\(ApplicationFlavor.name) · 设置"; window.isReleasedWhenClosed = false; window.center()
        let title = NSTextField(labelWithString: "随时截图，内容留在本机。")
        title.font = .systemFont(ofSize: 22, weight: .semibold)
        let help = NSTextField(wrappingLabelWithString: "点击快捷键框，再按新的组合键。长截图可自动处理稳定的顶部/底部固定栏，框选时仍请避开正文中央的悬浮遮挡；可连续向上或向下滚动，回看已捕获内容不会重复追加；快速跳跃或内容重排可能无法接续。")
        let captureButtons = NSStackView(views: [NSButton(title: "区域截图", target: self, action: #selector(normalCapture)), NSButton(title: "滚动长截图", target: self, action: #selector(scrollCapture))])
        captureButtons.spacing = 12
        var views: [NSView] = [title, help, captureButtons]
        for (name, shortcut) in [("screenshot.region", normal), ("screenshot.scroll", scroll)] {
            let label: NSView
            if name == "screenshot.scroll" {
                let enabled = NSButton(checkboxWithTitle: "长截图独立快捷键", target: self, action: #selector(toggleScrollShortcut(_:)))
                enabled.state = scrollShortcutEnabled ? .on : .off
                enabled.toolTip = "关闭后从普通截图工具栏进入长截图，不占用此快捷键"
                label = enabled
            } else { label = NSTextField(labelWithString: "区域截图") }
            let recorder = ShortcutRecorder(string: shortcut.label); recorder.isEditable = false; recorder.isSelectable = false
            recorder.widthAnchor.constraint(equalToConstant: 250).isActive = true
            if name == "screenshot.scroll" { scrollRecorder = recorder; recorder.isEnabled = scrollShortcutEnabled }
            recorder.onRecord = { [weak self, weak recorder] value in
                guard let self else { return }
                let other = name == "screenshot.region" ? self.scroll : self.normal
                guard value.key != other.key || value.modifiers != other.modifiers else { recorder?.stringValue = "与另一个工具冲突"; return }
                let ok = name == "screenshot.scroll" && !self.scrollShortcutEnabled ? true : self.hotkeys.register(name, shortcut: value) { [weak self] in self?.capture(scrolling: name == "screenshot.scroll") }
                guard ok else { recorder?.stringValue = "设置失败，请重试"; self.hotkeyStatusLabel?.stringValue = self.hotkeys.lastError ?? "快捷键不可用"; return }
                UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: name)
                if name == "screenshot.region" { self.normal = value } else { self.scroll = value }
                self.hotkeyWarnings.removeAll(); self.refreshSettingsStatus()
                recorder?.stringValue = value.label; self.refreshMenu()
            }
            let row = NSStackView(views: [label, recorder]); row.spacing = 24; views.append(row)
        }
        let launchAtLogin = NSButton(checkboxWithTitle: localized("settings.launch_at_login"), target: self, action: #selector(toggleLaunchAtLogin(_:)))
        let loginItemApproval = NSButton(title: localized("settings.login_item_approval"), target: self, action: #selector(openLoginItems))
        let startupActions = NSStackView(views: [launchAtLogin, loginItemApproval])
        startupActions.alignment = .centerY
        startupActions.spacing = 12
        launchAtLoginButton = launchAtLogin
        loginItemApprovalButton = loginItemApproval
        views.append(startupActions)
        let permissions = NSButton(title: "检查 / 申请屏幕录制权限…", target: self, action: #selector(permissionGuide))
        permissionButton = permissions
        let privacy = NSButton(title: "打开系统录屏设置", target: self, action: #selector(openPrivacy))
        let permissionActions = NSStackView(views: [permissions, privacy]); permissionActions.spacing = 12
        views.append(permissionActions)
        let status = NSTextField(wrappingLabelWithString: "")
        permissionStatusLabel = status
        status.textColor = .secondaryLabelColor; views.append(status)
        let hotkeyStatus = NSTextField(wrappingLabelWithString: "")
        hotkeyStatusLabel = hotkeyStatus; views.append(hotkeyStatus)
        let diagnostics = NSPopUpButton(frame: .zero, pullsDown: false)
        diagnostics.addItems(withTitles: CaptureTiming.Level.allCases.map(\.title))
        diagnostics.selectItem(withTitle: CaptureTiming.level.title)
        diagnostics.setAccessibilityLabel("本机诊断等级")
        diagnostics.target = self
        diagnostics.action = #selector(changeCaptureTimingLevel(_:))
        let diagnosticLevel = NSStackView(views: [NSTextField(labelWithString: "本机诊断等级"), diagnostics])
        diagnosticLevel.spacing = 12
        diagnosticLevel.alignment = .centerY
        views.append(diagnosticLevel)
        let diagnosticHelp = NSTextField(wrappingLabelWithString: "平时可只记录警告和错误。排查卡顿时选择「详细阶段」。日志仅保留在本机，关闭后保留已有记录。")
        diagnosticHelp.textColor = .secondaryLabelColor
        views.append(diagnosticHelp)
        let diagnosticActions = NSStackView(views: [
            NSButton(title: "打开日志目录", target: self, action: #selector(openTimingLogs)),
            NSButton(title: "导出诊断…", target: self, action: #selector(exportTimingLogs)),
            NSButton(title: "清除诊断记录", target: self, action: #selector(clearTimingLogs))
        ])
        diagnosticActions.spacing = 12; views.append(diagnosticActions)
        let version = NSTextField(labelWithString: "版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版") · macOS 14+ · MIT © kirktools")
        version.textColor = .secondaryLabelColor
        let updates = NSButton(title: ApplicationFlavor.isDevelopment ? "开发版：用 make dev 更新" : "检查更新…", target: self, action: #selector(checkForUpdates))
        updates.isEnabled = !ApplicationFlavor.isDevelopment
        let versionActions = NSStackView(views: [version, updates]); versionActions.spacing = 12; views.append(versionActions)
        let source = Bundle.main.object(forInfoDictionaryKey: "BuildSource") as? String ?? "开发构建"
        let location = NSTextField(wrappingLabelWithString: "源码：\(source)\n当前应用：\(Bundle.main.bundlePath)")
        location.font = .systemFont(ofSize: 11); location.textColor = .secondaryLabelColor; views.append(location)
        let stack = NSStackView(views: views); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false; window.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: window.contentView!.leadingAnchor, constant: 24), stack.trailingAnchor.constraint(equalTo: window.contentView!.trailingAnchor, constant: -24), stack.topAnchor.constraint(equalTo: window.contentView!.topAnchor, constant: 24), help.widthAnchor.constraint(equalTo: stack.widthAnchor), diagnosticHelp.widthAnchor.constraint(equalTo: stack.widthAnchor), status.widthAnchor.constraint(equalTo: stack.widthAnchor), hotkeyStatus.widthAnchor.constraint(equalTo: stack.widthAnchor)])
        settings = window; refreshSettingsStatus(); NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil)
    }
    @objc private func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    @objc private func toggleLaunchAtLogin(_ sender: NSButton) {
        let service = SMAppService.mainApp
        let enabled = sender.state == .on
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
            refreshLoginItemStatus(service.status)
        } catch {
            let status = service.status
            refreshLoginItemStatus(status)
            let reachedRequestedState = enabled
                ? status == .enabled || status == .requiresApproval
                : status == .notRegistered
            if !reachedRequestedState {
                showError(CaptureError.message(localized("settings.login_item_error") + "\n" + error.localizedDescription))
            }
        }
    }

    private func refreshLoginItemStatus(_ status: SMAppService.Status) {
        // 首次注册前系统也可能返回 notFound，此时仍允许用户尝试注册。
        launchAtLoginButton?.state = status == .enabled || status == .requiresApproval ? .on : .off
        loginItemApprovalButton?.isHidden = status != .requiresApproval
    }

    @objc private func toggleScrollShortcut(_ sender: NSButton) {
        UserDefaults.standard.set(sender.state == .on, forKey: "hotkeys.scroll.enabled")
        scrollRecorder?.isEnabled = scrollShortcutEnabled
        hotkeyWarnings.removeAll(); registerTools(); refreshMenu(); refreshSettingsStatus()
    }
    @objc private func changeCaptureTimingLevel(_ sender: NSPopUpButton) {
        guard let level = CaptureTiming.Level.allCases.first(where: { $0.title == sender.titleOfSelectedItem }) else { return }
        CaptureTiming.setLevel(level)
    }

    @objc private func openTimingLogs() {
        do { NSWorkspace.shared.open(try CaptureTiming.log().directory) }
        catch { showError(CaptureError.message("无法打开诊断日志目录。")) }
    }

    @objc private func exportTimingLogs() {
        let sources: [(String, StaticString?)] = [
            ("全部来源", nil),
            ("区域截图快捷键", "hotkey.normal"), ("长截图快捷键", "hotkey.scroll"),
            ("区域截图菜单", "action.normal"), ("长截图菜单", "action.scroll"),
            ("滚动长截图", "capture.scrolling"), ("GIF 录制", "capture.gif"),
            ("文字识别", "translation.ocr"), ("本机翻译", "translation.system"),
            ("ChatGPT 翻译", "translation.chatgpt"), ("ChatGPT 网络耗时", "translation.chatgpt.network"),
            ("ChatGPT 模型列表", "translation.chatgpt.models"), ("API Key 翻译", "translation.api_key"),
            ("原文与译文对齐", "translation.alignment"), ("AI 识图", "image.analysis"),
            ("检查更新", "update.check"), ("下载更新", "update.download"), ("安装更新", "update.install")
        ]
        let source = NSPopUpButton(frame: .zero, pullsDown: false)
        source.addItems(withTitles: sources.map { $0.0 })
        source.setAccessibilityLabel("诊断来源")
        let failures = NSButton(checkboxWithTitle: "仅导出警告及错误", target: nil, action: nil)
        let filters = NSStackView(views: [source, failures])
        filters.spacing = 12
        filters.alignment = .centerY
        filters.frame.size = filters.fittingSize
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Screenshot-Diagnostics.json"
        panel.accessoryView = filters
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let filter = DiagnosticFilter(module: sources[source.indexOfSelectedItem].1,
                                      levels: failures.state == .on ? [.warning, .error] : [])
        Task {
            do {
                let count = try await CaptureTiming.log().export(to: url, matching: filter)
                let alert = NSAlert()
                alert.messageText = "已导出 \(count) 条诊断记录"
                alert.runModal()
            } catch { showError(CaptureError.message("无法导出诊断记录，请检查日志目录和目标文件的写入权限。")) }
        }
    }

    @objc private func clearTimingLogs() {
        Task {
            do { try await CaptureTiming.log().clear() }
            catch { showError(CaptureError.message("无法清除诊断记录，请检查日志目录的写入权限。")) }
        }
    }
    private func refreshSettingsStatus() {
        if launchAtLoginButton != nil { refreshLoginItemStatus(SMAppService.mainApp.status) }
        let authorized = permissionAccess.isAuthorized()
        permissionButton?.isEnabled = !permissionRequestPending && !authorized
        permissionButton?.title = permissionRequestPending ? "正在申请…" : (authorized ? "录屏权限已开启" : (hasRequestedPermission ? "重新申请录屏权限" : "申请录屏权限"))
        if permissionRequestPending {
            permissionStatusLabel?.stringValue = "正在等待系统授权。只会发起一次请求，请处理 macOS 的提示。"
        } else if authorized {
            permissionStatusLabel?.stringValue = "屏幕录制权限已开启。可点击上方按钮验证截图。"
        } else if hasRequestedPermission {
            permissionStatusLabel?.stringValue = "系统尚未授予当前应用录屏权限。可点击右侧‘打开系统录屏设置’处理；也可点击重新申请，让系统决定是否展示授权窗口。授权后按系统提示重新打开。"
        } else {
            permissionStatusLabel?.stringValue = "点击‘申请录屏权限’向系统发起一次授权请求；‘打开系统录屏设置’仅打开设置页面。若开关已开启仍不可用，请核对下方安装路径。"
        }
        hotkeyStatusLabel?.stringValue = hotkeyWarnings.isEmpty
            ? "当前快捷键：区域截图 \(normal.label)" + (scrollShortcutEnabled ? " · 长截图 \(scroll.label)" : "；长截图与 GIF 从截图工具栏进入") + "。关闭本窗口后仍常驻菜单栏。"
            : hotkeyWarnings.joined(separator: "\n")
    }
    func applicationDidBecomeActive(_ notification: Notification) { refreshSettingsStatus() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 再次启动只复用菜单栏进程，不把设置当主窗口。
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main struct ScreenshotMain {
    @MainActor static func main() {
        if let index = CommandLine.arguments.firstIndex(of: "--apply-update") {
            guard CommandLine.arguments.count == index + 2 else { exit(1) }
            exit(UpdateInstaller.runHelper(manifest: CommandLine.arguments[index + 1]))
        }
        if CommandLine.arguments.contains("--permission-status") {
            print("Screen capture authorized: \(CGPreflightScreenCaptureAccess())"); return
        }
        if CommandLine.arguments.contains("--packaged-resources-test") {
            do { try AppLocalization.verifyPackagedResources(); print("PACKAGED RESOURCES PASSED") }
            catch { fputs("PACKAGED RESOURCES FAILED: \(error)\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--diagnostics-self-test") {
            Task {
                do { try await runDiagnosticsSelfTest(); exit(0) }
                catch { fputs("DIAGNOSTICS SELF-TEST FAILED: \(error)\n", stderr); exit(1) }
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
