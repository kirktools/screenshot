import AppKit
import UniformTypeIdentifiers

final class PinnedImageView: NSImageView {
    var contextMenuProvider: (() -> NSMenu)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenuProvider?() }
}
final class PinnedImageWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { close() }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { close() } else { super.keyDown(with: event) } }
}

@MainActor final class PinnedImage: NSWindowController, NSWindowDelegate {
    private static var instances: [UUID: PinnedImage] = [:]
    static var diagnosticWindows: [NSWindow] { instances.values.compactMap(\.window) }
    static var diagnosticControllers: [PinnedImage] { Array(instances.values) }
    static var editHandler: ((EditState, CGRect, EditorController.PinnedEditSession) -> EditorController?)?
    private static let windowStyleMask: NSWindow.StyleMask = [.titled, .closable, .resizable]
    private static let defaultMinimumContentWidth: CGFloat = 120
    private static let defaultMinimumContentHeight: CGFloat = 60
    private static let minimumAccessoryWindowWidth: CGFloat = 112
    private let id = UUID()
    private var editState: EditState
    private var renderedImage: CGImage
    private var byteCount: Int
    private(set) var isPinnedOnTop = true
    private var isEditing = false
    private var standaloneEditor: EditorController?
    private weak var activeEditor: EditorController?
    private var titlebarAccessory: NSTitlebarAccessoryViewController?
    private let imageView: PinnedImageView
    private let editButton: NSButton
    private let pinButton: NSButton

    var diagnosticEditButton: NSButton { editButton }
    var diagnosticPinButton: NSButton { pinButton }
    var diagnosticEditState: EditState { editState }
    var diagnosticRenderedImage: CGImage { renderedImage }
    var diagnosticStandaloneEditor: EditorController? { standaloneEditor }
    var diagnosticActiveEditor: EditorController? { activeEditor }
    func diagnosticContextMenu() -> NSMenu { buildContextMenu() }

    private static func storageBytes(state: EditState, rendered: CGImage) -> Int {
        let renderedBytes = rendered.bytesPerRow * rendered.height
        guard rendered !== state.image else { return renderedBytes }
        return renderedBytes + state.image.bytesPerRow * state.image.height
    }

    static func show(_ image: CGImage, near region: CGRect?) throws {
        try show(EditState(image: image), rendered: image, near: region)
    }

    static func show(_ state: EditState, rendered: CGImage, near region: CGRect?) throws {
        var sanitized = state
        sanitized.captureRegion = nil
        let bytes = storageBytes(state: sanitized, rendered: rendered)
        guard instances.count < 10, instances.values.reduce(bytes, { $0 + $1.byteCount }) <= 256_000_000 else {
            throw CaptureError.message("贴图已达内存上限，请关闭一些贴图后再试")
        }
        let controller = PinnedImage(state: sanitized, rendered: rendered, region: region)
        instances[controller.id] = controller; controller.showWindow(nil)
    }

    static func minimumContentSize(for contentSize: CGSize) -> NSSize {
        NSSize(
            width: max(1, min(defaultMinimumContentWidth, contentSize.width)),
            height: max(1, min(defaultMinimumContentHeight, contentSize.height))
        )
    }

    /// 二次编辑更新图片尺寸时，保持编辑前后的显示缩放比、以原中心对齐，并钳制在屏幕可见区内。
    static func updatedContentRect(
        from currentContent: CGRect,
        previousImageSize: CGSize,
        newImageSize: CGSize,
        available: CGRect,
        chromeSize: CGSize
    ) -> CGRect {
        let previousWidth = max(1, previousImageSize.width)
        let previousHeight = max(1, previousImageSize.height)
        let newWidth = max(1, newImageSize.width)
        let newHeight = max(1, newImageSize.height)
        let zoom = min(max(1, currentContent.width) / previousWidth, max(1, currentContent.height) / previousHeight)
        let idealWidth = max(1, newWidth * zoom)
        let idealHeight = max(1, newHeight * zoom)
        let maxContentWidth = max(1, available.width - chromeSize.width)
        let maxContentHeight = max(1, available.height - chromeSize.height)
        let fitScale = min(1, min(maxContentWidth / idealWidth, maxContentHeight / idealHeight))
        let size = CGSize(width: max(1, idealWidth * fitScale), height: max(1, idealHeight * fitScale))
        let idealOrigin = CGPoint(x: currentContent.midX - size.width / 2, y: currentContent.midY - size.height / 2)
        let maxX = available.maxX - size.width - chromeSize.width
        let maxY = available.maxY - size.height - chromeSize.height
        let x = min(max(idealOrigin.x, available.minX), max(available.minX, maxX))
        let y = min(max(idealOrigin.y, available.minY), max(available.minY, maxY))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// 按截图原位置和尺寸计算贴图内容区域；无选区时按屏幕缩放因子折算逻辑尺寸并居中显示。
    static func contentRect(
        forImageSize imageSize: CGSize,
        region: CGRect?,
        available: CGRect,
        backingScale: CGFloat,
        chromeSize: CGSize
    ) -> CGRect {
        let imageWidth = max(1, imageSize.width)
        let imageHeight = max(1, imageSize.height)
        let maxContentWidth = max(1, available.width - chromeSize.width)
        let maxContentHeight = max(1, available.height - chromeSize.height)

        let size: CGSize
        let idealOrigin: CGPoint
        if let region, region.width > 0, region.height > 0 {
            let fitWidth = min(region.width, maxContentWidth)
            let fitHeight = min(region.height, maxContentHeight)
            let scale = min(fitWidth / imageWidth, fitHeight / imageHeight)
            size = CGSize(width: max(1, imageWidth * scale), height: max(1, imageHeight * scale))
            idealOrigin = CGPoint(x: region.midX - size.width / 2, y: region.midY - size.height / 2)
        } else {
            let scaleFactor = max(1, backingScale)
            let insetX = min(30, available.width / 4)
            let insetY = min(30, available.height / 4)
            let fallbackBounds = available.insetBy(dx: insetX, dy: insetY)
            let fallbackMaxWidth = max(1, fallbackBounds.width - chromeSize.width)
            let fallbackMaxHeight = max(1, fallbackBounds.height - chromeSize.height)
            let logicalWidth = imageWidth / scaleFactor
            let logicalHeight = imageHeight / scaleFactor
            let scale = min(1, min(fallbackMaxWidth / logicalWidth, fallbackMaxHeight / logicalHeight))
            size = CGSize(width: max(1, logicalWidth * scale), height: max(1, logicalHeight * scale))
            idealOrigin = CGPoint(
                x: fallbackBounds.midX - size.width / 2,
                y: fallbackBounds.midY - (size.height + chromeSize.height) / 2
            )
        }

        let maxX = available.maxX - size.width - chromeSize.width
        let maxY = available.maxY - size.height - chromeSize.height
        let x = min(max(idealOrigin.x, available.minX), max(available.minX, maxX))
        let y = min(max(idealOrigin.y, available.minY), max(available.minY, maxY))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    static func availableBounds(
        for region: CGRect?,
        screens: [(frame: CGRect, visibleFrame: CGRect, backingScale: CGFloat)],
        fallback: (visibleFrame: CGRect, backingScale: CGFloat)
    ) -> (available: CGRect, backingScale: CGFloat) {
        guard let region, region.width > 0, region.height > 0 else { return (fallback.visibleFrame, fallback.backingScale) }
        let intersected = screens.filter { $0.frame.intersects(region) }
        guard let primary = intersected.max(by: { left, right in
            let a = left.frame.intersection(region), b = right.frame.intersection(region)
            return a.width * a.height < b.width * b.height
        }) else { return (fallback.visibleFrame, fallback.backingScale) }
        if intersected.count == 1 { return (primary.visibleFrame, primary.backingScale) }
        let union = intersected.dropFirst().reduce(intersected[0].visibleFrame) { $0.union($1.visibleFrame) }
        let sharedMinY = intersected.map(\.visibleFrame.minY).max() ?? union.minY
        let sharedMaxY = intersected.map(\.visibleFrame.maxY).min() ?? union.maxY
        let available = sharedMaxY > sharedMinY
            ? CGRect(x: union.minX, y: sharedMinY, width: union.width, height: sharedMaxY - sharedMinY)
            : union
        return (available, primary.backingScale)
    }

    private static func targetBounds(for region: CGRect?) -> (available: CGRect, backingScale: CGFloat) {
        let fallbackScreen = NSScreen.main ?? NSScreen.screens.first
        let fallback = (
            visibleFrame: fallbackScreen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800),
            backingScale: fallbackScreen?.backingScaleFactor ?? 1
        )
        let screens = NSScreen.screens.map { ($0.frame, $0.visibleFrame, $0.backingScaleFactor) }
        return availableBounds(for: region, screens: screens, fallback: fallback)
    }

    private static func titlebarSymbol(_ name: String, description: String) -> NSImage {
        let base = NSImage(systemSymbolName: name, accessibilityDescription: description) ?? NSImage()
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        let image = base.withSymbolConfiguration(config) ?? base
        image.isTemplate = true
        return image
    }

    private static func makeTitlebarButton(symbol: String, title: String) -> NSButton {
        let button = NSButton(image: titlebarSymbol(symbol, description: title), target: nil, action: nil)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyDown
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 22),
            button.heightAnchor.constraint(equalToConstant: 22)
        ])
        return button
    }

    private init(state: EditState, rendered: CGImage, region: CGRect?) {
        editState = state
        renderedImage = rendered
        byteCount = Self.storageBytes(state: state, rendered: rendered)
        let (available, backingScale) = Self.targetBounds(for: region)
        let chromeSize = NSWindow.frameRect(forContentRect: .zero, styleMask: Self.windowStyleMask).size
        let contentRect = Self.contentRect(
            forImageSize: CGSize(width: rendered.width, height: rendered.height),
            region: region,
            available: available,
            backingScale: backingScale,
            chromeSize: chromeSize
        )
        let window = PinnedImageWindow(
            contentRect: contentRect,
            styleMask: Self.windowStyleMask,
            backing: .buffered,
            defer: false
        )
        window.title = "贴图 · 拖动移动，拖边缩放"; window.level = .floating
        window.isReleasedWhenClosed = false; window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.contentAspectRatio = NSSize(width: rendered.width, height: rendered.height)
        window.contentMinSize = Self.minimumContentSize(for: contentRect.size)
        let view = PinnedImageView(frame: CGRect(origin: .zero, size: contentRect.size))
        view.image = rendered.nsImage; view.imageScaling = .scaleProportionallyUpOrDown
        window.contentView = view; window.isMovableByWindowBackground = true
        imageView = view
        editButton = Self.makeTitlebarButton(symbol: "pencil", title: "编辑")
        pinButton = Self.makeTitlebarButton(symbol: "pin.fill", title: "取消置顶（当前置顶显示）")
        pinButton.setButtonType(.toggle)
        super.init(window: window)
        window.delegate = self
        editButton.target = self; editButton.action = #selector(editImage)
        editButton.contentTintColor = .labelColor
        pinButton.target = self; pinButton.action = #selector(togglePinOnTop)
        refreshPinAppearance()
        titlebarAccessory = makeTitlebarAccessory()
        updateTitlebarAccessoryVisibility()
        view.contextMenuProvider = { [weak self] in self?.buildContextMenu() ?? NSMenu() }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func makeTitlebarAccessory() -> NSTitlebarAccessoryViewController {
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .trailing
        let stack = NSStackView(views: [editButton, pinButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 58, height: 28))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
        accessory.view = container
        return accessory
    }

    private func updateTitlebarAccessoryVisibility() {
        guard let window, let accessory = titlebarAccessory else { return }
        let shouldShow = window.frame.width >= Self.minimumAccessoryWindowWidth
        if let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
            if !shouldShow { window.removeTitlebarAccessoryViewController(at: index) }
        } else if shouldShow {
            window.addTitlebarAccessoryViewController(accessory)
        }
    }

    private func refreshPinAppearance() {
        pinButton.state = isPinnedOnTop ? .on : .off
        let label = isPinnedOnTop ? "取消置顶" : "置顶显示"
        pinButton.image = Self.titlebarSymbol(isPinnedOnTop ? "pin.fill" : "pin", description: label)
        pinButton.contentTintColor = isPinnedOnTop ? .systemTeal : .secondaryLabelColor
        pinButton.toolTip = isPinnedOnTop ? "取消置顶（当前置顶显示）" : "置顶显示"
        pinButton.setAccessibilityLabel(label)
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        let editItem = NSMenuItem(title: "编辑", action: #selector(editImage), keyEquivalent: "")
        editItem.target = self
        editItem.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: "编辑")
        menu.addItem(editItem)

        let pinItem = NSMenuItem(title: "置顶显示", action: #selector(togglePinOnTop), keyEquivalent: "")
        pinItem.target = self
        pinItem.state = isPinnedOnTop ? .on : .off
        pinItem.image = NSImage(systemSymbolName: isPinnedOnTop ? "pin.fill" : "pin", accessibilityDescription: "置顶显示")
        menu.addItem(pinItem)

        menu.addItem(.separator())

        let copyItem = NSMenuItem(title: "复制图片", action: #selector(copyImage), keyEquivalent: "")
        copyItem.target = self
        copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制图片")
        menu.addItem(copyItem)

        let saveItem = NSMenuItem(title: "另存为 PNG…", action: #selector(saveImage), keyEquivalent: "")
        saveItem.target = self
        saveItem.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: "另存为 PNG…")
        menu.addItem(saveItem)

        return menu
    }

    @objc func togglePinOnTop() {
        isPinnedOnTop.toggle()
        window?.level = isPinnedOnTop ? .floating : .normal
        refreshPinAppearance()
    }

    @objc func copyImage() {
        do { try renderedImage.copyPNG() }
        catch { showError(error) }
    }

    @objc func saveImage() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSSavePanel(); panel.allowedContentTypes = [.png]
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.nameFieldStringValue = "Screenshot-\(Date.now.formatted(.iso8601).replacingOccurrences(of: ":", with: "-")).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try renderedImage.png().write(to: url, options: .atomic) }
        catch { showError(error) }
    }

    @objc func editImage() {
        guard !isEditing, let window else { return }
        isEditing = true
        let contentRect = window.contentRect(forFrameRect: window.frame)
        window.orderOut(nil)
        let session = EditorController.PinnedEditSession(
            apply: { [weak self] updatedState, updatedImage in
                self?.applyEdit(state: updatedState, rendered: updatedImage)
            },
            copyAndClose: { [weak self] in
                self?.finishAndCloseAfterEdit()
            },
            cancel: { [weak self] in
                self?.restoreAfterEdit()
            }
        )
        if let handler = Self.editHandler {
            activeEditor = handler(editState, contentRect, session)
        } else {
            let editor = EditorController(state: editState, region: contentRect, pinnedSession: session)
            editor.dismissed = { [weak self, weak editor] in
                if self?.standaloneEditor === editor { self?.standaloneEditor = nil }
                if self?.activeEditor === editor { self?.activeEditor = nil }
            }
            standaloneEditor = editor
            activeEditor = editor
            editor.showWindow(nil)
        }
    }

    private func applyEdit(state: EditState, rendered: CGImage) {
        var sanitized = state
        sanitized.captureRegion = nil
        let previousWidth = max(1, renderedImage.width)
        let previousHeight = max(1, renderedImage.height)
        editState = sanitized
        renderedImage = rendered
        byteCount = Self.storageBytes(state: sanitized, rendered: rendered)
        imageView.image = rendered.nsImage
        isEditing = false
        activeEditor = nil
        standaloneEditor = nil
        if let window {
            window.contentAspectRatio = NSSize(width: rendered.width, height: rendered.height)
            if rendered.width != previousWidth || rendered.height != previousHeight {
                let currentContent = window.contentRect(forFrameRect: window.frame)
                let (available, _) = Self.targetBounds(for: currentContent)
                let chromeSize = NSWindow.frameRect(forContentRect: .zero, styleMask: Self.windowStyleMask).size
                let nextContent = Self.updatedContentRect(
                    from: currentContent,
                    previousImageSize: CGSize(width: previousWidth, height: previousHeight),
                    newImageSize: CGSize(width: rendered.width, height: rendered.height),
                    available: available,
                    chromeSize: chromeSize
                )
                window.contentMinSize = Self.minimumContentSize(for: nextContent.size)
                window.setFrame(window.frameRect(forContentRect: nextContent), display: true)
            }
            updateTitlebarAccessoryVisibility()
            window.level = isPinnedOnTop ? .floating : .normal
            showWindow(nil)
        }
    }

    private func restoreAfterEdit() {
        guard isEditing else { return }
        isEditing = false
        activeEditor = nil
        standaloneEditor = nil
        window?.level = isPinnedOnTop ? .floating : .normal
        showWindow(nil)
    }

    private func finishAndCloseAfterEdit() {
        isEditing = false
        activeEditor = nil
        standaloneEditor = nil
        close()
    }

    func windowDidResize(_ notification: Notification) {
        updateTitlebarAccessoryVisibility()
    }

    func windowWillClose(_ notification: Notification) {
        isEditing = false
        let editor = activeEditor ?? standaloneEditor
        activeEditor = nil
        standaloneEditor = nil
        editor?.close()
        Self.instances.removeValue(forKey: id)
    }
}
