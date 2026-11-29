import AppKit

/// 合成窗口元数据与手势，不读取真实窗口列表、不发送系统输入。
@MainActor func runSelectionSelfTest() throws {
    func require(_ value: Bool, _ message: String) throws {
        if !value { throw CaptureError.message("窗口预选：" + message) }
    }
    let front = CGRect(x: 100, y: 100, width: 400, height: 300)
    let back = CGRect(x: 0, y: 0, width: 800, height: 600)
    var state = RegionSelectionState(candidates: [front, back])
    state.hover(at: CGPoint(x: 200, y: 200))
    try require(state.selection == front, "重叠位置没有选择最前面的窗口")
    state.hover(at: CGPoint(x: 20, y: 20))
    try require(state.selection == back, "移动鼠标没有更新预选")
    state.mouseDown(at: CGPoint(x: 200, y: 200))
    try require(state.mouseUp(at: CGPoint(x: 201, y: 201)) == front, "单击的轻微抖动误触发拖选")
    state.mouseDown(at: CGPoint(x: 300, y: 280))
    state.drag(to: CGPoint(x: 130, y: 120))
    state.hover(at: CGPoint(x: 20, y: 20))
    try require(state.selection == CGRect(x: 130, y: 120, width: 170, height: 160), "手动反向拖选被悬停候选覆盖")
    try require(state.mouseUp(at: CGPoint(x: 130, y: 120)) == state.selection, "手动框选没有提交当前区域")
    state.mouseDown(at: CGPoint(x: 200, y: 200))
    state.drag(to: CGPoint(x: 210, y: 210))
    try require(state.mouseUp(at: CGPoint(x: 210, y: 210)) == nil, "过小拖选错误回退为整窗截图")
    state.mouseDown(at: CGPoint(x: 200, y: 200))
    state.drag(to: CGPoint(x: 300, y: 300))
    try require(state.mouseUp(at: CGPoint(x: 201, y: 201)) == nil, "拖选缩回起点后错误确认整窗")
    var empty = RegionSelectionState(candidates: [])
    empty.mouseDown(at: .zero)
    try require(empty.mouseUp(at: .zero) == nil, "无窗口处的单击产生无效截图")
    empty.mouseDown(at: CGPoint(x: -150, y: -100))
    try require(empty.mouseUp(at: CGPoint(x: 50, y: 100)) == CGRect(x: -150, y: -100, width: 200, height: 200), "没有候选窗口时不能手动跨屏框选")

    func entry(_ rect: CGRect, pid: Int = 5, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
         kCGWindowBounds as String: ["X": rect.minX, "Y": rect.minY, "Width": rect.width, "Height": rect.height]]
    }
    let desktop = CGRect(x: -1000, y: -500, width: 2000, height: 1500)
    let data = [entry(CGRect(x: 20, y: 30, width: 200, height: 100), pid: 99),
                entry(CGRect(x: 20, y: 30, width: 200, height: 100), layer: 3),
                entry(CGRect(x: 20, y: 30, width: 200, height: 100), alpha: 0),
                entry(CGRect(x: -300, y: 250, width: 200, height: 400)),
                entry(CGRect(x: 900, y: 100, width: 200, height: 100)),
                entry(CGRect(x: 0, y: 0, width: 20, height: 20)),
                entry(CGRect(x: 5000, y: 0, width: 100, height: 100)),
                [kCGWindowOwnerPID as String: 5]]
    let regions = WindowPreselection.regions(from: data, excludingPID: 99, screenTop: 800, desktop: desktop)
    try require(regions == [CGRect(x: 20, y: 670, width: 200, height: 100), CGRect(x: -300, y: 150, width: 200, height: 400), CGRect(x: 900, y: 600, width: 100, height: 100)],
                "窗口过滤、负坐标转换、屏幕边缘裁切或前后顺序不正确：\(regions)")
    try require(WindowPreselection.regions(from: [], excludingPID: 99, screenTop: 800, desktop: desktop).isEmpty, "空窗口列表不能降级")
    var ownUpdate = data[0]
    ownUpdate[kCGWindowNumber as String] = 42
    let ownWindows = WindowPreselection.regions(from: [ownUpdate, data[0]], excludingPID: 99,
                                                screenTop: 800, desktop: desktop, including: [42])
    try require(ownWindows == [CGRect(x: 20, y: 670, width: 200, height: 100)],
                "显式保留更新窗口时，仍须排除其他自身窗口")
    // 菜单栏可低于 32 点，但普通窗口与手动拖选仍保留原最小尺寸。
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let spotlightBounds = CGRect(x: 180, y: 150, width: 680, height: 500)
    let spotlightLayer = Int(CGWindowLevelForKey(.floatingWindow))
    let spotlightCandidates = WindowPreselection.regions(
        from: [entry(primary, pid: 12, layer: spotlightLayer),
               entry(spotlightBounds, pid: 12, layer: spotlightLayer),
               entry(primary)], excludingPID: 99, screenTop: 900, desktop: primary)
    try require(spotlightCandidates == [CGRect(x: 180, y: 250, width: 680, height: 500), primary],
                "聚焦浮层未获得预选，或整屏接收层被错误选中")
    let workArea = CGRect(x: 0, y: 0, width: 1440, height: 870)
    let campoLayer = 23
    let campoPanel = CGRect(x: 400, y: 162, width: 640, height: 467)
    let campo = WindowPreselection.regions(from: [
        entry(CGRect(x: 0, y: 30, width: 1440, height: 870), pid: 14, layer: campoLayer),
        entry(campoPanel, pid: 14, layer: campoLayer),
        entry(primary)
    ], excludingPID: 99, screenTop: 900, desktop: primary, workAreas: [workArea])
    var campoState = RegionSelectionState(candidates: campo)
    let panelCenter = CGPoint(x: 720, y: 505)
    campoState.mouseDown(at: panelCenter)
    try require(campoState.mouseUp(at: panelCenter) == CGRect(x: 400, y: 271, width: 640, height: 467),
                "Campo 搜索面板被工作区接收层遮挡，或未能单击确认")
    let dialog = CGRect(x: 463, y: 123, width: 410, height: 385)
    let modal = WindowPreselection.regions(from: [
        entry(CGRect(x: 0, y: 0, width: 1440, height: 96), pid: 16, layer: 14),
        entry(dialog, pid: 15, layer: Int(CGWindowLevelForKey(.modalPanelWindow))),
        entry(primary)
    ], excludingPID: 99, screenTop: 900, desktop: primary, workAreas: [workArea])
    try require(modal.count == 2, "系统屏幕边缘条带被误认为浮窗")
    var modalState = RegionSelectionState(candidates: modal)
    let modalCenter = CGPoint(x: dialog.midX, y: 900 - dialog.midY)
    modalState.mouseDown(at: modalCenter)
    try require(modalState.mouseUp(at: modalCenter) == CGRect(x: 463, y: 392, width: 410, height: 385),
                "系统模态弹窗未优先于下方窗口被单击选中")
    let bar = CGRect(x: 0, y: 870, width: 1440, height: 30)
    let menuInfo = [entry(CGRect(x: 0, y: 0, width: 1440, height: 30), layer: Int(CGWindowLevelForKey(.mainMenuWindow)))]
    let menuRegions = WindowPreselection.regions(from: menuInfo, excludingPID: 99, screenTop: 900, desktop: primary)
    try require(menuRegions == [bar], "顶部菜单栏被普通窗口层级/最小高度过滤")
    var menuState = RegionSelectionState(candidates: menuRegions)
    menuState.mouseDown(at: CGPoint(x: 1400, y: 885))
    try require(menuState.mouseUp(at: CGPoint(x: 1400, y: 885)) == bar, "薄菜单栏无法单击确认")
    for height: CGFloat in [22, 24, 30, 37] {
        let info = [entry(CGRect(x: 1000, y: 0, width: 200, height: height), layer: Int(CGWindowLevelForKey(.statusWindow))),
                    entry(CGRect(x: 0, y: 0, width: 1440, height: height), layer: Int(CGWindowLevelForKey(.mainMenuWindow))),
                    entry(CGRect(x: 0, y: 0, width: 1440, height: 900))]
        let bars = WindowPreselection.regions(from: info, excludingPID: 99, screenTop: 900, desktop: primary)
        let expected = CGRect(x: 0, y: 900 - height, width: 1440, height: height)
        try require(bars == [expected, primary], "菜单栏片段没有合并为整条，或没有优先于整屏窗口")
        var state = RegionSelectionState(candidates: bars)
        state.hover(at: CGPoint(x: 1400, y: 899))
        try require(state.canConfirmSelection && state.selection == expected, "薄菜单栏无法回车确认")
        state.mouseDown(at: CGPoint(x: 100, y: 850)); state.drag(to: CGPoint(x: 300, y: 872))
        try require(state.mouseUp(at: CGPoint(x: 300, y: 872)) == nil, "手动拖选也被放宽为不足 32 点")
        state.hover(at: CGPoint(x: 1400, y: 899))
        try require(state.canConfirmSelection && state.selection == expected, "无效拖选后无法重新预选菜单栏")
    }
    let left = CGRect(x: -1200, y: -200, width: 1200, height: 800)
    let above = CGRect(x: 0, y: 900, width: 1000, height: 700)
    let multiDesktop = primary.union(left).union(above)
    let multi = [entry(CGRect(x: -1200, y: 300, width: 1200, height: 24), layer: Int(CGWindowLevelForKey(.mainMenuWindow))),
                 entry(CGRect(x: 0, y: -700, width: 1000, height: 37), layer: Int(CGWindowLevelForKey(.mainMenuWindow)))]
    let multiBars = WindowPreselection.regions(from: multi, excludingPID: 99, screenTop: 900, desktop: multiDesktop, screens: [primary, left, above])
    try require(multiBars == [CGRect(x: -1200, y: 576, width: 1200, height: 24), CGRect(x: 0, y: 1563, width: 1000, height: 37)], "负坐标/上方显示器的菜单栏坐标转换错误")
    let appPopup = CGRect(x: 657, y: -44, width: 507, height: 1013)
    let popupLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
    let appPopupCandidates = WindowPreselection.regions(from: [
        entry(appPopup, pid: 19, layer: popupLayer),
        entry(primary, pid: 19, layer: popupLayer),
        entry(primary)
    ], excludingPID: 99, screenTop: 900, desktop: primary, workAreas: [workArea])
    var appPopupState = RegionSelectionState(candidates: appPopupCandidates)
    let appPopupPoint = CGPoint(x: appPopup.midX, y: 900 - appPopup.midY)
    appPopupState.mouseDown(at: appPopupPoint)
    try require(appPopupCandidates.count == 2
                && appPopupState.mouseUp(at: appPopupPoint) == CGRect(x: 657, y: 0, width: 507, height: 900),
                "弹出菜单层的应用面板未被单击选中，或误纳入整屏遮罩")
    let rejected = [entry(CGRect(x: 0, y: -24, width: 1440, height: 24), layer: Int(CGWindowLevelForKey(.mainMenuWindow))),
                    entry(CGRect(x: 0, y: 30, width: 1440, height: 24), layer: Int(CGWindowLevelForKey(.mainMenuWindow))),
                    entry(CGRect(x: 1057, y: -208, width: 383, height: 1316), layer: Int(CGWindowLevelForKey(.statusWindow))),
                    entry(CGRect(x: 0, y: 0, width: 1440, height: 24), pid: 99, layer: Int(CGWindowLevelForKey(.mainMenuWindow))),
                    entry(CGRect(x: 0, y: 0, width: 1440, height: 24), layer: Int(CGWindowLevelForKey(.mainMenuWindow)), alpha: 0),
                    entry(CGRect(x: 0, y: 0, width: 1440, height: 24)),
                    entry(CGRect(x: 0, y: 0, width: 200, height: 200), layer: Int(CGWindowLevelForKey(.screenSaverWindow)))]
    try require(WindowPreselection.regions(from: rejected, excludingPID: 99, screenTop: 900, desktop: primary).isEmpty,
                "隐藏菜单栏、非顶部窗口、屏幕边缘条带、自身窗口、透明条带、小普通窗口或高层遮罩被误选")
    let thinSelector = RegionSelector()
    let actualScreen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
    let thinBar = CGRect(x: actualScreen.frame.minX, y: actualScreen.frame.maxY - 24, width: actualScreen.frame.width, height: 24)
    for keyCode: UInt16? in [nil, 36, 76] {
        var confirmed: CGRect?
        thinSelector.completion = { confirmed = $0 }
        thinSelector.begin(candidates: [thinBar])
        thinSelector.mouseDown(at: CGPoint(x: thinBar.midX, y: thinBar.midY))
        if let keyCode {
            let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                        windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: keyCode)!
            _ = thinSelector.handleKey(enter)
        } else { thinSelector.mouseUp(at: CGPoint(x: thinBar.midX, y: thinBar.midY)) }
        try require(confirmed == thinBar, "原生选择器的单击/回车仍拒绝 24 点菜单栏")
    }
    print("菜单栏预选：可见层级、22/24/30/37 点、多屏负坐标、片段去重、单击/双回车及隐藏/面板误选防护通过")
    // 故意把第一响应者从框选视图移走，复现 Esc 只依赖视图时无法退出。
    let selector = RegionSelector()
    var cancelled = 0
    selector.completion = { if $0 == nil { cancelled += 1 } }
    selector.begin(candidates: [NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }])
    defer { selector.finish(cancel: true) }
    guard let window = NSApp.windows.first(where: { $0 is SelectionWindow && $0.isVisible }) else {
        throw CaptureError.message("窗口预选：测试选择器未显示")
    }
    window.makeFirstResponder(window)
    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
                                  charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
    window.keyDown(with: escape)
    try require(cancelled == 1 && !window.isVisible, "响应者移走后 Esc 失效，蓝框仍残留")
    selector.finish(cancel: true)
    try require(cancelled == 1, "重复结束触发多次回调")
    let desktopRect = NSScreen.screens.reduce(CGRect.null) { $0.union($1.frame) }
    for keyCode: UInt16 in [36, 76] {
        var confirmed: CGRect?
        selector.completion = { confirmed = $0 }
        selector.begin(candidates: [desktopRect])
        let active = NSApp.windows.first { $0 is SelectionWindow && $0.isVisible }!
        let view = active.contentView as! SelectionView
        try require(view.acceptsFirstMouse(for: nil), "非关键窗口首次点击被吞掉")
        if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let alpha = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)!.alphaComponent
            try require(alpha > 0 && alpha < 0.03, "预选区域完全透明，可能让点击穿透：\(alpha)")
        } else { throw CaptureError.message("窗口预选：无法验证选区像素") }
        active.makeFirstResponder(active)
        let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: active.windowNumber, context: nil, characters: "\r",
                                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: keyCode)!
        active.keyDown(with: enter)
        try require(confirmed == desktopRect && !active.isVisible, "第一响应者移走后回车无法确认窗口")
    }
    var deactivated = 0
    selector.completion = { if $0 == nil { deactivated += 1 } }
    selector.begin(candidates: [desktopRect])
    NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
    try require(deactivated == 1 && !NSApp.windows.contains { $0 is SelectionWindow && $0.isVisible }, "切走应用后残留框选窗口")
    // 已完成的选择器不能继续吞掉用户按键。
    try require(!selector.handleKey(escape), "选择器结束后仍拦截键盘")
    print("窗口交互：失去第一响应者时 Esc/双回车、首击、透明区域 alpha、失活清理及重复完成通过")
    print("窗口预选：前后层级、单击、鼠标抖动、手动/反向拖选、过小选区、空候选、跨屏负坐标和元数据过滤通过")
}

/// 用会在选区出现后“消失”的合成提示验证启动顺序，不读取桌面或操作系统鼠标。
@MainActor func runFrozenSelectionSelfTest() async throws {
    func require(_ value: Bool, _ message: String) throws {
        if !value { throw CaptureError.message("冻结选区：" + message) }
    }
    func wait(_ condition: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !condition() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CaptureError.message("冻结选区：等待超时") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
    let region = screen.frame
    let ctx = CGContext(data: nil, width: Int(region.width), height: Int(region.height), bitsPerComponent: 8,
                        bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 1, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(origin: .zero, size: region.size))
    let original = ctx.makeImage()!
    let snapshot = FrozenCapture(tiles: [FrozenCaptureTile(region: region, image: original)])
    let delegate = AppDelegate()
    delegate.permissionAccess = ScreenPermissionAccess(isAuthorized: { true }, request: { false }, openSettings: {})
    let selected = CGRect(x: region.midX - 120, y: region.midY - 80, width: 240, height: 160)
    var liveCandidates = [selected, region]
    var candidateReads = 0
    delegate.snapshotWindowCandidates = { _ in
        candidateReads += 1
        return liveCandidates
    }
    var pending: CheckedContinuation<FrozenCapture, Error>?, captures = 0
    delegate.freezeSelection = { _ in
        captures += 1
        return try await withCheckedThrowingContinuation { pending = $0 }
    }
    func activeSelection() -> SelectionView? {
        NSApp.windows.first { $0 is SelectionWindow && $0.isVisible && $0.frame == region }?.contentView as? SelectionView
    }
    delegate.capture(scrolling: false)
    try await wait { pending != nil || activeSelection() != nil }
    try require(pending != nil, "选区已经出现，但触发时的快照尚未开始")
    try require(activeSelection() == nil, "快照完成前已经显示选区，悬浮提示会被焦点或鼠标打断")
    delegate.capture(scrolling: false)
    try require(captures == 1 && candidateReads == 1, "准备期间重复快捷键启动多次采集或重新枚举窗口")
    liveCandidates = [region]
    pending!.resume(returning: snapshot); pending = nil
    try await wait { activeSelection() != nil }
    let view = activeSelection()!, selector = view.owner!
    defer { selector.finish(cancel: true); delegate.diagnosticEditor?.close() }
    try require(selector.diagnosticRetainsSnapshot, "选择器没有保留按键时的画面")
    // 目标内容此时已消失；选区与导出都必须继续使用原先的紫色像素。
    ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(origin: .zero, size: region.size))
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CaptureError.message("冻结选区：无法渲染") }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)!.usingColorSpace(.deviceRGB)!
    try require(color.redComponent - color.greenComponent > 0.3 && color.blueComponent - color.greenComponent > 0.3, "选区背景仍显示实时桌面，冻结的提示不可见：\(color)")
    let click = CGPoint(x: selected.midX, y: selected.midY)
    selector.mouseDown(at: click)
    selector.mouseUp(at: click)
    try await wait { delegate.diagnosticEditor != nil }
    let editor = delegate.diagnosticEditor!
    try require(captures == 1 && !selector.diagnosticRetainsSnapshot, "框选后重新采集，或已关闭选择器仍持有整屏快照")
    let expected = snapshot.crop(selected)!, actual = editor.canvas.state.image
    try require(actual.width == expected.width && actual.height == expected.height && (try actual.png()) == (try expected.png()), "浮层消失后单击没有保留触发时的候选范围和像素")
    let board = NSPasteboard(name: .init("Screenshot-Frozen-Selection-\(UUID().uuidString)")); defer { board.releaseGlobally() }
    try actual.copyPNG(to: board)
    try require(board.data(forType: .png) == (try actual.png()), "冻结截图复制结果不一致")
    editor.close()
    try require(!editor.diagnosticFrozenCaptureRetained, "关闭编辑后未释放冻结背景")
    let cancel = RegionSelector()
    var cancelled = 0
    cancel.completion = { if $0 == nil { cancelled += 1 } }
    cancel.begin(candidates: [region], frozenCapture: snapshot)
    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
    try require(cancelled == 1 && !cancel.diagnosticRetainsSnapshot && activeSelection() == nil, "显示器布局变化后没有取消并释放快照")
    print("冻结选区：快照先于选区/准星、重复按键、提示消失后仍可见、原像素编辑/复制、关闭及显示器变化释放通过")
}
