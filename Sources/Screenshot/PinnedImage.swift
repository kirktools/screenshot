import AppKit

final class PinnedImageView: NSImageView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}
final class PinnedImageWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { close() }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { close() } else { super.keyDown(with: event) } }
}

@MainActor final class PinnedImage: NSWindowController, NSWindowDelegate {
    private static var instances: [UUID: PinnedImage] = [:]
    static var diagnosticWindows: [NSWindow] { instances.values.compactMap(\.window) }
    private static let windowStyleMask: NSWindow.StyleMask = [.titled, .closable, .resizable]
    private let id = UUID()
    private let byteCount: Int

    static func show(_ image: CGImage, near region: CGRect?) throws {
        let bytes = image.bytesPerRow * image.height
        guard instances.count < 10, instances.values.reduce(bytes, { $0 + $1.byteCount }) <= 256_000_000 else {
            throw CaptureError.message("贴图已达内存上限，请关闭一些贴图后再试")
        }
        let controller = PinnedImage(image: image, region: region)
        instances[controller.id] = controller; controller.showWindow(nil)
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

    private init(image: CGImage, region: CGRect?) {
        byteCount = image.bytesPerRow * image.height
        let (available, backingScale) = Self.targetBounds(for: region)
        let chromeSize = NSWindow.frameRect(forContentRect: .zero, styleMask: Self.windowStyleMask).size
        let contentRect = Self.contentRect(
            forImageSize: CGSize(width: image.width, height: image.height),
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
        window.contentAspectRatio = NSSize(width: image.width, height: image.height)
        window.contentMinSize = NSSize(width: max(1, min(80, contentRect.width)), height: max(1, min(60, contentRect.height)))
        let view = PinnedImageView(frame: CGRect(origin: .zero, size: contentRect.size))
        view.image = image.nsImage; view.imageScaling = .scaleProportionallyUpOrDown
        window.contentView = view; window.isMovableByWindowBackground = true
        super.init(window: window); window.delegate = self
    }
    required init?(coder: NSCoder) { fatalError() }
    func windowWillClose(_ notification: Notification) { Self.instances.removeValue(forKey: id) }
}
