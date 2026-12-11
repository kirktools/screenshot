#if !STANDALONE_TESTS
import XCTest
#endif
@testable import StitchCore

final class ScrollCaptureTrackerTests: XCTestCase {
    private func frame(_ offset: Int, sourceWidth: Int = 640) -> GrayFrame {
        let width = 64, height = 240
        var pixels = [UInt8](); pixels.reserveCapacity(width * height)
        for y in offset..<(offset + height) { for x in 0..<width {
            var value = UInt64(y * width + x + 1) &* 0x9E3779B97F4A7C15
            value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
            value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
            pixels.append(UInt8(truncatingIfNeeded: value ^ (value >> 31)))
        } }
        return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: sourceWidth)
    }
    func testSignedDisplacementKeepsLegacyContract() {
        let matcher = StitchMatcher()
        XCTAssertEqual(matcher.verticalMatch(previous: frame(300), next: frame(240)), .translated(rows: -60))
        XCTAssertEqual(matcher.match(previous: frame(300), next: frame(240)), .reverse)
    }
    func testUpwardCaptureAndRepeatedFrames() {
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(frame(300), at: 0), .seed)
        XCTAssertEqual(tracker.consume(frame(240), at: 0.1), .prepend(rows: 60))
        XCTAssertEqual(tracker.consume(frame(240), at: 0.2), .duplicate)
        XCTAssertEqual(tracker.consume(frame(160), at: 0.3), .prepend(rows: 80))
        XCTAssertEqual(tracker.height, 380)
        XCTAssertTrue(tracker.lastExtensionWasUpward)
    }
    func testReversingInsideCapturedRangeDoesNotAddRows() {
        var tracker = ScrollCaptureTracker()
        _ = tracker.consume(frame(300), at: 0)
        _ = tracker.consume(frame(400), at: 0.1)
        XCTAssertEqual(tracker.consume(frame(340), at: 0.2), .duplicate)
        XCTAssertEqual(tracker.consume(frame(280), at: 0.3), .prepend(rows: 20))
        XCTAssertEqual(tracker.consume(frame(380), at: 0.4), .duplicate)
        XCTAssertEqual(tracker.consume(frame(440), at: 0.5), .append(rows: 40))
        XCTAssertEqual(tracker.height, 400)
        XCTAssertFalse(tracker.hasUnmatchedFrame)
    }
    func testLargeGapCannotMoveAnchorAndEitherEndpointRecovers() {
        var tracker = ScrollCaptureTracker()
        _ = tracker.consume(frame(300), at: 0)
        _ = tracker.consume(frame(460), at: 0.1)
        _ = tracker.consume(frame(620), at: 0.2)
        XCTAssertEqual(tracker.consume(frame(1200), at: 0.3), .recovering(.insufficientOverlap))
        XCTAssertEqual(tracker.timeout(at: 1.2), .paused(.insufficientOverlap))
        XCTAssertEqual(tracker.height, 560)
        XCTAssertEqual(tracker.consume(frame(280), at: 1.3), .prepend(rows: 20))
        XCTAssertEqual(tracker.consume(frame(650), at: 1.4), .append(rows: 30))
        XCTAssertEqual(tracker.height, 610)
        XCTAssertFalse(tracker.hasUnmatchedFrame)
    }
    func testUndoCheckpointRestoresBothBounds() {
        var tracker = ScrollCaptureTracker()
        _ = tracker.consume(frame(300), at: 0)
        _ = tracker.consume(frame(400), at: 0.1)
        let checkpoint = tracker
        _ = tracker.consume(frame(250), at: 0.2)
        XCTAssertEqual(tracker.height, 390)
        tracker = checkpoint; tracker.retry()
        XCTAssertEqual(tracker.height, 340)
        XCTAssertEqual(tracker.consume(frame(270), at: 0.3), .prepend(rows: 30))
        XCTAssertEqual(tracker.consume(frame(430), at: 0.4), .append(rows: 30))
        XCTAssertEqual(tracker.height, 400)
    }
    func testScaleChangePausesImmediately() {
        var tracker = ScrollCaptureTracker()
        _ = tracker.consume(frame(300), at: 0)
        XCTAssertEqual(tracker.consume(frame(280, sourceWidth: 1280), at: 0.1), .paused(.incompatibleSize))
        XCTAssertEqual(tracker.height, 240)
        XCTAssertTrue(tracker.hasUnmatchedFrame)
    }
    func testRepeatedPatternDoesNotGuessUpwardSeam() {
        func pattern(_ offset: Int) -> GrayFrame {
            // 明确中间类型，避免 Swift 6.1 对嵌套泛型/整数运算表达式推导超时。
            let width = 64, height = 240
            var pixels = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                let value = UInt8(((y + offset) % 24) * 10)
                for x in 0..<width { pixels[y * width + x] = value }
            }
            return GrayFrame(width: width, height: height, pixels: pixels)
        }
        var tracker = ScrollCaptureTracker()
        _ = tracker.consume(pattern(7), at: 0)
        XCTAssertEqual(tracker.consume(pattern(0), at: 0.1), .recovering(.ambiguous))
        XCTAssertEqual(tracker.height, 240)
    }
    func testChangedContentIsNotPrepended() {
        var tracker = ScrollCaptureTracker()
        _ = tracker.consume(frame(300), at: 0)
        var changed = frame(260).pixels
        for index in (40 * 64)..<(80 * 64) { changed[index] = 255 }
        let result = tracker.consume(GrayFrame(width: 64, height: 240, pixels: changed, sourceWidth: 640), at: 0.1)
        if case .recovering = result {} else { XCTFail("变化内容被接受：\(result)") }
        XCTAssertEqual(tracker.height, 240)
    }
    func testCancelDuringFinishRejectsLateOutput() {
        var lifecycle = CaptureLifecycle()
        let generation = lifecycle.beginFinish()!
        lifecycle.stop()
        XCTAssertFalse(lifecycle.authorizeCommit(generation: generation))
        XCTAssertTrue(lifecycle.isStopped)
        XCTAssertNil(lifecycle.beginFinish())
    }
    func testInvalidatedResultCannotCommitAndCommitOnlyOnce() {
        var lifecycle = CaptureLifecycle()
        let stale = lifecycle.beginFinish()!
        lifecycle.invalidateProcessing()
        XCTAssertFalse(lifecycle.authorizeCommit(generation: stale))
        lifecycle.resumeCapture()
        let current = lifecycle.beginFinish()!
        XCTAssertTrue(lifecycle.authorizeCommit(generation: current))
        XCTAssertFalse(lifecycle.authorizeCommit(generation: current))
        lifecycle.outputFailed()
        XCTAssertNotNil(lifecycle.beginFinish())
    }
}

extension ScrollCaptureTrackerTests {
    private func fixedFrame(_ offset: Int, top: Int = 24, bottom: Int = 32, floating: Bool = false) -> GrayFrame {
        let source = frame(offset), header = frame(2300), footer = frame(3100)
        var pixels = source.pixels
        for y in 0..<source.height { for x in 0..<source.width {
            if y < top { pixels[y*source.width+x] = header.pixels[y*source.width+x] }
            if y >= source.height-bottom && (!floating || (x >= 16 && x < 48)) { pixels[y*source.width+x] = footer.pixels[y*source.width+x] }
        } }
        return GrayFrame(width: source.width, height: source.height, pixels: pixels, sourceWidth: source.sourceWidth)
    }
    func testFixedHeaderFooterBidirectional() {
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(fixedFrame(100), at: 0), .seed)
        XCTAssertEqual(tracker.consume(fixedFrame(120), at: 0.1), .append(rows: 20))
        XCTAssertEqual(tracker.contentInsets, FixedRegionInsets(top: 24, bottom: 32))
        XCTAssertEqual(tracker.consume(fixedFrame(140), at: 0.2), .append(rows: 20))
        XCTAssertEqual(tracker.consume(fixedFrame(120), at: 0.3), .duplicate)
        XCTAssertEqual(tracker.consume(fixedFrame(80), at: 0.4), .prepend(rows: 20))
    }
    func testFloatingFooterAndCheckpoint() {
        var tracker = ScrollCaptureTracker()
        _ = tracker.consume(fixedFrame(100, floating: true), at: 0)
        XCTAssertEqual(tracker.consume(fixedFrame(120, floating: true), at: 0.1), .append(rows: 20))
        let saved = tracker
        XCTAssertEqual(tracker.contentInsets.bottom, 32)
        _ = tracker.consume(fixedFrame(140, floating: true), at: 0.2)
        tracker = saved
        XCTAssertEqual(tracker.consume(fixedFrame(130, floating: true), at: 0.3), .append(rows: 10))
    }
}

extension ScrollCaptureTrackerTests {
    func testFixedRegionDetectionKeepsSafetyChecks() {
        for (top, bottom) in [(24, 0), (0, 32), (24, 32)] {
            var tracker = ScrollCaptureTracker()
            _ = tracker.consume(fixedFrame(100, top: top, bottom: bottom), at: 0)
            XCTAssertEqual(tracker.consume(fixedFrame(140, top: top, bottom: bottom), at: 0.1), .append(rows: 40))
            XCTAssertEqual(tracker.contentInsets, FixedRegionInsets(top: top, bottom: bottom))
            var changed = fixedFrame(160, top: top, bottom: bottom).pixels
            for y in 100..<140 { for x in 0..<64 { changed[y*64+x] = UInt8((x+y) % 255) } }
            let frame = GrayFrame(width: 64, height: 240, pixels: changed, sourceWidth: 640)
            let result = tracker.consume(frame, at: 0.2)
            XCTAssertTrue({ if case .recovering = result { return true }; return false }())
        }
        var normal = ScrollCaptureTracker()
        _ = normal.consume(frame(100), at: 0)
        XCTAssertEqual(normal.consume(frame(140), at: 0.1), .append(rows: 40))
        XCTAssertEqual(normal.contentInsets, .none)
        var unknown = ScrollCaptureTracker()
        _ = unknown.consume(fixedFrame(100), at: 0)
        _ = unknown.consume(fixedFrame(1000), at: 0.1)
        XCTAssertEqual(unknown.contentInsets, .none)
    }

    func testFixedSidebarsAndTranslucentStickyHeader() {
        let width = 128, height = 320, leftBar = 14, rightBar = 8, headerH = 26
        let full = makeNoiseDocument(width: width, height: 900)
        let leftStatic = makeNoiseDocument(width: leftBar, height: height, seed: 41)
        let rightStatic = makeNoiseDocument(width: rightBar, height: height, seed: 73)
        let headerStatic = makeNoiseDocument(width: width, height: headerH, seed: 97)
        func page(_ offset: Int, mutateMiddle: Bool = false) -> GrayFrame {
            var pixels = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    if x < leftBar {
                        pixels[y * width + x] = leftStatic[y * leftBar + x]
                    } else if x >= width - rightBar {
                        pixels[y * width + x] = rightStatic[y * rightBar + (x - (width - rightBar))]
                    } else if y < headerH {
                        let fg = Int(headerStatic[y * width + x])
                        // 模拟 backdrop-filter: blur 的平滑背景透出（非逐像素白噪声）
                        let bg = Int((y + offset) * 3 % 180)
                        pixels[y * width + x] = UInt8((fg * 88 + bg * 12) / 100)
                    } else {
                        pixels[y * width + x] = full[(y + offset) * width + x]
                    }
                }
            }
            if mutateMiddle {
                for y in 120..<170 { for x in 30..<96 { pixels[y * width + x] = 240 } }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1280)
        }
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(page(0), at: 0), .seed)
        XCTAssertEqual(tracker.consume(page(40), at: 0.1), .append(rows: 40))
        XCTAssertEqual(tracker.contentInsets.top, headerH)
        XCTAssertNotNil(tracker.activeColumns)
        XCTAssertEqual(tracker.consume(page(95), at: 0.2), .append(rows: 55))
        XCTAssertEqual(tracker.consume(page(150), at: 0.3), .append(rows: 55))
        // 正文中间区域内容突变仍必须被拒绝。
        let mutated = tracker.consume(page(190, mutateMiddle: true), at: 0.4)
        XCTAssertTrue({ if case .recovering = mutated { return true }; return false }())

        // 向上滚动（shift < 0）下同样应准确识别左右固定侧边栏与毛玻璃顶栏。
        var upward = ScrollCaptureTracker()
        XCTAssertEqual(upward.consume(page(220), at: 0), .seed)
        XCTAssertEqual(upward.consume(page(175), at: 0.1), .prepend(rows: 45))
        XCTAssertEqual(upward.contentInsets.top, headerH)
        XCTAssertNotNil(upward.activeColumns)
        XCTAssertEqual(upward.consume(page(120), at: 0.2), .prepend(rows: 55))
    }

    func testTallHeaderWithThinBottomWindowCorners() {
        let width = 128, height = 300, headerH = 102
        let full = makeNoiseDocument(width: width, height: 800)
        let headerStatic = makeNoiseDocument(width: width, height: headerH, seed: 131)
        func window(_ offset: Int) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    pixels[y * width + x] = y < headerH ? headerStatic[y * width + x] : full[(y + offset) * width + x]
                }
                // 模拟底部 2 行极薄窗口圆角，仅左右各 2 列。
                if y >= height - 2 {
                    pixels[y * width] = 28; pixels[y * width + 1] = 28
                    pixels[y * width + width - 1] = 28; pixels[y * width + width - 2] = 28
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(window(0), at: 0), .seed)
        XCTAssertEqual(tracker.consume(window(25), at: 0.1), .append(rows: 25))
        XCTAssertEqual(tracker.contentInsets.top, headerH)
        XCTAssertEqual(tracker.contentInsets.bottom, 2)
        XCTAssertEqual(tracker.consume(window(70), at: 0.2), .append(rows: 45))
        XCTAssertEqual(tracker.consume(window(130), at: 0.3), .append(rows: 60))

        // 向上滚动（shift < 0）时同样必须检出底边 2 行窗口圆角与高顶栏。
        var upward = ScrollCaptureTracker()
        XCTAssertEqual(upward.consume(window(200), at: 0), .seed)
        XCTAssertEqual(upward.consume(window(170), at: 0.1), .prepend(rows: 30))
        XCTAssertEqual(upward.contentInsets.top, headerH)
        XCTAssertEqual(upward.contentInsets.bottom, 2)
        XCTAssertEqual(upward.consume(window(120), at: 0.2), .prepend(rows: 50))
    }

    func testRightScrollbarDoesNotInflateBottomInset() {
        let width = 128, height = 360, headerH = 64
        let full = makeNoiseDocument(width: width, height: 900)
        let headerStatic = makeNoiseDocument(width: width, height: headerH, seed: 157)
        func window(_ offset: Int) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            let bodyH = height - headerH
            let thumbH = 120
            let thumbY = headerH + (bodyH - thumbH) * min(offset, 400) / 400
            for y in 0..<height {
                for x in 0..<width {
                    pixels[y * width + x] = y < headerH ? headerStatic[y * width + x] : full[(y + offset) * width + x]
                }
                if y >= thumbY && y < thumbY + thumbH {
                    pixels[y * width + width - 2] = 155
                    pixels[y * width + width - 3] = 170
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(window(0), at: 0), .seed)
        XCTAssertEqual(tracker.consume(window(20), at: 0.1), .append(rows: 20))
        XCTAssertEqual(tracker.contentInsets.top, headerH)
        XCTAssertTrue(tracker.contentInsets.bottom <= 4)
        XCTAssertEqual(tracker.consume(window(70), at: 0.2), .append(rows: 50))
        XCTAssertEqual(tracker.consume(window(140), at: 0.3), .append(rows: 70))
    }

    func testDelayedOverlayScrollbarNarrowsColumnsMidSession() {
        let width = 128, height = 300
        let full = makeNoiseDocument(width: width, height: 900)
        func window(_ offset: Int, showScrollbar: Bool, thumbHeight: Int = 54) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            let thumbY = 40 + offset / 4
            for y in 0..<height {
                // 模拟稀疏文字与留白，使中途浮现的短滚动条触发全宽逐带校验失败。
                let docY = y + offset
                if (docY % 48) < 12 {
                    for x in stride(from: 18, to: 88, by: 4) { pixels[y * width + x] = full[docY * width + x] }
                }
                if showScrollbar && y >= thumbY && y < thumbY + thumbHeight {
                    for x in (width - 4)..<width { pixels[y * width + x] = 60 }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(window(0, showScrollbar: false), at: 0), .seed)
        let prev = window(30, showScrollbar: false)
        XCTAssertEqual(tracker.consume(prev, at: 0.1), .append(rows: 30))
        XCTAssertNil(tracker.activeColumns)
        // 确认全宽匹配会因中途浮现的短滚动条失败，必须通过动态收紧活跃列接续。
        let withThumb = window(75, showScrollbar: true, thumbHeight: 54)
        XCTAssertFalse(StitchMatcher().verticalMatch(previous: prev, next: withThumb) == .translated(rows: 45))
        XCTAssertEqual(tracker.consume(withThumb, at: 0.2), .append(rows: 45))
        XCTAssertNotNil(tracker.activeColumns)
        XCTAssertEqual(tracker.consume(window(130, showScrollbar: true, thumbHeight: 54), at: 0.3), .append(rows: 55))
    }

    func testDynamicNarrowingDisjointOrTooNarrowDoesNotCrash() {
        let width = 128, height = 300
        let full = makeNoiseDocument(width: width, height: 900)
        let leftBlock = makeNoiseDocument(width: 44, height: height, seed: 211)
        func frameWithLeftBlock(_ offset: Int, coverLeft: Bool) -> GrayFrame {
            var pixels = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    pixels[y * width + x] = (coverLeft && x < 44) ? leftBlock[y * 44 + x] : full[(y + offset) * width + x]
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        // 已有活跃列 0..<84（宽度 84）；若新帧左侧 44 列被遮挡，交集仅剩 44..<84（宽度 40 < width/2 = 64），必须安全回退不崩溃。
        var tracker = ScrollCaptureTracker(activeColumns: 0..<84)
        XCTAssertEqual(tracker.consume(frameWithLeftBlock(0, coverLeft: false), at: 0), .seed)
        let res = tracker.consume(frameWithLeftBlock(40, coverLeft: true), at: 0.1)
        XCTAssertTrue({ if case .recovering = res { return true }; return false }())
        XCTAssertEqual(tracker.activeColumns, 0..<84)
    }

    func testFailedEndpointCheckDoesNotLeakActiveColumns() {
        let width = 128, height = 300
        let full = makeNoiseDocument(width: width, height: 900)
        func page(_ offset: Int, showScrollbar: Bool = false, mutateTopRows: Range<Int>? = nil) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                let docY = y + offset
                if (docY % 48) < 12 {
                    for x in stride(from: 18, to: 88, by: 4) { pixels[y * width + x] = full[docY * width + x] }
                }
                if showScrollbar && y >= 50 && y < 200 {
                    for x in (width - 4)..<width { pixels[y * width + x] = 60 }
                }
            }
            if let mutateTopRows {
                for y in mutateTopRows { for x in 14..<104 { pixels[y * width + x] = 20 } }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(page(100), at: 0), .seed)
        // tail(180) 的 y=260..<295 在 doc 坐标是 440..<475，超出 head(100) 的底边 400，因此 head->tail 校验通过。
        XCTAssertEqual(tracker.consume(page(180, mutateTopRows: 260..<295), at: 0.1), .append(rows: 80))
        // 回滚到 current = 130（doc 130..<430，不含 440..<475），因此 tail->current 校验通过。
        XCTAssertEqual(tracker.consume(page(130), at: 0.2), .duplicate)
        XCTAssertNil(tracker.activeColumns)
        // 滚到 offset = 210 并浮现右侧滚动条：
        // current(130)->frame(210) 动态收紧活跃列后匹配成功（location=210 > tail=180），
        // 但复核 tail(180)->frame(210) 时重叠区含 doc 440..<475（被 tail 涂白），端点复核失败，不得泄漏 activeColumns。
        let res = tracker.consume(page(210, showScrollbar: true), at: 0.3)
        XCTAssertEqual(res, .recovering(.changedContent))
        XCTAssertNil(tracker.activeColumns)
    }

    func testWideSidebarCannotMaskDynamicHeaderOrRightBodyMutation() {
        let width = 128, height = 320, leftBar = 28, rightBar = 14, headerH = 32
        let full = makeNoiseDocument(width: width, height: 900)
        let leftStatic = makeNoiseDocument(width: leftBar, height: height, seed: 311)
        let rightStatic = makeNoiseDocument(width: rightBar, height: height, seed: 337)
        let headerA = makeNoiseDocument(width: width, height: headerH, seed: 353)
        let headerB = makeNoiseDocument(width: width, height: headerH, seed: 389)

        func frameWithDynamicHeader(_ offset: Int, altHeader: Bool) -> GrayFrame {
            var pixels = [UInt8](repeating: 0, count: width * height)
            let hdr = altHeader ? headerB : headerA
            for y in 0..<height {
                for x in 0..<width {
                    if x < leftBar {
                        pixels[y * width + x] = leftStatic[y * leftBar + x]
                    } else if x >= width - rightBar {
                        pixels[y * width + x] = rightStatic[y * rightBar + (x - (width - rightBar))]
                    } else if y < headerH {
                        pixels[y * width + x] = hdr[y * width + x]
                    } else {
                        pixels[y * width + x] = full[(y + offset) * width + x]
                    }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1280)
        }
        // 顶部 32 行在活跃列内剧烈变化，宽侧边栏的静止边缘不得替其通过稳定性校验。
        var headerTracker = ScrollCaptureTracker()
        XCTAssertEqual(headerTracker.consume(frameWithDynamicHeader(0, altHeader: false), at: 0), .seed)
        let hdrRes = headerTracker.consume(frameWithDynamicHeader(40, altHeader: true), at: 0.1)
        XCTAssertTrue({ if case .recovering = hdrRes { return true }; return false }())
        XCTAssertEqual(headerTracker.contentInsets, .none)

        // 正常正文右侧（非极窄滚动条）局部动态变化不得被误判为滚动条而接受。
        func bodyWithRightMutation(_ offset: Int, mutateRight: Bool) -> GrayFrame {
            var pixels = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width { pixels[y * width + x] = full[(y + offset) * width + x] }
            }
            if mutateRight {
                for y in 90..<190 { for x in (width - 14)..<width { pixels[y * width + x] = 245 } }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1280)
        }
        var rightTracker = ScrollCaptureTracker()
        XCTAssertEqual(rightTracker.consume(bodyWithRightMutation(0, mutateRight: false), at: 0), .seed)
        let rightRes = rightTracker.consume(bodyWithRightMutation(40, mutateRight: true), at: 0.1)
        XCTAssertTrue({ if case .recovering = rightRes { return true }; return false }())
    }

    func testTinyStartupStepsStillRecoverStickyHeaderAndHorizontalBorder() {
        let width = 128, height = 320, leftBar = 6, rightBar = 4, headerH = 24, borderH = 3
        let full = makeNoiseDocument(width: width, height: 900)
        let leftStatic = makeNoiseDocument(width: leftBar, height: height, seed: 401)
        let rightStatic = makeNoiseDocument(width: rightBar, height: height, seed: 419)
        let headerStatic = makeNoiseDocument(width: width, height: headerH, seed: 433)
        func frameAt(_ offset: Int) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    if x < leftBar {
                        pixels[y * width + x] = leftStatic[y * leftBar + x]
                    } else if x >= width - rightBar {
                        pixels[y * width + x] = rightStatic[y * rightBar + (x - (width - rightBar))]
                    } else if y < headerH {
                        let fg = Int(headerStatic[y * width + x])
                        let bg = Int((y + offset) * 3 % 180)
                        pixels[y * width + x] = UInt8((fg * 88 + bg * 12) / 100)
                    } else if y >= height - borderH {
                        // 纯色水平底边窗口边框（无横向梯度）
                        pixels[y * width + x] = 60
                    } else {
                        pixels[y * width + x] = full[(y + offset) * width + x]
                    }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1280)
        }
        // 模拟 30fps 触控板 1px -> 4px 起步，再加速滚动：即使起步小位移绕过首帧检测，后续也必须补检出顶栏与纯色底边。
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(frameAt(0), at: 0), .seed)
        _ = tracker.consume(frameAt(1), at: 0.03)
        _ = tracker.consume(frameAt(4), at: 0.06)
        XCTAssertEqual(tracker.consume(frameAt(20), at: 0.09), .append(rows: 16))
        XCTAssertEqual(tracker.contentInsets.top, headerH)
        XCTAssertEqual(tracker.contentInsets.bottom, borderH)
        XCTAssertNotNil(tracker.activeColumns)
        XCTAssertEqual(tracker.consume(frameAt(70), at: 0.12), .append(rows: 50))
        XCTAssertEqual(tracker.consume(frameAt(130), at: 0.15), .append(rows: 60))
    }

    func testSparseWhitespaceBandStillRejectsSmallTextMutation() {
        let width = 128, height = 300
        let full = makeNoiseDocument(width: width, height: 700)
        func page(_ offset: Int, mutateWhitespaceBand: Bool) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                let docY = y + offset
                // docY 115..<200 覆盖整段 band（b 中 y=80..<165）为纯白留白带，其余区域为正文纹理
                if docY < 115 || docY >= 200 {
                    for x in 12..<116 { pixels[y * width + x] = full[docY * width + x] }
                }
            }
            // 在纯白留白带（b 中 y = 105..<115，对应 docY = 140..<150）内写入一小块文字/图标突变（10x16）
            if mutateWhitespaceBand {
                for y in 105..<115 {
                    for x in 56..<72 {
                        pixels[y * width + x] = 40
                    }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        let result = StitchMatcher().verticalMatch(previous: page(0, mutateWhitespaceBand: false),
                                                   next: page(35, mutateWhitespaceBand: true))
        XCTAssertEqual(result, .rejected(.changedContent))
    }

    func testDynamicThinBannerInWhitespaceNotMistakenForFixedRegion() {
        let width = 128, height = 300, bannerH = 16
        let full = makeNoiseDocument(width: width, height: 700)
        func frame(_ offset: Int, bannerSeed: UInt64) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            let badge = makeNoiseDocument(width: 24, height: 10, seed: bannerSeed)
            for y in 0..<height {
                if y < bannerH {
                    // 80% 以上为纯白留白，仅中间 24x10 区域为动态倒计时/提示文字
                    if y >= 3 && y < 13 {
                        for x in 52..<76 { pixels[y * width + x] = badge[(y - 3) * 24 + (x - 52)] }
                    }
                } else {
                    for x in 0..<width { pixels[y * width + x] = full[(y + offset) * width + x] }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(frame(0, bannerSeed: 501), at: 0), .seed)
        let res = tracker.consume(frame(40, bannerSeed: 601), at: 0.1)
        XCTAssertTrue({ if case .recovering = res { return true }; return false }())
        XCTAssertEqual(tracker.contentInsets, .none)
    }

    func testDetectActiveColumnsWithExistingLeftSidebarNarrowsRightScrollbar() {
        let width = 128, height = 300, leftBar = 14
        let full = makeNoiseDocument(width: width, height: 700)
        let leftStatic = makeNoiseDocument(width: leftBar, height: height, seed: 701)
        func frame(_ offset: Int, showScrollbar: Bool) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                let docY = y + offset
                for x in 0..<leftBar { pixels[y * width + x] = leftStatic[y * leftBar + x] }
                if (docY % 48) < 12 {
                    for x in stride(from: leftBar + 6, to: width - 16, by: 4) {
                        pixels[y * width + x] = full[docY * width + x]
                    }
                }
                if showScrollbar && y >= 55 && y < 120 {
                    for x in (width - 4)..<width { pixels[y * width + x] = 60 }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        // 已有左侧活跃列 14..<128，中途右侧浮现滚动条时必须先与已有列取交集再复核，成功收紧右边界。
        var tracker = ScrollCaptureTracker(activeColumns: leftBar..<width)
        XCTAssertEqual(tracker.consume(frame(0, showScrollbar: false), at: 0), .seed)
        XCTAssertEqual(tracker.consume(frame(30, showScrollbar: false), at: 0.1), .append(rows: 30))
        XCTAssertEqual(tracker.activeColumns, leftBar..<width)
        XCTAssertEqual(tracker.consume(frame(75, showScrollbar: true), at: 0.2), .append(rows: 45))
        guard let cols = tracker.activeColumns else { XCTFail("预期收紧后的 activeColumns 非 nil"); return }
        XCTAssertEqual(cols.lowerBound, leftBar)
        XCTAssertTrue(cols.upperBound <= width - 4)
        XCTAssertEqual(tracker.consume(frame(130, showScrollbar: true), at: 0.3), .append(rows: 55))
    }

    func testRebasedCheckpointStaysConsistentForUndoAndResume() {
        let width = 128, height = 300, headerH = 24, borderH = 3
        let full = makeNoiseDocument(width: width, height: 800)
        let headerStatic = makeNoiseDocument(width: width, height: headerH, seed: 809)
        func frame(_ offset: Int) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    if y < headerH { pixels[y * width + x] = headerStatic[y * width + x] }
                    else if y >= height - borderH { pixels[y * width + x] = 60 }
                    else { pixels[y * width + x] = full[(y + offset) * width + x] }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        var original = ScrollCaptureTracker()
        XCTAssertEqual(original.consume(frame(0), at: 0), .seed)
        let oldCheckpoint = original
        // 模拟 rebase 后写入 history[0] 的同步检查点，再执行 undo/resume 接续后续帧。
        let newInsets = FixedRegionInsets(top: headerH, bottom: borderH)
        guard var synced = oldCheckpoint.rebased(insets: newInsets, activeColumns: 2..<(width - 2)) else {
            XCTFail("rebased 不应返回 nil"); return
        }
        XCTAssertEqual(synced.contentInsets, newInsets)
        XCTAssertEqual(synced.activeColumns, 2..<(width - 2))
        XCTAssertEqual(synced.height, height - headerH - borderH)
        // 原检查点保持不变（模拟预算超限时未破坏旧状态）。
        XCTAssertEqual(oldCheckpoint.contentInsets, .none)
        XCTAssertEqual(oldCheckpoint.height, height)
        // 同步检查点在恢复后能直接无缝衔接新帧，且不会再次改变 contentInsets。
        synced.retry()
        XCTAssertEqual(synced.consume(frame(45), at: 0.1), .append(rows: 45))
        XCTAssertEqual(synced.contentInsets, newInsets)
        XCTAssertEqual(synced.consume(frame(95), at: 0.2), .append(rows: 50))
        // 非法缩回 insets、不相交/过窄活跃列或过矮剩余高度必须返回 nil。
        XCTAssertNil(synced.rebased(insets: FixedRegionInsets(top: 10, bottom: borderH)))
        XCTAssertNil(synced.rebased(insets: newInsets, activeColumns: (width - 1)..<width))
        XCTAssertNil(synced.rebased(insets: newInsets, activeColumns: 40..<90))
        XCTAssertNil(synced.rebased(insets: FixedRegionInsets(top: height - 70, bottom: borderH)))
        XCTAssertNil(ScrollCaptureTracker().rebased(insets: .none, activeColumns: 0..<20))
    }

    func testLateBottomDetectionWithTopJitterUpdatesInsetsAndRebasesCleanly() {
        let width = 128, height = 340, initialTop = 40, jitterTop = 2, lateBottom = 12
        let full = makeNoiseDocument(width: width, height: 900)
        let headerStatic = makeNoiseDocument(width: width, height: initialTop + jitterTop, seed: 941)
        let bottomStatic = makeNoiseDocument(width: width, height: lateBottom, seed: 977)
        func frame(_ offset: Int, withLateTopJitterAndBottom: Bool) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    if y < initialTop {
                        pixels[y * width + x] = headerStatic[y * width + x]
                    } else if withLateTopJitterAndBottom && y < initialTop + jitterTop {
                        pixels[y * width + x] = headerStatic[y * width + x]
                    } else if withLateTopJitterAndBottom && y >= height - lateBottom {
                        pixels[y * width + x] = bottomStatic[(y - (height - lateBottom)) * width + x]
                    } else {
                        pixels[y * width + x] = full[(y + offset) * width + x]
                    }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1024)
        }
        // 首段已检出 top = 40, bottom = 0；随后出现顶部 2px 微差 + 底部 12px 固定底边，
        // 触发补检将 contentInsets 更新为 (top: 42, bottom: 12)，且旧检查点可无损 rebased 并继续拼接。
        var tracker = ScrollCaptureTracker(contentInsets: FixedRegionInsets(top: initialTop, bottom: 0))
        XCTAssertEqual(tracker.consume(frame(0, withLateTopJitterAndBottom: true), at: 0), .seed)
        let checkpointBeforeLate = tracker
        XCTAssertEqual(tracker.consume(frame(35, withLateTopJitterAndBottom: true), at: 0.1), .append(rows: 35))
        XCTAssertEqual(tracker.contentInsets, FixedRegionInsets(top: initialTop + jitterTop, bottom: lateBottom))
        XCTAssertEqual(tracker.consume(frame(85, withLateTopJitterAndBottom: true), at: 0.2), .append(rows: 50))
        guard var rebased = checkpointBeforeLate.rebased(insets: tracker.contentInsets, activeColumns: tracker.activeColumns) else {
            XCTFail("旧检查点应能无损重基到新的 (top: 42, bottom: 12)"); return
        }
        XCTAssertEqual(rebased.contentInsets, FixedRegionInsets(top: initialTop + jitterTop, bottom: lateBottom))
        XCTAssertEqual(rebased.consume(frame(35, withLateTopJitterAndBottom: true), at: 0.3), .append(rows: 35))
    }

    func testRetinaTallWindowWithWallpaperAndFlatBottomBorder() {
        let width = 128, height = 1400, headerH = 340, bottomRim = 18
        let full = makeNoiseDocument(width: width, height: 2100)
        let headerStatic = makeNoiseDocument(width: width, height: headerH, seed: 907)
        func frame(_ offset: Int) -> GrayFrame {
            var pixels = [UInt8](repeating: 255, count: width * height)
            for y in 0..<height {
                for x in 0..<width {
                    if x < 3 || x >= width - 3 {
                        pixels[y * width + x] = UInt8(((y / 6) % 2 == 0) ? 20 : 210)
                    } else if y < headerH {
                        pixels[y * width + x] = headerStatic[y * width + x]
                    } else if y >= height - bottomRim {
                        let dy = y - (height - bottomRim)
                        pixels[y * width + x] = UInt8(max(40, 240 - dy * 10))
                    } else {
                        pixels[y * width + x] = full[(y + offset) * width + x]
                    }
                }
            }
            return GrayFrame(width: width, height: height, pixels: pixels, sourceWidth: 1734)
        }
        var tracker = ScrollCaptureTracker()
        XCTAssertEqual(tracker.consume(frame(0), at: 0), .seed)
        XCTAssertEqual(tracker.consume(frame(40), at: 0.1), .append(rows: 40))
        XCTAssertEqual(tracker.contentInsets.top, headerH)
        XCTAssertEqual(tracker.contentInsets.bottom, bottomRim)
        XCTAssertEqual(tracker.activeColumns, 3..<(width - 3))
        XCTAssertEqual(tracker.consume(frame(160), at: 0.2), .append(rows: 120))
        XCTAssertEqual(tracker.consume(frame(340), at: 0.3), .append(rows: 180))
    }

    private func makeNoiseDocument(width: Int, height: Int, seed: UInt64 = 1) -> [UInt8] {
        var pixels = [UInt8](); pixels.reserveCapacity(width * height)
        for y in 0..<height { for x in 0..<width {
            var value = (UInt64(y * width + x) &+ seed) &* 0x9E3779B97F4A7C15
            value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
            value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
            pixels.append(UInt8(truncatingIfNeeded: value ^ (value >> 31)))
        } }
        return pixels
    }
}
