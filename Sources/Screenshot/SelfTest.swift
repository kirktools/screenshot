import AppKit
import Carbon
import KirkLogging
import KirkTranslation
import KirkTranslationUI
import ServiceManagement
import SwiftUI
import StitchCore
import UniformTypeIdentifiers

/// 不读取桌面、不申请权限：验证平台渲染、拼接方向和实际导出像素。
@MainActor func runSelfTest() async throws {
    guard localized("capture.normal") != "capture.normal" else { throw CaptureError.message("运行位置的语言资源未加载") }
    try await runDiagnosticsSelfTest()
    try runEditorSaveSuspensionSelfTest()
    try await runEditorControlsSelfTest()
    try runPinnedImageLayoutSelfTest()
    try runPinnedImageActionsSelfTest()
    try runLongImageBudgetSelfTest()
    try runNewTextDefaultsSelfTest()
    try runEditorLayoutSelfTest()
    try runGIFToolbarEntrySelfTest()
    try runToolbarInputSelfTest()
    try runTextTransformSelfTest()
    try runTextObjectSelfTest()
    try runSelectionSelfTest()
    try await runFrozenSelectionSelfTest()
    try runPermissionFlowSelfTest()
    try runUpdateSelfTest()
    try runGIFEncodingSelfTest()
    try runCaptureTextRecognitionSelfTest()
    try await runCaptureTextPanelLayoutSelfTest()
    try runSharedTranslationViewSelfTest()
    try runCaptureAISettingsSuspensionSelfTest()
    try await runCloudTranslationSelfTest()
    print("截图文字：合成图片识别、打码后不再读出文字通过")
    func require(_ condition: Bool, _ message: String) throws { if !condition { throw CaptureError.message(message) } }
    let width = 160, height = 400
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height { for x in 0..<width {
        let i = (y * width + x) * 4
        var value = UInt64(y * width + x + 1) &* 0x9E3779B97F4A7C15
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        pixels[i] = UInt8(value & 255); pixels[i+1] = UInt8((value >> 8) & 255); pixels[i+2] = UInt8((value >> 16) & 255)
    } }
    let data = Data(pixels) as CFData
    let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    try runCaptureResizeSelfTest(image: image)
    try runShapeEditingSelfTest(image: image)
    let a = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: 260))!
    let b = image.cropping(to: CGRect(x: 0, y: 100, width: width, height: 260))!
    let match = StitchMatcher().match(previous: a.grayFrame(), next: b.grayFrame())
    try require(match == .append(rows: 100), "采样方向或接缝不正确：\(match)")
    let joined = compose([StitchPiece(image: a, addedRows: 260, frame: a.grayFrame()), StitchPiece(image: b, addedRows: 100, frame: b.grayFrame())])!
    let expected = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: 360))!
    try require(StitchMatcher().difference(joined.grayFrame(), expected.grayFrame()) < 0.1, "拼接像素不等于原图")
    try require(StitchMatcher().difference(render(EditState(image: a))!.grayFrame(), a.grayFrame()) < 0.1, "编辑渲染发生翻转")
    let masked = EditState(image: a, annotations: [Annotation(tool: .redact, start: CGPoint(x: 20, y: 25), end: CGPoint(x: 80, y: 95))])
    let rendered = render(masked)!
    let png = try rendered.png()
    let decoded = CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithData(png as CFData, nil)!, 0, nil)!
    let region = decoded.cropping(to: CGRect(x: 25, y: 30, width: 45, height: 55))!.grayFrame()
    try require(region.pixels.allSatisfy { $0 == 0 }, "导出 PNG 的打码未生效")
    let canvas = EditorCanvas(image: a)
    canvas.apply(Annotation(tool: .redact, start: CGPoint(x: 20, y: 25), end: CGPoint(x: 80, y: 95)))
    canvas.apply(Annotation(tool: .crop, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 100, y: 120)))
    try require(canvas.state.image.width == 90 && canvas.state.image.height == 110, "裁剪尺寸不正确")
    canvas.undo(nil)
    try require(canvas.state.image.width == width && canvas.state.annotations.count == 1, "裁剪撤销失败")
    canvas.redo(nil)
    try require(canvas.state.image.width == 90, "裁剪重做失败")
    canvas.undo(nil); canvas.undo(nil)
    try require(canvas.state.annotations.isEmpty, "标注撤销失败")
    canvas.apply(Annotation(tool: .rectangle, start: .zero, end: CGPoint(x: 40, y: 40)))
    canvas.redo(nil)
    try require(canvas.state.annotations.count == 1 && canvas.state.image.width == width, "新编辑没有清空重做历史")
    // 原位编辑位置、浮动工具栏及关闭后遮罩释放；不读取桌面。
    let selection = CGRect(x: NSScreen.main!.visibleFrame.minX + 100, y: NSScreen.main!.visibleFrame.minY + 200, width: 80, height: 130)
    let overlay = EditorController(image: a, region: selection, allowScroll: true)
    overlay.showWindow(nil)
    try require(overlay.diagnosticGeometry.image == selection, "普通截图没有保留原选区位置")
    let shields = NSApp.windows.filter { $0.contentView is EditorBackdrop && $0.isVisible }
    try require(!shields.isEmpty, "截图遮罩未创建")
    overlay.canvas.apply(Annotation(tool: .rectangle, start: .zero, end: CGPoint(x: 10, y: 10)))
    for shield in shields {
        // 模拟点击外部导致的窗口前移，不能遮住选区或丢失编辑状态。
        shield.orderFrontRegardless()
        try require(shield.level.rawValue < overlay.window!.level.rawValue, "点击外部可使同级遮罩盖住截图选区")
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 5, y: 5), modifierFlags: [], timestamp: 0, windowNumber: shield.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        shield.contentView!.mouseDown(with: event)
        try require(overlay.window!.isVisible && overlay.window!.isKeyWindow && overlay.diagnosticGeometry.toolbarVisible, "点击外部后未恢复截图编辑焦点")
        try require(overlay.diagnosticGeometry.image == selection && overlay.canvas.state.annotations.count == 1, "点击外部丢失选区或标注")
    }
    overlay.canvas.undo(nil)

    if let directory = ProcessInfo.processInfo.environment["SCREENSHOT_SELFTEST_DIR"],
       let view = overlay.diagnosticToolbarViews.first,
       let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent("toolbar-check.png"))
    }
    print("OVERLAY GEOMETRY: \(overlay.diagnosticGeometry)")
    try require(overlay.diagnosticGeometry.toolbar.height >= 32, "工具栏高度不足，只有 isVisible 不能证明用户能看到它")
    try require(overlay.diagnosticGeometry.toolbarVisible && overlay.diagnosticGeometry.toolbar.width > 200, "浮动工具栏不可见或尺寸异常")
    try require(overlay.canvas.zoom == 0.5, "Retina 原位标注缩放不正确")
    try require(!overlay.diagnosticGeometry.scrolling && overlay.diagnosticGeometry.elasticity == .none, "普通截图仍允许滚动或弹性回弹")
    let toolbarViews = overlay.diagnosticToolbarViews
    guard let blue = toolbarViews.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == "蓝色" }),
          let widths = toolbarViews.compactMap({ $0 as? NSSegmentedControl }).first(where: { $0.toolTip(forSegment: 0) == "细" }) else {
        throw CaptureError.message("工具栏缺少颜色、线宽或形状选择")
    }
    blue.performClick(nil)
    widths.selectedSegment = 2; _ = widths.sendAction(widths.action, to: widths.target)
    overlay.shapeMenu.performActionForItem(at: 1)
    try require(overlay.canvas.selectedColor == .blue && overlay.canvas.strokeWidth == 6 && overlay.canvas.tool == .ellipse, "样式控件未改变当前画笔")
    let circle = Annotation(tool: .ellipse, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 100, y: 120), color: .blue, lineWidth: 8)
    overlay.canvas.apply(circle)
    overlay.canvas.selectedColor = .green; overlay.canvas.strokeWidth = 1.5
    try require(overlay.canvas.state.annotations.first?.color == .blue && overlay.canvas.state.annotations.first?.lineWidth == 8, "改变样式意外修改已有标注")
    let color = NSBitmapImageRep(cgImage: render(overlay.canvas.state)!).colorAt(x: 99, y: 70)!.usingColorSpace(.sRGB)!
    try require(color.blueComponent > 0.9 && color.redComponent < 0.2, "圆形导出未使用选定颜色")
    overlay.canvas.undo(nil); overlay.canvas.redo(nil)
    try require(overlay.canvas.state.annotations.first?.color == .blue && overlay.canvas.state.annotations.first?.lineWidth == 8, "撤销重做未保留标注样式")

    overlay.canvas.apply(Annotation(tool: .redact, start: CGPoint(x: 20, y: 25), end: CGPoint(x: 80, y: 95)))
    try require(render(overlay.canvas.state)!.cropping(to: CGRect(x: 25, y: 30, width: 45, height: 55))!.grayFrame().pixels.allSatisfy { $0 == 0 }, "原位标注打码未生效")
    overlay.canvas.tool = .text
    let textClick = NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 20, y: 80), modifierFlags: [], timestamp: 0, windowNumber: overlay.window!.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    overlay.canvas.mouseDown(with: textClick)
    guard let field = overlay.canvas.subviews.compactMap({ $0 as? NSTextField }).first else {
        throw CaptureError.message("文字工具没有在图片上创建输入框")
    }
    if let editor = field.currentEditor() { editor.string = "原位中文测试" } else { field.stringValue = "原位中文测试" }
    overlay.canvas.commitText()
    try require(overlay.canvas.state.annotations.last?.text == "原位中文测试", "内嵌文字尚未失焦时提交丢失内容")
    overlay.canvas.cancelRequested?()
    try require(!overlay.diagnosticGeometry.toolbarVisible && overlay.diagnosticGeometry.backdrops == 0 && overlay.window?.isVisible == false, "取消后遗留编辑遮罩或工具栏")
    let boundary = CaptureBoundary(region: selection)
    try require(boundary.window.ignoresMouseEvents && !boundary.window.canBecomeKey, "滚动边框抢占鼠标或键盘焦点")
    try require(!boundary.window.hidesOnDeactivate, "边框在目标应用恢复焦点后会自动隐藏")
    boundary.close()
    let negativeScreen = CGRect(x: -1600, y: -200, width: 1600, height: 1000)
    let placement = CaptureLayout.toolbar(near: CGRect(x: -900, y: 300, width: 600, height: 300), size: CGSize(width: 600, height: 50), within: negativeScreen)
    try require(negativeScreen.contains(placement) && placement.maxY < 300, "负坐标屏幕工具栏定位错误")
    let menuSize = CGSize(width: 180, height: 72)
    let lowerMenu = CaptureLayout.menuTopLeft(under: placement, alignedTo: placement.minX, size: menuSize, within: negativeScreen)
    try require(lowerMenu.x == placement.minX && lowerMenu.y == placement.minY - 4, "二级菜单未从工具栏下缘展开")
    let bottomToolbar = CGRect(x: -250, y: -176, width: 230, height: 48)
    let upperMenu = CaptureLayout.menuTopLeft(under: bottomToolbar, alignedTo: -40, size: menuSize, within: negativeScreen)
    try require(upperMenu.x + menuSize.width == negativeScreen.maxX && upperMenu.y - menuSize.height == bottomToolbar.maxY + 4,
                "靠近屏幕底部或右侧时二级菜单未翻转或夹紧")
    let path = ProcessInfo.processInfo.environment["SCREENSHOT_SELFTEST_DIR"] ?? NSTemporaryDirectory()
    let output = URL(fileURLWithPath: path).appendingPathComponent("screenshot-selftest.png")
    try png.write(to: output, options: .atomic)
    try require(FileManager.default.fileExists(atPath: output.path), "PNG 写入失败")
    // 显式启用时才修改真实剪贴板，避免 CI 或普通自测覆盖用户内容。
    if ProcessInfo.processInfo.environment["SCREENSHOT_TEST_CLIPBOARD"] == "1" {
        let pb = NSPasteboard.general
        let saved = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let value = item.data(forType: type) { copy.setData(value, forType: type) } }
            return copy
        }
        defer { pb.clearContents(); if !saved.isEmpty { pb.writeObjects(saved) } }
        pb.clearContents()
        try require(pb.setData(png, forType: .png), "剪贴板写入失败")
        try require(pb.data(forType: .png) == png, "剪贴板读取失败")
        let complete = EditorController(image: a, region: selection)
        var dismissed = false
        complete.dismissed = { dismissed = true }
        complete.showWindow(nil)
        complete.canvas.finishRequested?()
        try require(dismissed && complete.window?.isVisible == false && !complete.diagnosticGeometry.toolbarVisible, "回车没有复制并关闭原位编辑")
        try require(pb.data(forType: .png) != nil, "完成未输出剪贴板 PNG")
    }
    print("PNG export, redaction, image orientation, composition verified: \(output.path)")
}

@MainActor func runCaptureSmokeTest() async throws {
    guard CGPreflightScreenCaptureAccess() else { throw CaptureError.message("未授予屏幕录制权限；未申请、未截屏。") }
    guard let screen = NSScreen.screens.first else { throw CaptureError.message("没有可用显示器") }
    let provider = MacCaptureProvider()
    try await provider.prepare()
    let rect = CGRect(x: screen.frame.minX + 100, y: screen.frame.minY + 100, width: 160, height: 120)
    let image = try await provider.capture(rect)
    let scale = screen.backingScaleFactor
    guard image.width == Int(160 * scale), image.height == Int(120 * scale) else { throw CaptureError.message("Retina 截图尺寸不符合预期") }
    let directory = ProcessInfo.processInfo.environment["SCREENSHOT_SELFTEST_DIR"] ?? NSTemporaryDirectory()
    let path = URL(fileURLWithPath: directory).appendingPathComponent("desktop-smoke.png")
    try image.png().write(to: path, options: .atomic)
    for _ in 0..<3 {
        let stream = try await provider.makeStream(rect)
        try await stream.start()
        let frames = stream.frames
        do {
            let first = try await withThrowingTaskGroup(of: CapturedFrame.self) { group in
                group.addTask {
                    for try await frame in frames { return frame }
                    throw CaptureError.message("持续采集未产生有效帧")
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(4))
                    throw CaptureError.message("等待持续采集首帧超时")
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            guard first.image.width == image.width, first.image.height == image.height else {
                throw CaptureError.message("持续采集 Retina 尺寸与普通截图不一致")
            }
            await stream.stop()
            await stream.stop() // 重复结束应安全，不保留系统缓冲区。
        } catch { await stream.stop(); throw error }
    }
    print("SCSTREAM SMOKE PASSED: 3 start / first-frame / stop cycles, 2x pixel dimensions verified")
    print("CAPTURE SMOKE PASSED: \(image.width) x \(image.height), scale=\(scale). Local private output: \(path.path)")
}

@MainActor func runHotkeySmokeTest(_ registry: HotkeyRegistry) throws {
    let enter = Shortcut(key: 36, modifiers: 0, label: "Return")
    let escape = Shortcut(key: 53, modifiers: 0, label: "Esc")
    defer {
        for name in ["test.enter", "test.escape", "test.collision", "test.system", "test.fallback"] { registry.unregister(name) }
    }
    guard registry.register("test.enter", shortcut: enter, action: {}),
          registry.register("test.enter", shortcut: enter, action: {}),
          registry.register("test.escape", shortcut: escape, action: {}) else { throw CaptureError.message("会话热键无法注册") }
    guard !registry.register("test.collision", shortcut: enter, action: {}) else { throw CaptureError.message("未检测到重复热键注册") }
    guard let reserved = Shortcut.systemBindings()?.first(where: { $0.modifiers != 0 && $0.key <= 127 }) else {
        throw CaptureError.message("无法找到启用的系统快捷键，不能验证系统冲突回归")
    }
    guard !registry.register("test.system", shortcut: reserved, action: {}), registry.lastError?.contains("macOS") == true else {
        throw CaptureError.message("错误接受了 macOS 已启用的系统快捷键")
    }
    guard registry.register("test.fallback", shortcut: .fallbackScroll, action: {}) else {
        throw CaptureError.message("备用长截图快捷键不可用：\(registry.lastError ?? "未知错误")")
    }
    print("HOTKEY SMOKE PASSED: Return / Escape, duplicate binding, macOS reserved shortcut rejection, fallback binding")
}

@MainActor func runStartupSmokeTest(_ delegate: AppDelegate) async throws {
    delegate.configureMenuBar()
    guard let menu = delegate.menuBarMenu else { throw CaptureError.message("启动缺少菜单栏入口") }
    guard !NSApp.windows.contains(where: { $0.title == "\(ApplicationFlavor.name) · 设置" && $0.isVisible }) else { throw CaptureError.message("启动自动打开了设置") }
    _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
    guard !NSApp.windows.contains(where: { $0.title == "\(ApplicationFlavor.name) · 设置" && $0.isVisible }) else { throw CaptureError.message("再次启动自动打开了设置") }
    guard menu.items.first?.title == ApplicationFlavor.name else { throw CaptureError.message("菜单未区分开发版与日常版") }
    if ApplicationFlavor.isDevelopment {
        guard !menu.items.contains(where: { $0.title == "检查更新…" }) else { throw CaptureError.message("开发版仍提供正式自动更新入口") }
        guard !UpdatePaths.isInstalledPath(Bundle.main.bundleURL) else { throw CaptureError.message("开发版安装路径被更新器接受") }
    }
    let settings = menu.items.first { $0.title == localized("settings") }!
    NSApp.sendAction(settings.action!, to: settings.target, from: settings)
    guard let window = NSApp.windows.first(where: { $0.title == "\(ApplicationFlavor.name) · 设置" }), window.isVisible else { throw CaptureError.message("设置菜单不能打开窗口") }
    guard NSApp.mainMenu?.items.first?.submenu?.items.contains(where: { $0.keyEquivalent == "," && $0.target as? AppDelegate === delegate }) == true else { throw CaptureError.message("缺少标准设置快捷键") }
    func launchAtLoginButton(in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == localized("settings.launch_at_login") {
            return button
        }
        return view.subviews.lazy.compactMap { launchAtLoginButton(in: $0) }.first
    }
    let loginStatus = SMAppService.mainApp.status
    let expectedState: NSControl.StateValue = loginStatus == .enabled || loginStatus == .requiresApproval ? .on : .off
    guard let launchAtLogin = window.contentView.flatMap({ launchAtLoginButton(in: $0) }),
          launchAtLogin.isEnabled, launchAtLogin.state == expectedState else {
        throw CaptureError.message("开机自启开关不可用或未反映系统登录项状态")
    }
    window.close()
    delegate.permissionAccess = ScreenPermissionAccess(isAuthorized: { false }, request: { false }, openSettings: {}, wasRequested: { true }, recordRequest: {})
    delegate.schedulePermissionRequest = { $0() }
    delegate.capture(scrolling: false)
    delegate.capture(scrolling: false)
    guard !window.isVisible, !delegate.hasVisiblePermissionHint else { throw CaptureError.message("未授权截图叠加了应用提示或打开设置：" + delegate.permissionHintDiagnostics) }
    delegate.dismissPermissionHint()
    _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: true)
    guard !window.isVisible else { throw CaptureError.message("重开应用弹出了设置") }
    NSApp.sendAction(settings.action!, to: settings.target, from: settings)
    guard window.isVisible, NSApp.windows.filter({ $0.title == window.title }).count == 1 else { throw CaptureError.message("不能重复从菜单打开唯一设置窗口") }
    window.close()
    print("Quiet startup/reopen, menu settings, launch at login, command-comma and permission hint verified")
}

/// 仅渲染本应用控件与生成内容，供文档使用；不读取桌面或私人聊天。
/// 使用假的系统权限接口验证真实按钮 action；不读取屏幕、不申请实际权限。
@MainActor func runPermissionFlowSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws {
        if !value { throw CaptureError.message("权限流程：" + message) }
    }
    let delegate = AppDelegate()
    var authorized = false, requests = 0, settingsOpens = 0
    var scheduled: [() -> Void] = []
    delegate.schedulePermissionRequest = { scheduled.append($0) }
    delegate.permissionAccess = ScreenPermissionAccess(isAuthorized: { authorized }, request: { requests += 1; return false }, openSettings: { settingsOpens += 1 }, wasRequested: { false }, recordRequest: {})
    delegate.openSettings()
    let window = NSApp.windows.first { $0.title == "\(ApplicationFlavor.name) · 设置" && $0.isVisible }!
    defer { window.close() }
    func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
    let request = buttons(window.contentView!).first { $0.title == "申请录屏权限" }!
    // 原 runModal 实现在这里不会返回；新 action 必须先返回，再异步调用系统。
    NSApp.sendAction(request.action!, to: request.target, from: request)
    try require(requests == 0 && NSApp.modalWindow == nil && !request.isEnabled, "申请按钮同步阻塞或创建了模态窗口")
    NSApp.sendAction(request.action!, to: request.target, from: request)
    try require(scheduled.count == 1, "重复点击创建了多个授权任务")
    scheduled.removeFirst()()
    try require(requests == 1 && settingsOpens == 0 && request.isEnabled && request.title == "重新申请录屏权限", "重复触发系统请求，或请求结束后按钮未恢复")
    request.performClick(nil)
    try require(scheduled.count == 1 && requests == 1 && settingsOpens == 0 && NSApp.modalWindow == nil, "显式重试没有异步请求系统")
    scheduled.removeFirst()()
    try require(requests == 2, "历史请求阻断了显式重试")
    delegate.capture(scrolling: false)
    delegate.capture(scrolling: true)
    try require(scheduled.count == 1 && requests == 2 && settingsOpens == 0 && !delegate.hasVisiblePermissionHint, "截图没有直接请求系统，或叠加了应用通知")
    scheduled.removeFirst()()
    try require(requests == 3, "截图请求被历史记录拦截")
    authorized = true
    request.performClick(nil)
    try require(requests == 3 && settingsOpens == 0, "已授权仍触发申请")
    try require(buttons(window.contentView!).contains { $0.title == "打开系统录屏设置" }, "缺少直接进入系统设置的出口")
    let privacy = buttons(window.contentView!).first { $0.title == "打开系统录屏设置" }!
    privacy.performClick(nil)
    try require(settingsOpens == 1 && requests == 3, "打开设置按钮错误地申请权限")
    window.close()
    _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
    try require(!window.isVisible && NSApp.modalWindow == nil, "关闭设置后重新启动擅自弹出设置")
    delegate.openSettings()
    try require(window.isVisible, "显式操作不能重新打开设置")
    // 首次截图直接请求系统；历史记录不能阻止新进程首次明确请求。
    var rememberedRequest = false, firstRequests = 0
    let first = AppDelegate()
    var firstScheduled: [() -> Void] = []
    let access = ScreenPermissionAccess(isAuthorized: { false }, request: { firstRequests += 1; return false },
        openSettings: { settingsOpens += 1 }, wasRequested: { rememberedRequest }, recordRequest: { rememberedRequest = true })
    first.permissionAccess = access
    first.schedulePermissionRequest = { firstScheduled.append($0) }
    window.close()
    first.capture(scrolling: false); first.capture(scrolling: true)
    try require(firstScheduled.count == 1 && rememberedRequest && firstRequests == 0 && !window.isVisible,
                "首次截图没有异步单次申请，或弹出了应用设置")
    firstScheduled.removeFirst()()
    try require(firstRequests == 1 && !first.hasVisiblePermissionHint, "系统请求尚未确定时叠加了应用权限提示")
    first.dismissPermissionHint()
    let restarted = AppDelegate(); restarted.permissionAccess = access
    var restartedScheduled: [() -> Void] = []
    restarted.schedulePermissionRequest = { restartedScheduled.append($0) }
    restarted.capture(scrolling: false)
    try require(restartedScheduled.count == 1 && !restarted.hasVisiblePermissionHint && firstRequests == 1, "旧记录阻止了新进程明确截图时请求系统")
    restartedScheduled.removeFirst()()
    try require(firstRequests == 2, "新进程没有调用系统接口")
    restarted.dismissPermissionHint(); delegate.dismissPermissionHint()
    print("权限流程：首次截图原生请求、显式重试、旧记录不阻断、快捷键防重复及系统设置直达通过")
}

@MainActor private func runShapeEditingSelfTest(image: CGImage) throws {
    let canvas = EditorCanvas(image: image)
    canvas.maximumZoom = 0.5
    canvas.layoutImage()
    let window = NSWindow(contentRect: canvas.frame, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = canvas
    defer { window.close() }

    func event(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) -> NSEvent {
        let location = canvas.convert(CGPoint(x: x * canvas.zoom, y: y * canvas.zoom), to: nil)
        return NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw CaptureError.message(message) }
    }

    for tool in [EditTool.rectangle, .ellipse] {
        canvas.tool = tool
        canvas.selectedColor = .blue
        canvas.strokeWidth = 4
        canvas.mouseDown(with: event(.leftMouseDown, x: 100, y: 120))
        canvas.mouseUp(with: event(.leftMouseUp, x: 30, y: 40))
        try require(canvas.state.annotations.count == 1, "未创建形状")
        let original = canvas.state.annotations[0]

        // 切换工具清除选择，然后从轮廓重新选中已有形状。
        canvas.tool = .arrow
        canvas.tool = tool
        canvas.mouseDown(with: event(.leftMouseDown, x: 65, y: 40))
        canvas.mouseUp(with: event(.leftMouseUp, x: 65, y: 40))
        canvas.mouseDown(with: event(.leftMouseDown, x: 65, y: 80))
        canvas.mouseDragged(with: event(.leftMouseDragged, x: 75, y: 100))
        try require(canvas.state.annotations[0].rect == original.rect, "拖动预览提前修改了提交状态")
        canvas.mouseUp(with: event(.leftMouseUp, x: 75, y: 100))
        let moved = original.rect.offsetBy(dx: 10, dy: 20)
        try require(canvas.state.annotations[0].rect == moved, "移动形状位置错误")

        canvas.mouseDown(with: event(.leftMouseDown, x: moved.maxX, y: moved.maxY))
        canvas.mouseDragged(with: event(.leftMouseDragged, x: 125, y: 158))
        canvas.mouseUp(with: event(.leftMouseUp, x: 130, y: 165))
        let resized = canvas.state.annotations[0]
        try require(canvas.state.annotations.count == 1 && resized.rect == CGRect(x: 40, y: 60, width: 90, height: 105),
                    "缩放形状未固定对角或未使用松开位置")
        try require(resized.tool == tool && resized.color == .blue && resized.lineWidth == 8, "缩放修改了形状样式")
        let edgeDrags: [(start: CGPoint, end: CGPoint, expected: CGRect)] = [
            (CGPoint(x: 85, y: 60), CGPoint(x: 100, y: 50), CGRect(x: 40, y: 50, width: 90, height: 115)),
            (CGPoint(x: 85, y: 165), CGPoint(x: 100, y: 180), CGRect(x: 40, y: 50, width: 90, height: 130)),
            (CGPoint(x: 40, y: 115), CGPoint(x: 30, y: 130), CGRect(x: 30, y: 50, width: 100, height: 130)),
            (CGPoint(x: 130, y: 115), CGPoint(x: 145, y: 130), CGRect(x: 30, y: 50, width: 115, height: 130)),
        ]
        for (start, end, expected) in edgeDrags {
            canvas.mouseDown(with: event(.leftMouseDown, x: start.x, y: start.y))
            canvas.mouseDragged(with: event(.leftMouseDragged, x: end.x, y: end.y))
            canvas.mouseUp(with: event(.leftMouseUp, x: end.x, y: end.y))
            try require(canvas.state.annotations.count == 1 && canvas.state.annotations[0].rect == expected,
                        "边中点缩放应只调整所拖动的边")
        }
        for _ in edgeDrags { canvas.undo(nil) }
        try require(canvas.state.annotations[0].rect == resized.rect, "撤销未还原四次单边缩放")
        canvas.undo(nil)
        try require(canvas.state.annotations[0].rect == moved, "一次撤销应还原整个缩放手势")
        canvas.undo(nil)
        try require(canvas.state.annotations[0].rect == original.rect, "一次撤销应还原整个移动手势")
        canvas.redo(nil); canvas.redo(nil)
        try require(canvas.state.annotations[0].rect == resized.rect, "重做未恢复形状调整")
        canvas.undo(nil); canvas.undo(nil); canvas.undo(nil)
        try require(canvas.state.annotations.isEmpty, "选择形状产生了额外撤销记录")
    }
}

@MainActor private func runTextObjectSelfTest() throws {
    func require(_ value: Bool) throws { if !value { throw CaptureError.message("文字对象编辑回归失败") } }
    let ctx = CGContext(data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
    let canvas = EditorCanvas(image: ctx.makeImage()!)
    canvas.apply(Annotation(tool: .text, start: CGPoint(x: 40, y: 50), end: .zero, text: "Watermark"))
    canvas.selectText(at: CGPoint(x: 45, y: 55))
    try require(canvas.selectedText == 0)
    let before = try render(canvas.state)!.png()
    canvas.styleSelectedText(fontSize: 44, rotation: 35, opacity: 0.4)
    try require(canvas.state.annotations[0].fontSize == 44 && canvas.state.annotations[0].rotation == 35)
    try require(try render(canvas.state)!.png() != before)
    canvas.undo(nil); try require(canvas.state.annotations[0].rotation == 0)
    canvas.redo(nil); try require(canvas.state.annotations[0].rotation == 35)
    let a = canvas.state.annotations[0]
    try require(a.containsText(a.start))
    try require(!a.containsText(CGPoint(x: 290, y: 190)))
}

/// 真正创建 AppKit 字段编辑器，覆盖“能渲染但无法键盘输入”的回归。
@MainActor private func runToolbarInputSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CaptureError.message(message) } }
    let ctx = CGContext(data: nil, width: 400, height: 240, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let editor = EditorController(image: ctx.makeImage()!, region: CGRect(x: 100, y: 200, width: 400, height: 240))
    editor.showWindow(nil); defer { editor.close() }
    try require(editor.canvas.tool == .rectangle, "新截图应默认矩形，不能默认箭头")
    let shape = editor.diagnosticToolbarViews.compactMap { $0 as? NSButton }.first { $0.toolTip == "矩形 / 圆形" }
    try require(shape?.state == .on, "默认矩形按钮与画布工具不一致")
    let palette = captureToolbar(views: [])
    try require(!(palette is NSVisualEffectView), "工具栏不能对标注色块应用 vibrancy 混色")
    try require(palette.layer?.backgroundColor?.alpha == 1, "工具栏底色必须不透明，避免随截图背景改变")
    let screen = editor.window!.screen!.visibleFrame
    editor.moveToolbar(to: CGPoint(x: screen.minX+30, y: screen.minY+40))
    let moved = editor.diagnosticGeometry.toolbar.origin
    editor.chooseTool(.text)
    try require(editor.diagnosticGeometry.toolbar.origin == moved, "切换工具后工具栏拖动位置丢失")
    editor.moveToolbar(to: CGPoint(x: screen.minX-1000, y: screen.minY-1000))
    try require(screen.contains(editor.diagnosticGeometry.toolbar), "拖动工具栏可移出可见屏幕")
    editor.chooseTool(.redact)
    let collapsedHeight = editor.diagnosticGeometry.toolbar.height
    let views = editor.diagnosticToolbarViews
    let textButton = views.compactMap { $0 as? NSButton }.first { $0.toolTip == "文字" }!
    textButton.performClick(nil)
    let advanced = views.compactMap { $0 as? NSButton }.first { $0.toolTip == "精确调整字号、旋转和不透明度" }!
    advanced.performClick(nil)
    try require(editor.diagnosticGeometry.toolbar.height > collapsedHeight, "文字样式未按需展开")
    editor.canvas.apply(Annotation(tool: .text, start: CGPoint(x: 20, y: 20), end: .zero, text: "Test"))
    editor.canvas.selectText(at: CGPoint(x: 22, y: 22))
    for (name, value) in [("字号", "48"), ("旋转°", "30"), ("不透明度%", "40")] {
        let field = views.compactMap { $0 as? NSTextField }.first { $0.identifier?.rawValue == name }!
        guard let panel = field.window else { throw CaptureError.message("参数输入框没有窗口") }
        try require(panel.canBecomeKey, "编辑工具栏不能接受键盘焦点")
        panel.makeKeyAndOrderFront(nil); field.selectText(nil)
        guard let input = field.currentEditor() as? NSTextView else { throw CaptureError.message("参数输入框无法创建实际字段编辑器") }
        input.insertText(value, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        panel.makeFirstResponder(nil)
    }
    let a = editor.canvas.state.annotations[0]
    try require(a.fontSize == 48 && a.rotation == 30 && abs(a.opacity - 0.4) < 0.001, "字段失焦未应用字号、旋转或不透明度")
    editor.chooseTool(.redact)
    try require(editor.diagnosticGeometry.toolbar.height == collapsedHeight, "收起样式后工具栏未恢复单行")
}

@MainActor private func runTextTransformSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CaptureError.message(message) } }
    let ctx = CGContext(data: nil, width: 1000, height: 600, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let canvas = EditorCanvas(image: ctx.makeImage()!); canvas.tool = .text
    let a = Annotation(tool: .text, start: CGPoint(x: 300, y: 240), end: .zero, text: "Text", fontSize: 28, rotation: 35)
    let pivot = a.textPoint(CGPoint(x: a.textSize.width/2, y: a.textSize.height/2))
    for zoom: CGFloat in [0.5, 1] {
        canvas.state.annotations = [a]; canvas.zoom = zoom
        canvas.selectText(at: a.textPoint(CGPoint(x: 3, y: 3)))
        let handle = a.textHandlePoints(zoom: zoom)[3]
        try require(canvas.beginTextTransform(at: handle), "缩放角点没有命中")
        let target = CGPoint(x: pivot.x + 2*(handle.x-pivot.x), y: pivot.y + 2*(handle.y-pivot.y))
        canvas.updateTextTransform(at: target); canvas.updateTextTransform(at: target); canvas.endTextTransform()
        let scaled = canvas.state.annotations[0]
        let center = scaled.textPoint(CGPoint(x: scaled.textSize.width/2, y: scaled.textSize.height/2))
        try require(abs(scaled.fontSize-56) < 0.001 && hypot(center.x-pivot.x, center.y-pivot.y) < 0.001, "文字缩放发生中心漂移")
        canvas.undo(nil); try require(canvas.state.annotations[0].fontSize == 28, "一次拖动未能一次撤销")
        canvas.redo(nil); try require(abs(canvas.state.annotations[0].fontSize-56) < 0.001, "缩放重做失败")
        canvas.state.annotations = [a]; canvas.zoom = zoom; canvas.selectText(at: a.textPoint(CGPoint(x: 3, y: 3)))
        let rotate = a.textHandlePoints(zoom: zoom)[4]
        try require(canvas.beginTextTransform(at: rotate), "旋转手柄没有命中")
        let turned = CGPoint(x: pivot.x-(rotate.y-pivot.y), y: pivot.y+(rotate.x-pivot.x))
        canvas.updateTextTransform(at: turned); canvas.endTextTransform()
        try require(abs(canvas.state.annotations[0].rotation-125) < 0.001, "旋转手柄角度错误")
        canvas.selectText(at: canvas.state.annotations[0].start)
        let previous = canvas.state.annotations[0]
        let cancelHandle = previous.textHandlePoints(zoom: zoom)[3]
        try require(canvas.beginTextTransform(at: cancelHandle), "旋转后缩放手柄未命中")
        canvas.updateTextTransform(at: CGPoint(x: cancelHandle.x+80, y: cancelHandle.y+80)); canvas.endTextTransform(cancel: true)
        try require(canvas.state.annotations[0].fontSize == previous.fontSize, "取消手势未恢复原文字")
    }
}

@MainActor private func runEditorControlsSelfTest() async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CaptureError.message(message) } }
    let ctx = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
    let image = ctx.makeImage()!
    let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    let region = CGRect(x: visible.minX + 100, y: visible.minY + 120, width: 320, height: 200)
    let editor = EditorController(image: image, region: region)
    editor.showWindow(nil); defer { editor.close(); EditorHoverHelp.hide() }
    let buttons = editor.diagnosticToolbarViews.compactMap { $0 as? EditorIconButton }
    guard let shape = buttons.first(where: { $0.toolTip == "矩形 / 圆形" }), let pin = buttons.first(where: { $0.toolTip == "钉到屏幕" }) else { throw CaptureError.message("形状或贴图图标缺失") }
    try require(shape.image != nil && !shape.isBordered, "形状按钮丢失图片或仍有外框")
    guard let group = shape.superview as? EditorShapeGroup,
          let dropdown = group.arrangedSubviews.last as? NSButton else { throw CaptureError.message("形状下拉没有组成单个控件") }
    try require(group.spacing == 0 && dropdown.frame.width <= 14.5, "形状箭头仍占用独立工具的宽度")
    try require(abs(dropdown.frame.minX - shape.frame.maxX) <= 1, "形状与下拉箭头存在工具间距")
    editor.chooseTool(.rectangle)
    try require(group.selected, "形状两部分未共享选中状态")
    for button in buttons {
        if let image = button.image {
            try require(image.size == NSSize(width: 24, height: 24) && image.isTemplate, "工具栏混入不同尺寸或非单色图标")
        }
    }
    try require(CaptureIcons.scrollCapture.size == NSSize(width: 24, height: 24), "长截图图标未复用统一尺寸")
    EditorHoverHelp.show(for: shape)
    try await Task.sleep(for: .milliseconds(500))
    try require(EditorHoverHelp.diagnosticWindow?.isVisible == true, "浮层悬停提示不可见")
    try require(EditorHoverHelp.diagnosticWindow!.level.rawValue > shape.window!.level.rawValue, "悬停提示被工具栏遮住")
    EditorHoverHelp.hide()
    try require(EditorHoverHelp.diagnosticWindow?.isVisible == false, "悬停提示未隐藏")
    let expectedRegion = editor.captureRegion!
    pin.performClick(nil)
    guard let pinned = PinnedImage.diagnosticWindows.first else { throw CaptureError.message("钉到屏幕没有生成贴图") }
    try require(pinned.isVisible && pinned.level == .floating, "贴图未置顶")
    try require(pinned.styleMask.contains(.resizable) && pinned.styleMask.contains(.closable), "贴图不能缩放或关闭")
    try require(pinned.contentView is PinnedImageView && pinned.isMovableByWindowBackground, "贴图未提供拖动行为")
    let pinnedContent = pinned.contentRect(forFrameRect: pinned.frame)
    try require(abs(pinnedContent.minX - expectedRegion.minX) <= 1 && abs(pinnedContent.minY - expectedRegion.minY) <= 1, "贴图位置未沿用截图选区")
    try require(abs(pinnedContent.width - expectedRegion.width) <= 1 && abs(pinnedContent.height - expectedRegion.height) <= 1, "贴图尺寸未沿用截图选区")
    pinned.close()
    try require(PinnedImage.diagnosticWindows.isEmpty, "关闭贴图未释放管理引用")
}

@MainActor private func runPinnedImageLayoutSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CaptureError.message(message) } }
    func assertRect(_ actual: CGRect, matches expected: CGRect, tolerance: CGFloat = 0.5, _ message: String) throws {
        try require(
            abs(actual.minX - expected.minX) < tolerance && abs(actual.minY - expected.minY) < tolerance
                && abs(actual.width - expected.width) < tolerance && abs(actual.height - expected.height) < tolerance,
            message
        )
    }

    let available = CGRect(x: 0, y: 25, width: 1440, height: 850)
    let chrome = CGSize(width: 0, height: 28)

    let retinaRegion = CGRect(x: 200, y: 300, width: 320, height: 200)
    let retinaPinned = PinnedImage.contentRect(forImageSize: CGSize(width: 640, height: 400), region: retinaRegion, available: available, backingScale: 2, chromeSize: chrome)
    try assertRect(retinaPinned, matches: retinaRegion, "Retina 贴图未按原选区尺寸与位置生成")

    let smallRegion = CGRect(x: 500, y: 400, width: 48, height: 48)
    let smallPinned = PinnedImage.contentRect(forImageSize: CGSize(width: 96, height: 96), region: smallRegion, available: available, backingScale: 2, chromeSize: chrome)
    try assertRect(smallPinned, matches: smallRegion, "小尺寸贴图被错误放大")

    let topEdgeRegion = CGRect(x: 200, y: 675, width: 320, height: 200)
    let topEdgePinned = PinnedImage.contentRect(forImageSize: CGSize(width: 640, height: 400), region: topEdgeRegion, available: available, backingScale: 2, chromeSize: chrome)
    try require(abs(topEdgePinned.width - 320) < 0.5 && abs(topEdgePinned.height - 200) < 0.5 && topEdgePinned.maxY + chrome.height <= available.maxY + 0.5, "贴近顶部菜单栏的贴图标题栏超出可见区")

    let longPinned = PinnedImage.contentRect(forImageSize: CGSize(width: 800, height: 3000), region: CGRect(x: 200, y: 150, width: 400, height: 500), available: available, backingScale: 2, chromeSize: chrome)
    try require(abs(longPinned.height - 500) < 0.5 && abs(longPinned.width / longPinned.height - 800.0 / 3000.0) < 0.01, "长图贴图未在选区内按原图比例适配")

    let secondaryAvailable = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
    let secondaryRegion = CGRect(x: -1500, y: 300, width: 400, height: 250)
    let secondaryPinned = PinnedImage.contentRect(forImageSize: CGSize(width: 800, height: 500), region: secondaryRegion, available: secondaryAvailable, backingScale: 2, chromeSize: chrome)
    try assertRect(secondaryPinned, matches: secondaryRegion, "副屏负坐标贴图定位错误")

    let fallbackPinned = PinnedImage.contentRect(forImageSize: CGSize(width: 640, height: 400), region: nil, available: available, backingScale: 2, chromeSize: chrome)
    try require(abs(fallbackPinned.width - 320) < 0.5 && abs(fallbackPinned.height - 200) < 0.5, "无选区贴图未按屏幕缩放折算逻辑尺寸")

    let staggeredScreens: [(frame: CGRect, visibleFrame: CGRect, backingScale: CGFloat)] = [
        (frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 850), backingScale: 2),
        (frame: CGRect(x: 1440, y: 0, width: 1920, height: 1440), visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1415), backingScale: 2),
    ]
    let spanningRegion = CGRect(x: 1240, y: 675, width: 400, height: 200)
    let staggeredBounds = PinnedImage.availableBounds(for: spanningRegion, screens: staggeredScreens, fallback: (available, 2))
    try assertRect(staggeredBounds.available, matches: CGRect(x: 0, y: 25, width: 3360, height: 850), "跨不同高度双屏未按纵向交集约束可见区")
    let spanningPinned = PinnedImage.contentRect(forImageSize: CGSize(width: 800, height: 400), region: spanningRegion, available: staggeredBounds.available, backingScale: staggeredBounds.backingScale, chromeSize: chrome)
    try require(spanningPinned.maxY + chrome.height <= 875.5, "跨不同高度双屏贴图标题栏超出较矮屏菜单栏")

    let equalCropped = PinnedImage.updatedContentRect(
        from: CGRect(x: 200, y: 300, width: 320, height: 200),
        previousImageSize: CGSize(width: 640, height: 400),
        newImageSize: CGSize(width: 320, height: 200),
        available: available,
        chromeSize: chrome
    )
    try assertRect(equalCropped, matches: CGRect(x: 280, y: 350, width: 160, height: 100), "等比裁剪未按原缩放比自然收缩并保持居中")

    let aspectCropped = PinnedImage.updatedContentRect(
        from: CGRect(x: 200, y: 300, width: 320, height: 200),
        previousImageSize: CGSize(width: 640, height: 400),
        newImageSize: CGSize(width: 200, height: 300),
        available: available,
        chromeSize: chrome
    )
    try assertRect(aspectCropped, matches: CGRect(x: 310, y: 325, width: 100, height: 150), "非等比裁剪未保持原缩放比或发生拉伸")

    let edgeClamped = PinnedImage.updatedContentRect(
        from: CGRect(x: 10, y: 740, width: 120, height: 100),
        previousImageSize: CGSize(width: 240, height: 200),
        newImageSize: CGSize(width: 240, height: 300),
        available: available,
        chromeSize: chrome
    )
    try require(edgeClamped.minX >= available.minX - 0.5 && edgeClamped.maxY + chrome.height <= available.maxY + 0.5, "裁剪更新后窗口未钳制在屏幕可见区内")
    try require(PinnedImage.minimumContentSize(for: CGSize(width: 80, height: 50)) == NSSize(width: 80, height: 50), "小尺寸贴图最小内容尺寸未随目标尺寸收缩")
}

@MainActor private func runPinnedImageActionsSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CaptureError.message(message) } }
    let ctx = CGContext(data: nil, width: 640, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 400))
    let image = ctx.makeImage()!
    let firstAnnotation = Annotation(tool: .rectangle, start: CGPoint(x: 40, y: 40), end: CGPoint(x: 240, y: 180), color: .red, lineWidth: 3)
    let initialState = EditState(image: image, annotations: [firstAnnotation])
    guard let rendered = render(initialState) else { throw CaptureError.message("贴图自测渲染失败") }
    let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    let region = CGRect(x: visible.minX + 120, y: visible.minY + 140, width: 320, height: 200)
    try PinnedImage.show(initialState, rendered: rendered, near: region)
    defer { PinnedImage.diagnosticWindows.forEach { $0.close() } }

    guard let controller = PinnedImage.diagnosticControllers.first, let pinned = controller.window else {
        throw CaptureError.message("贴图窗口未创建")
    }
    try require(pinned.titlebarAccessoryViewControllers.count == 1 && pinned.titlebarAccessoryViewControllers.first?.layoutAttribute == .trailing,
                "贴图标题栏右侧操作区未配置")
    try require(controller.isPinnedOnTop && pinned.level == .floating, "贴图默认未置顶")
    controller.diagnosticPinButton.performClick(nil)
    try require(!controller.isPinnedOnTop && pinned.level == .normal, "取消置顶未切换窗口层级")
    try require(pinned.collectionBehavior.contains(.canJoinAllSpaces), "取消置顶不应移除跨空间行为")

    let menuItems = controller.diagnosticContextMenu().items.filter { !$0.isSeparatorItem }
    let titles = menuItems.map(\.title)
    try require(titles == ["编辑", "置顶显示", "复制图片", "另存为 PNG…"], "贴图右键菜单项不完整")
    try require(menuItems.allSatisfy { $0.keyEquivalent.isEmpty }, "贴图右键菜单不应绑定快捷键")

    // 取消置顶状态下进入二次编辑并取消，恢复后层级仍应为 .normal
    controller.diagnosticEditButton.performClick(nil)
    try require(!pinned.isVisible, "进入二次编辑时原贴图未暂时隐藏")
    guard let cancelEditor = controller.diagnosticStandaloneEditor else { throw CaptureError.message("二次编辑未打开编辑器") }
    try require(cancelEditor.canvas.state.annotations.count == 1, "二次编辑未保留原有标注图层")
    let cancelButtons = cancelEditor.diagnosticToolbarViews.compactMap { $0 as? EditorIconButton }
    for button in cancelButtons {
        if let icon = button.image {
            try require(icon.size == NSSize(width: 24, height: 24) && icon.isTemplate, "二次编辑工具栏图标尺寸或模板属性不一致")
        }
    }
    guard let cancelButton = cancelButtons.first(where: { $0.toolTip == "取消编辑 Esc" }) else {
        throw CaptureError.message("二次编辑缺少取消按钮")
    }
    cancelButton.performClick(nil)
    try require(pinned.isVisible && controller.diagnosticEditState.annotations.count == 1, "取消二次编辑后未恢复原贴图")
    try require(!controller.isPinnedOnTop && pinned.level == .normal, "取消置顶状态下取消二次编辑后未保持普通层级")

    // 取消置顶状态下进入二次编辑并更新，恢复后层级仍应为 .normal
    controller.diagnosticEditButton.performClick(nil)
    guard let applyEditor = controller.diagnosticStandaloneEditor else { throw CaptureError.message("再次进入二次编辑失败") }
    let secondAnnotation = Annotation(tool: .arrow, start: CGPoint(x: 280, y: 80), end: CGPoint(x: 480, y: 240), color: .blue, lineWidth: 3)
    applyEditor.canvas.state.annotations.append(secondAnnotation)
    guard let applyButton = applyEditor.diagnosticToolbarViews.compactMap({ $0 as? EditorIconButton }).first(where: { $0.toolTip == "更新贴图 ↩" }) else {
        throw CaptureError.message("二次编辑缺少更新贴图按钮")
    }
    applyButton.performClick(nil)
    try require(PinnedImage.diagnosticWindows.count == 1 && PinnedImage.diagnosticWindows.first === pinned && pinned.isVisible,
                "应用二次编辑后未原地更新原贴图窗口")
    try require(controller.diagnosticEditState.annotations.count == 2, "应用二次编辑后未保存新增标注图层")
    try require(!controller.isPinnedOnTop && pinned.level == .normal, "取消置顶状态下更新贴图后未保持普通层级")

    // 重新置顶恢复浮动层级
    controller.diagnosticPinButton.performClick(nil)
    try require(controller.isPinnedOnTop && pinned.level == .floating, "重新置顶未恢复浮动层级")

    // 二次编辑中执行等比裁剪并更新贴图（640x400 -> 400x250，0.5x 缩放下应收缩为 200x125）
    let beforeEqualCrop = pinned.contentRect(forFrameRect: pinned.frame)
    controller.diagnosticEditButton.performClick(nil)
    guard let equalCropEditor = controller.diagnosticStandaloneEditor else { throw CaptureError.message("等比裁剪进入二次编辑失败") }
    equalCropEditor.canvas.apply(Annotation(tool: .crop, start: CGPoint(x: 120, y: 75), end: CGPoint(x: 520, y: 325)))
    guard let equalCropApply = equalCropEditor.diagnosticToolbarViews.compactMap({ $0 as? EditorIconButton }).first(where: { $0.toolTip == "更新贴图 ↩" }) else {
        throw CaptureError.message("等比裁剪缺少更新贴图按钮")
    }
    equalCropApply.performClick(nil)
    let afterEqualCrop = pinned.contentRect(forFrameRect: pinned.frame)
    try require(controller.diagnosticRenderedImage.width == 400 && controller.diagnosticRenderedImage.height == 250, "等比裁剪后图片像素尺寸异常")
    try require(abs(afterEqualCrop.width - 200) <= 1 && abs(afterEqualCrop.height - 125) <= 1, "等比裁剪后贴图窗口未按原缩放比自然收缩")
    try require(abs(afterEqualCrop.midX - beforeEqualCrop.midX) <= 1 && abs(afterEqualCrop.midY - beforeEqualCrop.midY) <= 1, "等比裁剪后贴图窗口未保持原中心对齐")

    // 二次编辑中执行非等比裁剪并更新贴图（400x250 -> 260x200，0.5x 缩放下应收缩为 130x100 且未拉伸失真）
    controller.diagnosticEditButton.performClick(nil)
    guard let aspectCropEditor = controller.diagnosticStandaloneEditor else { throw CaptureError.message("非等比裁剪进入二次编辑失败") }
    aspectCropEditor.canvas.apply(Annotation(tool: .crop, start: CGPoint(x: 40, y: 20), end: CGPoint(x: 300, y: 220)))
    guard let aspectCropApply = aspectCropEditor.diagnosticToolbarViews.compactMap({ $0 as? EditorIconButton }).first(where: { $0.toolTip == "更新贴图 ↩" }) else {
        throw CaptureError.message("非等比裁剪缺少更新贴图按钮")
    }
    aspectCropApply.performClick(nil)
    let afterAspectCrop = pinned.contentRect(forFrameRect: pinned.frame)
    try require(controller.diagnosticRenderedImage.width == 260 && controller.diagnosticRenderedImage.height == 200, "非等比裁剪后图片像素尺寸异常")
    try require(abs(afterAspectCrop.width - 130) <= 1 && abs(afterAspectCrop.height - 100) <= 1, "非等比裁剪后贴图窗口未按原缩放比适配")
    try require(abs(afterAspectCrop.width / afterAspectCrop.height - 260.0 / 200.0) < 0.02, "非等比裁剪后贴图窗口宽高比失真")

    // 裁剪至小于默认 contentMinSize 时应同步刷新最小内容尺寸，极窄窗口自动收起标题栏操作区
    controller.diagnosticEditButton.performClick(nil)
    guard let smallCropEditor = controller.diagnosticStandaloneEditor else { throw CaptureError.message("小尺寸裁剪进入二次编辑失败") }
    smallCropEditor.canvas.apply(Annotation(tool: .crop, start: CGPoint(x: 20, y: 20), end: CGPoint(x: 180, y: 120)))
    guard let smallCropApply = smallCropEditor.diagnosticToolbarViews.compactMap({ $0 as? EditorIconButton }).first(where: { $0.toolTip == "更新贴图 ↩" }) else {
        throw CaptureError.message("小尺寸裁剪缺少更新贴图按钮")
    }
    smallCropApply.performClick(nil)
    try require(pinned.contentMinSize.width <= 80.5 && pinned.contentMinSize.height <= 50.5, "小尺寸裁剪后未刷新贴图最小内容尺寸")
    if pinned.frame.width < 112 {
        try require(pinned.titlebarAccessoryViewControllers.isEmpty, "极窄贴图未收起标题栏操作区")
        let narrowMenuTitles = controller.diagnosticContextMenu().items.filter { !$0.isSeparatorItem }.map(\.title)
        try require(narrowMenuTitles == ["编辑", "置顶显示", "复制图片", "另存为 PNG…"], "极窄贴图收起标题栏操作区后右键菜单不完整")
    }

    // 复制并关闭贴图
    controller.editImage()
    guard let copyCloseEditor = controller.diagnosticStandaloneEditor else { throw CaptureError.message("复制并关闭进入二次编辑失败") }
    guard let copyCloseButton = copyCloseEditor.diagnosticToolbarViews.compactMap({ $0 as? EditorIconButton }).first(where: { $0.toolTip == "复制并关闭贴图" }) else {
        throw CaptureError.message("二次编辑缺少复制并关闭贴图按钮")
    }
    copyCloseButton.performClick(nil)
    try require(PinnedImage.diagnosticWindows.isEmpty, "复制并关闭贴图后未关闭原贴图")
    try require(NSPasteboard.general.data(forType: .png) != nil, "复制并关闭贴图未写入 PNG 剪贴板")

    // 验证通过 editHandler 托管编辑器时，外部关闭贴图会联动关闭编辑器并触发 dismissed
    let previousHandler = PinnedImage.editHandler
    defer { PinnedImage.editHandler = previousHandler }
    var dismissedCount = 0
    var hostedEditor: EditorController?
    PinnedImage.editHandler = { state, rect, session in
        let editor = EditorController(state: state, region: rect, pinnedSession: session)
        editor.dismissed = { dismissedCount += 1 }
        hostedEditor = editor
        editor.showWindow(nil)
        return editor
    }
    try PinnedImage.show(initialState, rendered: rendered, near: region)
    guard let hostedController = PinnedImage.diagnosticControllers.first, let hostedPinned = hostedController.window else {
        throw CaptureError.message("托管编辑自测贴图未创建")
    }
    hostedController.diagnosticEditButton.performClick(nil)
    try require(hostedEditor != nil && hostedController.diagnosticActiveEditor === hostedEditor, "editHandler 未关联活跃编辑器")
    hostedPinned.close()
    try require(dismissedCount == 1, "外部关闭贴图未触发托管编辑器的 dismissed 清理")
    try require(hostedEditor?.window?.isVisible != true, "外部关闭贴图未联动关闭托管编辑器")
}

@MainActor private func runEditorLayoutSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CaptureError.message(message) } }
    let ctx = CGContext(data: nil, width: 800, height: 360, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let canvas = EditorCanvas(image: ctx.makeImage()!)
    canvas.setFrameSize(NSSize(width: 400, height: 180)); canvas.zoom = 0.5
    for size: CGFloat in [28, 100, 300] {
        canvas.textFontSize = size
        let field = NSTextField(); field.stringValue = "文字 Test"
        canvas.configureTextInput(field, at: CGPoint(x: 790, y: 350))
        try require(canvas.bounds.contains(field.frame), "靠近选区边缘的文字输入框被裁掉")
        let font = field.font!
        try require(field.bounds.height >= ceil(font.ascender - font.descender + font.leading) + 8, "大字号输入框高度不足")
        try require(field.placeholderAttributedString != nil, "输入提示未使用独立的小字号")
    }
    let editor = EditorController(image: ctx.makeImage()!, region: CGRect(x: 100, y: 200, width: 400, height: 180))
    editor.showWindow(nil); defer { editor.close() }
    let views = editor.diagnosticToolbarViews
    let main = views.first { $0.identifier?.rawValue == "editor.main" }!
    let styles = views.first { $0.identifier?.rawValue == "editor.styles" }!
    for tool in [EditTool.text, .rectangle, .arrow, .ellipse, .text] {
        editor.chooseTool(tool)
        styles.window?.contentView?.layoutSubtreeIfNeeded()
        let a = main.convert(main.bounds, to: nil), b = styles.convert(styles.bounds, to: nil)
        try require(abs(a.minX - b.minX) <= 1 && abs(a.maxX - b.maxX) <= 1, "二级菜单没有稳定占满主工具栏宽度")
        let left = views.first { $0.identifier?.rawValue == "editor.styles.left" }!
        let right = views.first { $0.identifier?.rawValue == "editor.styles.right" }!
        let l = left.convert(left.bounds, to: nil), r = right.convert(right.bounds, to: nil)
        try require(abs(l.minX-a.minX) <= 1 && abs(r.maxX-a.maxX) <= 1, "切换工具后左右分组发生漂移")
        try require((styles as! NSStackView).distribution == .fill, "二级菜单仍使用分散布局")
    }
}

@MainActor private func runNewTextDefaultsSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CaptureError.message(message) } }
    let ctx = CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let canvas = EditorCanvas(image: ctx.makeImage()!); canvas.setFrameSize(NSSize(width: 800, height: 400))
    let a = Annotation(tool: .text, start: CGPoint(x: 200, y: 160), end: .zero, text: "Test")
    canvas.state.annotations = [a]; canvas.selectText(at: CGPoint(x: 202, y: 162))
    let handle = a.textHandlePoints(zoom: 1)[3]
    let center = a.textPoint(CGPoint(x: a.textSize.width/2, y: a.textSize.height/2))
    try require(canvas.beginTextTransform(at: handle), "未命中放大手柄")
    canvas.updateTextTransform(at: CGPoint(x: center.x+3*(handle.x-center.x), y: center.y+3*(handle.y-center.y)))
    canvas.endTextTransform()
    try require(canvas.textFontSize > 80, "现有文字未放大")
    canvas.selectText(at: CGPoint(x: 10, y: 10))
    try require(canvas.selectedText == nil && canvas.textFontSize == 28 && canvas.textRotation == 0, "新文字继承了对象拖动后的样式")
    let field = NSTextField()
    canvas.configureTextInput(field, at: CGPoint(x: 600, y: 300))
    try require(field.frame.height <= 32 && field.font!.pointSize <= 13, "空输入框与提示大小不匹配")
    canvas.textFontSize = 200
    canvas.configureTextInput(field, at: CGPoint(x: 600, y: 300))
    try require(field.frame.height <= 32, "空输入框随大字号膨胀")
    field.stringValue = "Text"
    canvas.configureTextInput(field, at: CGPoint(x: 600, y: 300))
    try require(field.frame.height > 100, "输入内容后未适配大字号")
    field.stringValue = ""; canvas.configureTextInput(field, at: CGPoint(x: 600, y: 300))
    try require(field.frame.height <= 32, "清空输入后未收回提示尺寸")
}

@MainActor private func runLongImageBudgetSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CaptureError.message(message) } }
    let small = LongCaptureLimits(physicalMemory: 4*1024*1024*1024)
    let large = LongCaptureLimits(physicalMemory: 16*1024*1024*1024)
    try require(large.pixels > small.pixels && large.retainedBytes > small.retainedBytes, "长图预算未按内存适配")
    try require(!large.accepts(width: Int.max, height: 100), "长图像素乘法溢出未拒绝")
    let width = 64, height = 36_000
    try require(small.accepts(width: width, height: height), "窄长图仍被固定高度截断")
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(NSColor.red.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = ctx.makeImage()!
    let piece = StitchPiece(image: image, addedRows: height, frame: image.grayFrame())
    guard let result = compose([piece]) else { throw CaptureError.message("超过三万像素的长图无法合成") }
    let png = try result.png()
    guard let source = CGImageSourceCreateWithData(png as CFData, nil), let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CaptureError.message("超长 PNG 编码或解码失败") }
    try require(decoded.height == height && decoded.width == width, "超长 PNG 被截断或缩小")
}

@MainActor private func runGIFToolbarEntrySelfTest() throws {
    let ctx = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let screen = NSScreen.main!.visibleFrame
    let rect = CGRect(x: screen.minX+50, y: screen.minY+50, width: 200, height: 120)
    let editor = EditorController(image: ctx.makeImage()!, region: rect, allowScroll: true)
    defer { editor.close() }
    editor.showWindow(nil)
    var passedRegion: CGRect?
    editor.requestGIF = { passedRegion = $0 }
    guard let button = editor.diagnosticToolbarViews.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == "录制 GIF（使用当前选区，不包含标注）" }) else { throw CaptureError.message("截图工具栏缺少 GIF 入口") }
    let expected = editor.captureRegion
    button.performClick(nil)
    guard passedRegion == expected, passedRegion != nil, !editor.diagnosticGeometry.toolbarVisible else { throw CaptureError.message("GIF 未复用选区或未关闭截图浮层") }
}

/// 使用合成图片验证实际 Vision 识别，以及打码区域不会把原文交给翻译。
@MainActor private func runCaptureTextRecognitionSelfTest() throws {
    let image = NSImage(size: NSSize(width: 640, height: 180), flipped: true) { bounds in
        NSColor.white.setFill()
        bounds.fill()
        ("Screenshot test" as NSString).draw(at: CGPoint(x: 40, y: 40), withAttributes: [
            .font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black
        ])
        return true
    }
    guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
          try CaptureTextRecognition.recognize(pixels).contains("Screenshot test") else {
        throw CaptureError.message("截图文字识别未读出合成文字")
    }
    let canvas = EditorCanvas(image: pixels)
    canvas.apply(Annotation(tool: .redact, start: .zero, end: CGPoint(x: pixels.width, y: pixels.height)))
    guard let redacted = render(canvas.state), try CaptureTextRecognition.recognize(redacted).isEmpty else {
        throw CaptureError.message("截图文字识别读出了被遮挡内容")
    }
    guard let warmupImage = CaptureTextRecognition.makeWarmupImage(),
          try CaptureTextRecognition.recognize(warmupImage).contains("Aa") else {
        throw CaptureError.message("OCR 预热图未覆盖文字识别阶段")
    }
    let suite = "com.kirktools.screenshot.ocr-warmup-test.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suite) else {
        throw CaptureError.message("无法创建 OCR 预热测试偏好存储")
    }
    defer { defaults.removePersistentDomain(forName: suite) }
    guard CaptureTextRecognition.needsWarmup(defaults: defaults, signature: "0.4.2(18)|macOS 27.2"),
          !CaptureTextRecognition.currentWarmupSignature.isEmpty else {
        throw CaptureError.message("OCR 预热初始状态判断异常")
    }
    CaptureTextRecognition.markWarmed(defaults: defaults, signature: "0.4.2(18)|macOS 27.2")
    guard !CaptureTextRecognition.needsWarmup(defaults: defaults, signature: "0.4.2(18)|macOS 27.2"),
          CaptureTextRecognition.needsWarmup(defaults: defaults, signature: "0.4.3(19)|macOS 27.2") else {
        throw CaptureError.message("OCR 预热版本签名失效逻辑异常")
    }
}

/// 建立真实宿主窗口，检查加载中的短内容无法改变浮窗尺寸。
@MainActor private func runCaptureTextPanelLayoutSelfTest() async throws {
    let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let model = CaptureTextModel()
    let panel = CaptureTextPanel(contentRect: CGRect(x: 80, y: 120, width: 650, height: 340),
                                 image: context.makeImage()!, model: model)
    panel.isReleasedWhenClosed = false
    panel.orderFrontRegardless()
    defer { panel.close() }
    func checkSize() throws {
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentRect(forFrameRect: panel.frame).size
        guard size.width >= 649, size.height >= 339, panel.contentMinSize.width >= 480 else {
            throw CaptureError.message("截图文字面板尺寸异常：内容 \(size)，最小尺寸 \(panel.contentMinSize)")
        }
    }
    try checkSize()
    try await Task.sleep(for: .milliseconds(120))
    try checkSize()
    model.source = nil
    model.recognitionFailed = false
    model.recognitionSlow = true
    try await Task.sleep(for: .milliseconds(50))
    try checkSize()
    model.recognitionSlow = false
    model.source = "Original text"
    model.status = localized("capture_text.language_download")
    try await Task.sleep(for: .milliseconds(50))
    try checkSize()
    print("截图文字面板：识别等待及原文显示时均保留窗口尺寸")
}

@MainActor private func runCaptureAISettingsSuspensionSelfTest() throws {
    let image = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    let region = CGRect(x: 100, y: 150, width: 320, height: 200)
    let frozen = FrozenCapture(tiles: [FrozenCaptureTile(region: region, image: image)])
    let editor = EditorController(image: image, region: region, frozenCapture: frozen)
    editor.showWindow(nil)
    defer { editor.close() }
    editor.canvas.apply(Annotation(tool: .rectangle, start: CGPoint(x: 5, y: 5), end: CGPoint(x: 20, y: 20)))

    let row = editor.diagnosticToolbarViews.first { $0.identifier?.rawValue == "editor.main" } as? NSStackView
    guard let ai = row?.arrangedSubviews.first as? NSButton, ai.title == localized("capture_image.actions"), ai.toolTip == nil,
          editor.contentActionMenu.items.map(\.title) == [localized("capture_text.extract"), localized("capture_image.title")],
          editor.diagnosticSizeBadge.isVisible, editor.diagnosticSizeBadge.ignoresMouseEvents,
          editor.diagnosticSizeBadge.frame.width > 20,
          let label = editor.diagnosticSizeBadge.contentView?.subviews.first as? NSTextField,
          label.stringValue == "320 × 200"
    else { throw CaptureError.message("截图工具栏 AI 入口或选区尺寸异常") }

    func chooseAIAction(_ index: Int) throws {
        ai.performClick(nil)
        guard let menu = editor.toolbarMenu.window, menu.isVisible,
              let toolbar = ai.window, menu.level.rawValue > toolbar.level.rawValue,
              menu.level.rawValue > editor.window!.level.rawValue,
              abs(menu.frame.minX - toolbar.frame.minX) < 1,
              abs(min(abs(menu.frame.minY - toolbar.frame.maxY), abs(toolbar.frame.minY - menu.frame.maxY)) - 4) < 1,
              !menu.frame.intersects(toolbar.frame),
              let list = menu.contentView?.subviews.first as? NSStackView,
              let items = list.arrangedSubviews.first as? NSStackView,
              let button = items.arrangedSubviews[index] as? NSButton,
              menu.frame.width > 40, button.frame.width > 40
        else { throw CaptureError.message("AI 二级菜单没有独立显示在截图工具栏之上") }
        button.performClick(nil)
        guard !menu.isVisible else { throw CaptureError.message("选择 AI 操作后没有收起二级菜单") }
    }

    func openTextPanel() throws -> CaptureTextPanel {
        try chooseAIAction(0)
        guard let panel = NSApp.windows.compactMap({ $0 as? CaptureTextPanel }).first(where: \.isVisible)
        else { throw CaptureError.message("未能打开截图文字面板") }
        return panel
    }

    let panel = try openTextPanel()
    let backdropCount = editor.diagnosticGeometry.backdrops
    guard backdropCount > 0 else { throw CaptureError.message("未建立用于复现的冻结遮罩") }
    panel.model.source = "Synthetic source"
    panel.model.translated = "合成译文"
    panel.model.setConfiguringAI(true)
    editor.showWindow(nil)
    guard editor.window?.isVisible == false, !editor.diagnosticGeometry.toolbarVisible, !editor.diagnosticSizeBadge.isVisible,
          editor.diagnosticGeometry.backdrops == 0, panel.isVisible, panel.level == .normal
    else { throw CaptureError.message("配置 AI 时截图冻结层仍会遮挡浏览器") }
    panel.model.setConfiguringAI(false)
    guard editor.window?.isVisible == true, editor.diagnosticGeometry.toolbarVisible, editor.diagnosticSizeBadge.isVisible,
          editor.diagnosticGeometry.backdrops == backdropCount, panel.level.rawValue > NSWindow.Level.screenSaver.rawValue,
          editor.captureRegion == region, editor.diagnosticFrozenCaptureRetained,
          editor.canvas.state.annotations.count == 1, panel.model.translated == "合成译文"
    else { throw CaptureError.message("从 AI 设置返回后没有恢复原选区、标注和译文") }

    panel.model.setConfiguringAI(true)
    panel.close()
    guard editor.window?.isVisible == true, editor.diagnosticGeometry.backdrops == backdropCount
    else { throw CaptureError.message("关闭 AI 设置窗口后未恢复截图") }

    let secondPanel = try openTextPanel()
    secondPanel.model.setConfiguringAI(true)
    editor.close()
    guard !secondPanel.isVisible, editor.window?.isVisible == false, editor.diagnosticGeometry.backdrops == 0
    else { throw CaptureError.message("关闭整个截图时重新展示了冻结层") }
    editor.showWindow(nil)
    try chooseAIAction(1)
    guard let analysis = NSApp.windows.compactMap({ $0 as? CaptureTextPanel }).first(where: \.isVisible),
          analysis.title == localized("capture_image.title"), analysis.model.source == nil
    else { throw CaptureError.message("截图工具未能打开免 OCR 的 AI 识图面板") }
    analysis.model.setConfiguringAI(true)
    guard editor.diagnosticGeometry.backdrops == 0, analysis.isVisible, analysis.level == .normal
    else { throw CaptureError.message("AI 识图设置未释放截图冻结层") }
    analysis.close()
    print("AI 翻译设置：冻结层暂停、浏览器窗口层级、返回及关闭恢复通过")
}

@MainActor private func runEditorSaveSuspensionSelfTest() throws {
    let image = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    let region = CGRect(x: 100, y: 150, width: 320, height: 200)
    let frozen = FrozenCapture(tiles: [FrozenCaptureTile(region: region, image: image)])
    let editor = EditorController(image: image, region: region, frozenCapture: frozen)
    editor.showWindow(nil)
    defer { editor.close() }
    editor.canvas.apply(Annotation(tool: .rectangle, start: CGPoint(x: 10, y: 10), end: CGPoint(x: 60, y: 60)))

    let backdropCount = editor.diagnosticGeometry.backdrops
    guard backdropCount > 0 else { throw CaptureError.message("未建立用于验证保存弹窗的冻结遮罩") }
    guard let saveButton = editor.diagnosticToolbarViews.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == "保存 PNG ⌘S" }) else {
        throw CaptureError.message("工具栏缺少保存 PNG 按钮")
    }

    let isOverlaySuspended: @MainActor () -> Bool = { [weak editor] in
        guard let editor else { return false }
        return editor.window?.isVisible == false
            && !editor.diagnosticGeometry.toolbarVisible
            && !editor.diagnosticSizeBadge.isVisible
            && editor.diagnosticGeometry.backdrops == 0
    }

    var observedSuspended = false
    var observedAllowedTypes: [UTType] = []
    editor.chooseSaveURL = { [weak editor] panel in
        observedAllowedTypes = panel.allowedContentTypes
        editor?.showWindow(nil)
        observedSuspended = isOverlaySuspended()
        return nil
    }
    saveButton.performClick(nil)
    guard observedSuspended, observedAllowedTypes == [.png] else {
        throw CaptureError.message("打开保存面板时未先隐藏截图覆盖层，导致系统保存弹窗被遮挡")
    }
    guard editor.window?.isVisible == true, editor.diagnosticGeometry.toolbarVisible, editor.diagnosticSizeBadge.isVisible,
          editor.diagnosticGeometry.backdrops == backdropCount, editor.captureRegion == region,
          editor.canvas.state.annotations.count == 1
    else { throw CaptureError.message("取消保存后未恢复原选区和标注") }

    let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("screenshot-save-selftest-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: outputURL) }
    observedSuspended = false
    editor.chooseSaveURL = { _ in
        observedSuspended = isOverlaySuspended()
        return outputURL
    }
    editor.canvas.saveDocument(nil)
    guard observedSuspended else {
        throw CaptureError.message("通过 ⌘S 保存时未先隐藏截图覆盖层")
    }
    guard let data = try? Data(contentsOf: outputURL),
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
          decoded.width == 320, decoded.height == 200
    else { throw CaptureError.message("通过保存入口导出的 PNG 无效或尺寸不符") }
    guard editor.window?.isVisible == true, editor.diagnosticGeometry.toolbarVisible,
          editor.diagnosticGeometry.backdrops == backdropCount
    else { throw CaptureError.message("保存完成后未恢复截图编辑界面") }
    print("截图保存：保存面板期间暂停覆盖层、取消与导出 PNG 恢复通过")
}

func runDiagnosticsSelfTest() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let log = try DiagnosticLog(configuration: .init(app: "ScreenshotTest", channel: .dev, role: "host",
                                                       version: "0", build: "0"), enabled: true, baseDirectory: root)
    let timing = CaptureTiming(source: "translation.ocr", log: log)
    timing.mark("scan.begin")
    timing.httpStatus(429)
    timing.finish("failed", error: "usage_limit")
    timing.finish("duplicate")
    log.setEnabled(false)
    CaptureTiming(source: "translation.ocr", log: log).finish("disabled")
    let url = root.appendingPathComponent("fixture.json")
    let count = try await log.export(to: url, matching: .init(module: "translation.ocr", levels: [.error]))
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .millisecondsSince1970
    let report = try decoder.decode([DiagnosticRecord].self, from: Data(contentsOf: url))
    guard count == 1, report.first?.operationID == timing.operationID, report.first?.errorCode == "usage_limit",
          report.first?.elapsedMS != nil else { throw CaptureError.message("共享日志未保留筛选范围或操作关联") }
    _ = try await log.export(to: url)
    let all = try decoder.decode([DiagnosticRecord].self, from: Data(contentsOf: url))
    guard all.map(\.event) == ["started", "scan.begin", "http.429", "failed"] else {
        throw CaptureError.message("诊断关停或操作结束后仍写入了事件")
    }
    let release = CaptureTiming.Level.resolve(saved: nil, legacyEnabled: nil, isDevelopment: false)
    let dev = CaptureTiming.Level.resolve(saved: nil, legacyEnabled: nil, isDevelopment: true)
    guard release == .warning, dev == .debug,
          CaptureTiming.Level.resolve(saved: nil, legacyEnabled: false, isDevelopment: true) == .off,
          CaptureTiming.Level.resolve(saved: "error", legacyEnabled: true, isDevelopment: true) == .error,
          CaptureTiming.Level.resolve(saved: nil, legacyEnabled: true, isDevelopment: false) == .debug
    else { throw CaptureError.message("诊断默认等级或旧偏好迁移异常") }
    log.setEnabled(true)
    let warning = CaptureTiming(source: "action.normal", log: log, minimumLevel: { release })
    warning.mark("capture.enter")
    warning.finish("permission_required", error: "permission_required", level: .warning)
    let silent = CaptureTiming(source: "action.normal", log: log, minimumLevel: { release })
    silent.finish("success")
    _ = try await log.export(to: url, matching: .init(module: "action.normal"))
    let filtered = try decoder.decode([DiagnosticRecord].self, from: Data(contentsOf: url))
    guard filtered.count == 1, filtered.first?.level == .warning, filtered.first?.operationID == warning.operationID
    else { throw CaptureError.message("正式版默认等级记录了常规操作") }

    try await log.clear()
    let remaining = try await log.export(to: url)
    guard remaining == 0 else { throw CaptureError.message("清理后仍然可以导出诊断记录") }
    print("共享诊断：等级、旧偏好、阶段记录、过滤导出及清除通过")
}

@MainActor private func runSharedTranslationViewSelfTest() throws {
    let source = "The first example is short. The second example has more words."
    let target = "第一个例子很短。第二个例子有更多词。"
    let pairs = TranslationSentencePairs(original: source, translation: target)
    guard pairs.canHighlight, pairs.original.count == 2, pairs.translation.count == 2,
          TranslationSentencePairs(original: source, translation: "合并成一句。").isApproximate else {
        throw CaptureError.message("翻译句子配对未正确处理中英文边界或合并译句")
    }

    let wrapped = TranslationSentencePairs(original: "Here is a short\nexample. Here is another example.", translation: target)
    guard wrapped.canHighlight, !wrapped.isApproximate, wrapped.originalSentenceCount == 2 else {
        throw CaptureError.message("OCR 硬换行导致错误分句")
    }
    let many = "One sentence. Two sentences. Three sentences. Four sentences. Five sentences. Six sentences. Seven sentences. Eight sentences. Nine sentences. Ten sentences."
    let fewer = "第一段。第二段。第三段。第四段。第五段。第六段。"
    for (left, right) in [(many, fewer), (fewer, many)] {
        let grouped = TranslationSentencePairs(original: left, translation: right)
        guard grouped.isApproximate, grouped.canHighlight, grouped.original.count == 6,
              NSMaxRange(grouped.original.last!) == left.utf16.count,
              NSMaxRange(grouped.translation.last!) == right.utf16.count else {
            throw CaptureError.message("十句与六句的翻译段落未建立完整高亮")
        }
    }

    let segmented = SegmentedTranslation(source: source, target: "zh-Hans")
    let explicit = segmented.render("第一句没有句号[[SEG]]第二句也没有")
    guard segmented.marker == "[[SEG]]",
          explicit.text == "第一句没有句号第二句也没有",
          explicit.pairs?.translation.count == 2,
          segmented.render("译文[[SE", streaming: true).text == "译文",
          segmented.render("只返回一段").pairs == nil else {
        throw CaptureError.message("翻译联动未正确处理模型分段或流式标记")
    }

    let hosting = NSHostingController(rootView: TranslationTextColumns(
        original: source, translation: target, originalTitle: "Original", translationTitle: "Translation",
        copyTitle: "Copy", pairs: pairs
    ))
    let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: 300, height: 260),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = hosting
    defer { window.close() }
    hosting.view.layoutSubtreeIfNeeded()
    func textViews(in view: NSView) -> [NSTextView] {
        if let text = view as? NSTextView { return [text] }
        return view.subviews.flatMap(textViews)
    }
    let texts = textViews(in: hosting.view)
    guard texts.contains(where: { $0.string == source && !$0.isEditable }),
          texts.contains(where: { $0.string == target && !$0.isEditable }) else {
        throw CaptureError.message("共享翻译组件未显示原文和译文")
    }
    print("共享翻译组件：原文、译文、分句和流式段落标记通过")
}

/// 模拟配置的云端端点，验证请求通路和额度错误，不访问真实服务。
private func runCloudTranslationSelfTest() async throws {
    let config = try CloudTranslation(baseURL: "https://example.invalid/v1/", model: "fixture-model")
    guard config.endpoint.absoluteString == "https://example.invalid/v1/chat/completions",
          (try? CloudTranslation(baseURL: "http://example.invalid/v1", model: "fixture-model")) == nil else {
        throw CaptureError.message("云端翻译 API 地址校验异常")
    }
    let settings = URLSessionConfiguration.ephemeral
    settings.protocolClasses = [UpdateHTTPStub.self]
    let session = URLSession(configuration: settings)
    defer {
        session.invalidateAndCancel()
        UpdateHTTPStub.set([:])
    }
    let endpoint = config.endpoint.absoluteString
    let expected = "保留配置字段 key 和快捷键 Ctrl+S。"
    let reply = try JSONSerialization.data(withJSONObject: ["choices": [["message": ["role": "assistant", "content": expected]]]])
    UpdateHTTPStub.set([endpoint: (200, reply)])
    let input = "Keep the key field and Ctrl+S shortcut."
    let result = try await config.translate(input, target: "zh-Hans", apiKey: "fixture", session: session)
    guard result == expected else { throw CaptureError.message("云端翻译未解析有效译文") }
    UpdateHTTPStub.set([endpoint: (429, Data())])
    do {
        _ = try await config.translate(input, target: "zh-Hans", apiKey: "fixture", session: session)
        throw CaptureError.message("云端翻译未报告额度错误")
    } catch CloudTranslation.Failure.denied(429) {}
    print("云端翻译：HTTPS 配置、模拟响应及额度错误通过")
}
