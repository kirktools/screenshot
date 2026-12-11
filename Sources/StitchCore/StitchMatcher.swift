import Foundation

/// 平台无关的亮度帧。采样必须保持原始纵向像素，避免接缝量化误差。
public struct GrayFrame: Sendable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]
    public let sourceWidth: Int
    public init(width: Int, height: Int, pixels: [UInt8], sourceWidth: Int? = nil) {
        precondition(width > 0 && height > 0 && pixels.count == width * height)
        self.width = width; self.height = height; self.pixels = pixels
        self.sourceWidth = sourceWidth ?? width
    }
}

public enum MatchResult: Equatable, Sendable {
    case duplicate
    case append(rows: Int)
    case reverse
    case incompatibleSize
    case insufficientOverlap
    case ambiguous
    case changedContent
}

/// 正数表示视口向文档底部移动，负数表示向顶部移动；只报告通过完整重叠校验的位移。
public enum VerticalMatchResult: Equatable, Sendable {
    case unchanged
    case translated(rows: Int)
    case rejected(MatchResult)
}

public struct StitchMatcher: Sendable {
    public init() {}
    public func difference(_ a: GrayFrame, _ b: GrayFrame) -> Double {
        guard a.width == b.width, a.height == b.height, a.sourceWidth == b.sourceWidth else { return 255 }
        return denseError(a, b, shift: 0)
    }
    public func match(previous a: GrayFrame, next b: GrayFrame) -> MatchResult {
        switch verticalMatch(previous: a, next: b) {
        case .unchanged: return .duplicate
        case .translated(let rows): return rows > 0 ? .append(rows: rows) : .reverse
        case .rejected(let reason): return reason
        }
    }
    public func verticalMatch(previous a: GrayFrame, next b: GrayFrame) -> VerticalMatchResult {
        verticalMatch(previous: a, next: b, columns: nil)
    }
    public func verticalMatch(previous a: GrayFrame, next b: GrayFrame, columns: Range<Int>?) -> VerticalMatchResult {
        guard a.width == b.width, a.height == b.height, a.sourceWidth == b.sourceWidth else { return .rejected(.incompatibleSize) }
        let cols = columns ?? 0..<a.width
        guard cols.lowerBound >= 0, cols.upperBound <= a.width, a.height >= 80, cols.count >= 16 else {
            return .rejected(.insufficientOverlap)
        }
        // 全图均值很小也可能是稀疏文字在移动，须同时检查显著变化的像素比例。
        if denseError(a, b, shift: 0, columns: cols) < 0.6 {
            var changed = 0
            for y in 0..<a.height {
                let row = y * a.width
                for x in cols where abs(Int(a.pixels[row + x]) - Int(b.pixels[row + x])) > 3 { changed += 1 }
            }
            if changed <= max(1, (cols.count * a.height) / 10_000) { return .unchanged }
        }
        let limit = Int(Double(a.height) * 0.78)
        // 原始纵向像素搜索；每条候选行检查活跃列，再对最佳候选做全重叠校验。
        let step = 1
        let rows = informativeRows(a, columns: cols)
        var coarse: [(Int, Double)] = []
        for shift in stride(from: -limit, through: limit, by: step) where abs(shift) >= 1 {
            coarse.append((shift, error(a, b, shift: shift, rows: rows, columns: cols)))
        }
        let ordered = coarse.sorted { $0.1 < $1.1 }
        guard let first = ordered.first, first.1 < 12 else { return .rejected(.insufficientOverlap) }
        let seeds = ordered.prefix(24)
        var candidates: [Int: Double] = [:]
        for (seed, _) in seeds {
            for d in max(-limit, seed - step)...min(limit, seed + step) where abs(d) >= 1 {
                if candidates[d] == nil { candidates[d] = denseError(a, b, shift: d, columns: cols) }
            }
        }
        let ranked = candidates.sorted { $0.value < $1.value }
        guard let best = ranked.first else { return .rejected(.insufficientOverlap) }
        guard best.value < 3.0 else { return .rejected(.insufficientOverlap) }
        // 周期性内容可能出现多个同样好的位移；保守拒绝，而不是猜。
        if ranked.contains(where: { abs($0.key - best.key) > max(4, step * 2) && $0.value <= best.value * 1.15 + 0.0001 }) {
            return .rejected(.ambiguous)
        }
        // 对接缝外的静止顶栏、动画或局部改变再做逐带校验。
        let shift = best.key
        let overlap = a.height - abs(shift)
        let aStart = max(shift, 0), bStart = max(-shift, 0)
        for band in 0..<6 {
            let start = overlap * band / 6, end = overlap * (band + 1) / 6
            var sum = 0.0, count = 0
            var signal = 0.0, excess = 0.0
            for y in start..<end {
                let aRow = (y + aStart) * a.width, bRow = (y + bStart) * b.width
                for x in cols {
                    let ai = aRow + x, bi = bRow + x
                    let delta = abs(Int(a.pixels[ai]) - Int(b.pixels[bi]))
                    sum += Double(delta); excess += Double(max(0, delta - 2))
                    if x > cols.lowerBound {
                        signal += Double(max(abs(Int(a.pixels[ai]) - Int(a.pixels[ai - 1])), abs(Int(b.pixels[bi]) - Int(b.pixels[bi - 1]))))
                    }
                    count += 1
                }
            }
            // 不能让大面积相同背景掩盖文字差异；误差还须小于局部字形信号（纯留白带允许微弱渲染/阴影噪点）。
            if count > 0 && (sum / Double(count) > 5 || excess > max(Double(count) * 0.12, signal * 0.3)) {
                return .rejected(.changedContent)
            }
        }
        return .translated(rows: shift)
    }
    /// 每个纵向小区间保留最有横向纹理的两行，避免固定网格恰好落在字间留白。
    private func informativeRows(_ frame: GrayFrame, columns cols: Range<Int>) -> [Int] {
        var rows: [Int] = []
        let size = max(1, frame.height / 32)
        for start in stride(from: 0, to: frame.height, by: size) {
            let end = min(frame.height, start + size)
            var ranked: [(Int, Int)] = []
            for y in start..<end {
                var energy = 0
                let row = y * frame.width
                if cols.count > 1 {
                    for x in (cols.lowerBound + 1)..<cols.upperBound {
                        energy += abs(Int(frame.pixels[row + x]) - Int(frame.pixels[row + x - 1]))
                    }
                }
                ranked.append((y, energy))
            }
            ranked.sort { lhs, rhs in
                if lhs.1 == rhs.1 { return lhs.0 < rhs.0 }
                return lhs.1 > rhs.1
            }
            rows.append(contentsOf: ranked.prefix(2).map { $0.0 })
        }
        return rows
    }
    private func denseError(_ a: GrayFrame, _ b: GrayFrame, shift: Int, columns cols: Range<Int>? = nil) -> Double {
        error(a, b, shift: shift, rows: Array(max(shift, 0)..<min(a.height, a.height + shift)), columns: cols ?? 0..<a.width)
    }
    private func error(_ a: GrayFrame, _ b: GrayFrame, shift: Int, rows: [Int], columns cols: Range<Int>) -> Double {
        var total = 0, count = 0
        for y in rows where y - shift >= 0 && y - shift < b.height {
            let aRow = y * a.width, bRow = (y - shift) * b.width
            for x in cols {
                total += abs(Int(a.pixels[aRow + x]) - Int(b.pixels[bRow + x]))
                count += 1
            }
        }
        return count > 0 ? Double(total) / Double(count) : 255
    }
}
