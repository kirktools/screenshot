import Foundation

public struct FixedRegionInsets: Equatable, Sendable {
    public let top: Int
    public let bottom: Int
    public static let none = FixedRegionInsets(top: 0, bottom: 0)
    public init(top: Int, bottom: Int) { precondition(top >= 0 && bottom >= 0); self.top = top; self.bottom = bottom }
    public func crop(_ frame: GrayFrame) -> GrayFrame {
        precondition(top >= 0 && bottom >= 0 && top + bottom < frame.height)
        return GrayFrame(width: frame.width, height: frame.height-top-bottom,
                         pixels: Array(frame.pixels[(top*frame.width)..<((frame.height-bottom)*frame.width)]), sourceWidth: frame.sourceWidth)
    }
}

public struct DetectedScrollLayout: Equatable, Sendable {
    public let insets: FixedRegionInsets
    public let activeColumns: Range<Int>?
    public init(insets: FixedRegionInsets, activeColumns: Range<Int>? = nil) {
        self.insets = insets; self.activeColumns = activeColumns
    }
}

extension StitchMatcher {
    /// 先在中央正文估位移，再用残差识别顶底固定区与左右侧边栏/滚动条列；最终仍须通过 StitchMatcher 当前逐带校验。
    public func fixedRegionInsets(previous a: GrayFrame, next b: GrayFrame) -> FixedRegionInsets? {
        guard let layout = detectScrollLayout(previous: a, next: b), layout.insets != .none else { return nil }
        return layout.insets
    }

    public func detectScrollLayout(previous a: GrayFrame, next b: GrayFrame) -> DetectedScrollLayout? {
        guard a.width == b.width, a.height == b.height, a.sourceWidth == b.sourceWidth, a.height >= 160, a.width >= 32 else { return nil }
        guard let seed = estimateSeedShift(previous: a, next: b) else { return nil }
        let shift = seed.shift
        let overlap = a.height - abs(shift), aStart = max(0, shift), bStart = max(0, -shift)
        guard overlap >= 80 else { return nil }

        // 先在中央正文行上确定左右活跃列（排除固定侧边栏、相邻窗口边缘与滚动条）。
        let bodyStart = max(0, min(overlap - 1, seed.topTrim))
        let bodyEnd = max(bodyStart + 1, min(overlap, overlap - seed.bottomTrim))
        let staticRows = seed.topTrim..<max(seed.topTrim + 1, a.height - seed.bottomTrim)
        guard var activeCols = refineActiveColumns(previous: a, next: b, shift: shift,
                                                   overlapRows: bodyStart..<bodyEnd,
                                                   staticCheckRows: staticRows) else { return nil }

        // 再在活跃列上逐行识别顶/底固定区域；若仅右侧极窄滚动条污染了行误差，则顺手收窄活跃列。
        let topLimit = min(overlap / 2, Int(Double(a.height) * 0.42))
        let bottomLimit = min(overlap / 2, a.height / 3)
        func computeBadRows(_ cols: Range<Int>) -> [Bool] {
            var bad = [Bool](repeating: false, count: overlap)
            let activeW = Double(cols.count)
            for y in 0..<overlap {
                var sum = 0.0, excess = 0.0, signal = 0.0
                let aRow = (y + aStart) * a.width, bRow = (y + bStart) * a.width
                for x in cols {
                    let ai = aRow + x, bi = bRow + x
                    let delta = abs(Int(a.pixels[ai]) - Int(b.pixels[bi]))
                    sum += Double(delta); excess += Double(max(0, delta - 2))
                    if x > cols.lowerBound {
                        signal += Double(max(abs(Int(a.pixels[ai]) - Int(a.pixels[ai - 1])), abs(Int(b.pixels[bi]) - Int(b.pixels[bi - 1]))))
                    }
                }
                bad[y] = sum / activeW > 5 || excess > max(activeW * 0.03, signal * 0.3)
            }
            return bad
        }
        var bad = computeBadRows(activeCols)
        let central = topLimit..<max(topLimit, overlap - bottomLimit)
        let oldCount = bad.filter { $0 }.count
        let scrollbarW = max(3, min(5, a.width / 24))
        // 仅当存在坏行时检查右侧极窄滚动条：要求清除的坏行确由被裁窄列主导，且显著减少坏行或消除中央/底部误报。
        if oldCount > 0 && activeCols.upperBound == a.width && activeCols.count - scrollbarW >= max(24, a.width / 2) {
            let trimmedRight = activeCols.lowerBound..<(activeCols.upperBound - scrollbarW)
            let rightBad = computeBadRows(trimmedRight)
            let cleared = bad.indices.filter { bad[$0] && !rightBad[$0] }
            let clearedCentral = central.contains(where: { bad[$0] }) && !central.contains(where: { rightBad[$0] })
            let clearedBottom = bad.indices.contains(where: { $0 >= overlap - bottomLimit && bad[$0] }) &&
                                !rightBad.indices.contains(where: { $0 >= overlap - bottomLimit && rightBad[$0] })
            if !cleared.isEmpty && (clearedCentral || clearedBottom || cleared.count >= max(2, oldCount / 4)) {
                var edgeExcess = 0.0, totalExcess = 0.0
                for y in cleared {
                    let aRow = (y + aStart) * a.width, bRow = (y + bStart) * a.width
                    for x in activeCols {
                        let ex = Double(max(0, abs(Int(a.pixels[aRow + x]) - Int(b.pixels[bRow + x])) - 2))
                        totalExcess += ex
                        if x >= trimmedRight.upperBound { edgeExcess += ex }
                    }
                }
                if totalExcess > 0 && edgeExcess / totalExcess >= 0.6 {
                    activeCols = trimmedRight
                    bad = rightBad
                }
            }
        }
        guard !central.contains(where: { bad[$0] }) else { return nil }

        let rawTop = (bad.indices.filter { $0 < topLimit && bad[$0] }.last.map { $0 + 1 }) ?? 0
        var rawBottom = (bad.indices.first { $0 >= overlap - bottomLimit && bad[$0] }.map { overlap - $0 }) ?? 0
        var bottomFromCorner = false

        // 若底边仅剩窗口圆角（或已被窄列裁剪隐藏），补检底边连续静止圆角行，避免拼接时反复叠加圆角残影。
        if rawBottom <= 4 {
            let cornerBottom = detectBottomCornerRows(previous: a, next: b, shift: shift)
            if cornerBottom > rawBottom {
                rawBottom = cornerBottom
                bottomFromCorner = true
            }
        }

        // 顶/底各自独立在活跃列内做稳定性校验（避免宽侧边栏替动态变化的顶/底栏背书）；
        // 若底边来自角落圆角检测，则仅在角落列校验稳定性。
        let top = (rawTop > 0 && rawTop <= topLimit && isStableRegion(previous: a, next: b, rows: 0..<rawTop, columns: activeCols)) ? rawTop : 0
        let bottom: Int
        if rawBottom > 0 && rawBottom <= bottomLimit {
            let bottomRows = (a.height - rawBottom)..<a.height
            let stableBottom = bottomFromCorner
                ? isStableCornerRegion(previous: a, next: b, rows: bottomRows)
                : isStableRegion(previous: a, next: b, rows: bottomRows, columns: activeCols)
            bottom = stableBottom ? rawBottom : 0
        } else {
            bottom = 0
        }
        guard a.height - top - bottom >= 80 else { return nil }

        let insets = FixedRegionInsets(top: top, bottom: bottom)
        let columns: Range<Int>? = activeCols == 0..<a.width ? nil : activeCols
        guard insets != .none || columns != nil else { return nil }

        let croppedA = insets == .none ? a : insets.crop(a)
        let croppedB = insets == .none ? b : insets.crop(b)
        guard verticalMatch(previous: croppedA, next: croppedB, columns: columns) == .translated(rows: shift) else { return nil }
        return DetectedScrollLayout(insets: insets, activeColumns: columns)
    }

    /// 在已有顶底裁剪后的帧上检测左右侧边栏/滚动条列（例如滚动开始后才淡入的 macOS 滚动条）。
    public func detectActiveColumns(previous a: GrayFrame, next b: GrayFrame, existingColumns: Range<Int>? = nil) -> Range<Int>? {
        guard a.width == b.width, a.height == b.height, a.sourceWidth == b.sourceWidth, a.height >= 80, a.width >= 32 else { return nil }
        let base = existingColumns ?? 0..<a.width
        let scrollbarW = max(3, min(5, a.width / 24))
        var candidates: [Range<Int>] = []
        // 优先尝试最常见的右侧窄滚动条裁剪，避免无谓的多次全图搜索。
        if base.upperBound == a.width && base.count - scrollbarW >= max(24, a.width / 2) {
            candidates.append(base.lowerBound..<(base.upperBound - scrollbarW))
        }
        for cols in candidateColumnRanges(previous: a, next: b, rows: 0..<a.height) where cols != 0..<a.width {
            let lo = max(base.lowerBound, cols.lowerBound)
            let hi = min(base.upperBound, cols.upperBound)
            if hi - lo >= max(24, a.width / 2) {
                let intersected = lo..<hi
                if intersected != base && !candidates.contains(intersected) {
                    candidates.append(intersected)
                }
            }
        }
        // 控制回退搜索上限，避免连续失配期间的高频开销。
        for cols in candidates.prefix(3) {
            if case .translated(let shift) = verticalMatch(previous: a, next: b, columns: cols), abs(shift) >= 1 {
                let overlap = a.height - abs(shift)
                if let refined = refineActiveColumns(previous: a, next: b, shift: shift,
                                                     overlapRows: 0..<overlap,
                                                     staticCheckRows: 0..<a.height) {
                    // 先与已有活跃列 base 取交集后再复核 verticalMatch，避免旧侧边栏干扰导致误拒。
                    let lo = max(base.lowerBound, refined.lowerBound)
                    let hi = min(base.upperBound, refined.upperBound)
                    if hi - lo >= max(24, a.width / 2) {
                        let narrowed = lo..<hi
                        if narrowed != base,
                           verticalMatch(previous: a, next: b, columns: narrowed) == .translated(rows: shift) {
                            return narrowed
                        }
                    }
                }
            }
        }
        return nil
    }

    private func estimateSeedShift(previous a: GrayFrame, next b: GrayFrame) -> (shift: Int, topTrim: Int, bottomTrim: Int)? {
        let h = a.height
        let trims: [(Int, Int)] = [
            (h / 4, h / 4),
            (h / 3, h / 3),
            (h * 2 / 5, h / 8),
            (h / 8, h * 2 / 5)
        ]
        for (topTrim, bottomTrim) in trims {
            guard h - topTrim - bottomTrim >= 80 else { continue }
            let middle = FixedRegionInsets(top: topTrim, bottom: bottomTrim)
            let ca = middle.crop(a), cb = middle.crop(b)
            for cols in candidateColumnRanges(previous: ca, next: cb, rows: 0..<ca.height) {
                let colArg: Range<Int>? = cols == 0..<a.width ? nil : cols
                if case .translated(let shift) = verticalMatch(previous: ca, next: cb, columns: colArg), abs(shift) >= 2 {
                    return (shift, topTrim, bottomTrim)
                }
            }
        }
        // 若对称/非对称裁剪均未命中（例如同时存在侧边栏 + 顶底栏 + 局部 hover），用中央区域截断行误差兜底估位移。
        if let robustShift = estimateRobustShift(previous: a, next: b) {
            return (robustShift, h / 4, h / 4)
        }
        return nil
    }

    /// 取中央列区间内最好 40% 重叠行的截断误差均值估位移，抗顶底栏、侧边栏与局部 hover 干扰；
    /// 仅作为种子位移，后续仍须通过完整的 refineActiveColumns / bad[y] / isStableRegion / verticalMatch 严格校验。
    private func estimateRobustShift(previous a: GrayFrame, next b: GrayFrame) -> Int? {
        let w = a.width, h = a.height
        let colStart = w / 5, colEnd = w - w / 5
        guard colEnd - colStart >= 16, h >= 160 else { return nil }
        let limit = Int(Double(h) * 0.72)
        let sampleStride = max(1, h / 96)
        func trimmedScore(shift: Int) -> Double {
            let overlap = h - abs(shift)
            guard overlap >= 80 else { return 255 }
            let aStart = max(0, shift), bStart = max(0, -shift)
            var rowErrs: [Double] = []
            rowErrs.reserveCapacity(overlap / sampleStride + 1)
            let cols = Double(colEnd - colStart)
            for y in stride(from: 0, to: overlap, by: sampleStride) {
                let aRow = (y + aStart) * w, bRow = (y + bStart) * w
                var sum = 0
                for x in colStart..<colEnd {
                    sum += min(30, abs(Int(a.pixels[aRow + x]) - Int(b.pixels[bRow + x])))
                }
                rowErrs.append(Double(sum) / cols)
            }
            guard rowErrs.count >= 8 else { return 255 }
            rowErrs.sort()
            let keep = max(4, rowErrs.count * 2 / 5)
            return rowErrs.prefix(keep).reduce(0, +) / Double(keep)
        }
        var bestShift = 0, bestScore = 255.0
        for s in stride(from: -limit, through: limit, by: 2) where abs(s) >= 2 {
            let sc = trimmedScore(shift: s)
            if sc < bestScore { bestScore = sc; bestShift = s }
        }
        guard bestScore < 4.0 else { return nil }
        // 在最优粗搜位移附近做步长 1 精修。
        var refinedShift = bestShift, refinedScore = bestScore
        for s in max(-limit, bestShift - 2)...min(limit, bestShift + 2) where abs(s) >= 2 {
            let sc = trimmedScore(shift: s)
            if sc < refinedScore { refinedScore = sc; refinedShift = s }
        }
        return refinedScore < 3.0 ? refinedShift : nil
    }

    private func candidateColumnRanges(previous a: GrayFrame, next b: GrayFrame, rows: Range<Int>) -> [Range<Int>] {
        let w = a.width
        var ranges: [Range<Int>] = [0..<w]
        let maxSide = w * 35 / 100
        if rows.count > 1 && maxSide > 0 {
            var staticCols = [Bool](repeating: false, count: w)
            for x in 0..<w {
                var diffSum = 0, vEnergy = 0
                for y in rows {
                    let i = y * w + x
                    diffSum += abs(Int(a.pixels[i]) - Int(b.pixels[i]))
                    if y > rows.lowerBound { vEnergy += abs(Int(a.pixels[i]) - Int(a.pixels[i - w])) }
                }
                let meanDiff = Double(diffSum) / Double(rows.count)
                let meanEnergy = Double(vEnergy) / Double(rows.count - 1)
                staticCols[x] = meanDiff <= 2.5 && meanEnergy >= 1.5
            }
            let leftHint = (0..<maxSide).reversed().first { staticCols[$0] }.map { $0 + 1 } ?? 0
            let rightStatic = ((w - maxSide)..<w).first { staticCols[$0] } ?? w
            let scrollbarMargin = min(4, w / 24)
            let rightHint = min(rightStatic, w - scrollbarMargin)
            if leftHint < rightHint && rightHint - leftHint >= max(24, w / 2) {
                ranges.append(leftHint..<rightHint)
            }
        }
        let sixth = w / 6
        if w - 2 * sixth >= max(24, w / 2) { ranges.append(sixth..<(w - sixth)) }
        let quarter = w / 4
        if w - 2 * quarter >= max(24, w / 2) { ranges.append(quarter..<(w - quarter)) }
        var unique: [Range<Int>] = []
        for r in ranges where !unique.contains(r) { unique.append(r) }
        return unique
    }

    private func refineActiveColumns(previous a: GrayFrame, next b: GrayFrame, shift: Int,
                                     overlapRows: Range<Int>, staticCheckRows: Range<Int>) -> Range<Int>? {
        let w = a.width
        let aStart = max(0, shift), bStart = max(0, -shift)
        guard !overlapRows.isEmpty else { return 0..<w }
        let narrowLimit = max(4, w / 24)
        var colBad = [Bool](repeating: false, count: w)
        let rowCount = Double(overlapRows.count)
        for x in 0..<w {
            var sum = 0.0, excess = 0.0
            for y in overlapRows {
                let d = abs(Int(a.pixels[(y + aStart) * w + x]) - Int(b.pixels[(y + bStart) * w + x]))
                sum += Double(d); excess += Double(max(0, d - 2))
            }
            var isBad = sum / rowCount > 4.0 || excess / rowCount > 2.0
            // 对极窄边缘列额外检查 6 段局部误差，避免中途浮现的短滚动条滑块被整列均值稀释漏检。
            if !isBad && (x < narrowLimit || x >= w - narrowLimit) && overlapRows.count >= 24 {
                for band in 0..<6 {
                    let bs = overlapRows.lowerBound + overlapRows.count * band / 6
                    let be = overlapRows.lowerBound + overlapRows.count * (band + 1) / 6
                    guard be > bs else { continue }
                    var bSum = 0.0, bExcess = 0.0
                    for y in bs..<be {
                        let d = abs(Int(a.pixels[(y + aStart) * w + x]) - Int(b.pixels[(y + bStart) * w + x]))
                        bSum += Double(d); bExcess += Double(max(0, d - 2))
                    }
                    let bc = Double(be - bs)
                    if bSum / bc > 5.0 || bExcess / bc > 3.0 {
                        isBad = true
                        break
                    }
                }
            }
            colBad[x] = isBad
        }
        let maxSide = w * 35 / 100
        let left = (0..<maxSide).reversed().first { colBad[$0] }.map { $0 + 1 } ?? 0
        let right = ((w - maxSide)..<w).first { colBad[$0] } ?? w
        guard right - left >= max(24, w / 2) else { return nil }
        // 中间正文区不能出现坏列，避免把正文局部变化误当边缘侧边栏。
        if (left..<right).contains(where: { colBad[$0] }) { return nil }

        func validEdge(_ cols: Range<Int>) -> Bool {
            guard !cols.isEmpty else { return true }
            if cols.count <= narrowLimit { return true }
            // 较宽的边缘必须在原图坐标系下为静止侧边栏，而不是大幅变化的正文。
            var stable = 0, total = 0
            for y in staticCheckRows {
                let row = y * w
                for x in cols {
                    if abs(Int(a.pixels[row + x]) - Int(b.pixels[row + x])) <= 3 { stable += 1 }
                    total += 1
                }
            }
            return total > 0 && Double(stable) / Double(total) >= 0.5
        }
        guard validEdge(0..<left), validEdge(right..<w) else { return nil }
        return left..<right
    }

    private func detectBottomCornerRows(previous a: GrayFrame, next b: GrayFrame, shift: Int) -> Int {
        let w = a.width, h = a.height
        let maxCornerH = min(24, h / 10)
        let edgeW = max(2, min(6, w / 16))
        let overlap = h - abs(shift)
        guard maxCornerH > 0, overlap > maxCornerH * 2 else { return 0 }
        // 对称处理向上/向下滚动：shift > 0 对比 a[y] 与 b[y - shift]；shift < 0 对比 b[y] 与 a[y + shift]。
        func hasCornerDiff(row y: Int) -> Bool {
            let shiftedY = y - abs(shift)
            guard shiftedY >= 0 && shiftedY < h else { return false }
            var staticMismatch = 0
            for range in [0..<edgeW, (w - edgeW)..<w] {
                for x in range {
                    let pA = Int(a.pixels[y * w + x]), pB = Int(b.pixels[y * w + x])
                    let pRef = shift > 0 ? pA : pB
                    let pShifted = shift > 0 ? Int(b.pixels[shiftedY * w + x]) : Int(a.pixels[shiftedY * w + x])
                    if abs(pA - pB) <= 3 && abs(pRef - pShifted) > 10 { staticMismatch += 1 }
                }
            }
            return staticMismatch >= 2
        }
        // 如果连圆角上方区域也有同样特征，说明那是贯通全高的左右固定侧边栏，而非底部圆角。
        let aboveStart = max(0, h - maxCornerH - 12)
        let aboveCount = (aboveStart..<(h - maxCornerH)).filter { hasCornerDiff(row: $0) }.count
        if aboveCount >= 4 { return 0 }
        // 要求从最底行（dy = 1）开始连续向上检测，最多容忍 1 行抗锯齿间断即终止，避免误吞正文底边。
        var detected = 0
        var gap = 0
        for dy in 1...maxCornerH {
            if hasCornerDiff(row: h - dy) {
                detected = dy
                gap = 0
            } else {
                gap += 1
                if gap > 1 { break }
            }
        }
        return detected
    }

    private func isStableRegion(previous a: GrayFrame, next b: GrayFrame, rows range: Range<Int>, columns cols: Range<Int>) -> Bool {
        guard !range.isEmpty else { return true }
        guard cols.count >= 2 else { return false }
        var stableEdges = 0, edges = 0
        for y in range {
            let row = y * a.width
            for x in (cols.lowerBound + 1)..<cols.upperBound {
                let i = row + x
                let gA = Int(a.pixels[i]) - Int(a.pixels[i - 1])
                if abs(gA) >= 8 {
                    edges += 1
                    let d0 = abs(Int(a.pixels[i]) - Int(b.pixels[i]))
                    let d1 = abs(Int(a.pixels[i - 1]) - Int(b.pixels[i - 1]))
                    let gB = Int(b.pixels[i]) - Int(b.pixels[i - 1])
                    // 完全静止，或半透明毛玻璃背景微变但前景文字/图标梯度保持稳定。
                    if (d0 <= 2 && d1 <= 2) || (abs(gA - gB) <= 6 && gA * gB > 0 && d0 <= 24 && d1 <= 24) {
                        stableEdges += 1
                    }
                }
            }
        }
        if edges >= 2 {
            if range.count <= 24 {
                return stableEdges >= 2 && Double(stableEdges) / Double(edges) >= 0.4
            }
            return stableEdges >= 8 && Double(stableEdges) / Double(edges) >= 0.3
        }
        // 仅当确实缺乏横向梯度（edges < 2）且为极薄纯色水平窗口边框/阴影（1x <= 8 行，2x/高屏按高度 2.5% 自适应）时，启用原位像素静止比例兜底。
        let flatBorderMaxRows = max(8, a.height / 40)
        guard range.count <= flatBorderMaxRows else { return false }
        var staticPixels = 0, totalPixels = 0
        for y in range {
            let row = y * a.width
            for x in cols {
                if abs(Int(a.pixels[row + x]) - Int(b.pixels[row + x])) <= 3 { staticPixels += 1 }
                totalPixels += 1
            }
        }
        return totalPixels > 0 && Double(staticPixels) / Double(totalPixels) >= 0.85
    }

    private func isStableCornerRegion(previous a: GrayFrame, next b: GrayFrame, rows range: Range<Int>) -> Bool {
        guard !range.isEmpty else { return true }
        let w = a.width
        let edgeW = max(2, min(6, w / 16))
        var stablePixels = 0
        for y in range {
            let row = y * w
            for colRange in [0..<edgeW, (w - edgeW)..<w] {
                for x in colRange where abs(Int(a.pixels[row + x]) - Int(b.pixels[row + x])) <= 3 {
                    stablePixels += 1
                }
            }
        }
        return stablePixels >= range.count * 2
    }
}
