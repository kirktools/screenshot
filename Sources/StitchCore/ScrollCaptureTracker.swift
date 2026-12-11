import Foundation

public enum ScrollTrackingResult: Equatable, Sendable {
    case seed
    case append(rows: Int)
    case prepend(rows: Int)
    case duplicate
    case recovering(MatchResult)
    case paused(MatchResult)
}

/// 双向会话规则与平台无关。维护当前视口和已确认的两端，在范围内回看不重复追加。
/// 失配不移动坐标或锚点；扩展前还必须与对应端点直接核对，避免回滚累计误差。
public struct ScrollCaptureTracker: Sendable {
    private struct Anchor: Sendable {
        let frame: GrayFrame
        let offset: Int
    }
    private var current: Anchor?
    private var head: Anchor?
    private var tail: Anchor?
    private var failureSince: Double?
    private var lastFailure: MatchResult = .insufficientOverlap
    private let matcher = StitchMatcher()
    public private(set) var contentInsets: FixedRegionInsets = .none
    public private(set) var activeColumns: Range<Int>? = nil
    public let recoveryInterval: Double
    public private(set) var hasUnmatchedFrame = false
    public private(set) var lastExtensionWasUpward = false
    public var height: Int { guard let head, let tail else { return 0 }; return tail.offset - head.offset + head.frame.height }
    public init(recoveryInterval: Double = 0.8, contentInsets: FixedRegionInsets = .none, activeColumns: Range<Int>? = nil) {
        self.recoveryInterval = recoveryInterval; self.contentInsets = contentInsets; self.activeColumns = activeColumns
    }

    /// 重试保留两端，不把当前未知画面当新起点。
    public mutating func retry() { failureSince = nil }

    /// 将已有检查点的内部锚点同步裁切到更新后的固定区域（用于 ScrollSession rebase 历史检查点，保持撤销/重试一致性）。
    public func rebased(insets newInsets: FixedRegionInsets, activeColumns newColumns: Range<Int>? = nil) -> ScrollCaptureTracker? {
        let deltaTop = newInsets.top - contentInsets.top
        let deltaBottom = newInsets.bottom - contentInsets.bottom
        guard deltaTop >= 0, deltaBottom >= 0 else { return nil }
        var copy = self
        let referenceWidth = current?.frame.width ?? head?.frame.width ?? tail?.frame.width
        let minActiveWidth = referenceWidth.map { max(24, $0 / 2) } ?? 24
        if let newColumns {
            let lo: Int
            let hi: Int
            if let existing = copy.activeColumns {
                lo = max(existing.lowerBound, newColumns.lowerBound)
                hi = min(existing.upperBound, newColumns.upperBound)
            } else {
                lo = newColumns.lowerBound
                hi = newColumns.upperBound
            }
            if let referenceWidth {
                guard lo >= 0, hi <= referenceWidth else { return nil }
            }
            guard hi - lo >= minActiveWidth else { return nil }
            copy.activeColumns = lo..<hi
        }
        guard deltaTop > 0 || deltaBottom > 0 else { return copy }
        let delta = FixedRegionInsets(top: deltaTop, bottom: deltaBottom)
        func cropAnchor(_ anchor: Anchor?) -> Anchor? {
            guard let anchor else { return nil }
            guard anchor.frame.height - deltaTop - deltaBottom >= 80 else { return nil }
            return Anchor(frame: delta.crop(anchor.frame), offset: anchor.offset)
        }
        if let current {
            guard let nextCurrent = cropAnchor(current) else { return nil }
            copy.current = nextCurrent
        }
        if let head {
            guard let nextHead = cropAnchor(head) else { return nil }
            copy.head = nextHead
        }
        if let tail {
            guard let nextTail = cropAnchor(tail) else { return nil }
            copy.tail = nextTail
        }
        copy.contentInsets = newInsets
        return copy
    }

    public mutating func consume(_ input: GrayFrame, at time: Double) -> ScrollTrackingResult {
        var initialDirectMatch: VerticalMatchResult? = nil
        var triedLayoutDetection = false
        if contentInsets == .none, activeColumns == nil, let current, let head, let tail, head.offset == tail.offset {
            let direct = matcher.verticalMatch(previous: current.frame, next: input)
            initialDirectMatch = direct
            if direct != .unchanged {
                triedLayoutDetection = true
                if let layout = matcher.detectScrollLayout(previous: current.frame, next: input) {
                    contentInsets = layout.insets
                    activeColumns = layout.activeColumns
                    if layout.insets != .none {
                        self.current = Anchor(frame: layout.insets.crop(current.frame), offset: current.offset)
                        self.head = Anchor(frame: layout.insets.crop(head.frame), offset: head.offset)
                        self.tail = Anchor(frame: layout.insets.crop(tail.frame), offset: tail.offset)
                    }
                    initialDirectMatch = nil
                }
            }
        }
        guard input.height > contentInsets.top + contentInsets.bottom else { return fail(.incompatibleSize, at: time) }
        let frame = contentInsets == .none ? input : contentInsets.crop(input)
        guard let current, let head, let tail else {
            let anchor = Anchor(frame: frame, offset: 0)
            self.current = anchor; self.head = anchor; self.tail = anchor
            return .seed
        }
        var measured = initialDirectMatch ?? matcher.verticalMatch(previous: current.frame, next: frame, columns: activeColumns)
        var location = position(measured, relativeTo: current.offset)
        var reason: MatchResult = .insufficientOverlap
        if case .rejected(let failure) = measured { reason = failure }
        if reason == .incompatibleSize { return fail(reason, at: time) }

        // 连续帧失配后，先尝试回到任一已确认端点，避免只能找回最后停留位置。
        if location == nil {
            var candidates = Set<Int>()
            for anchor in [head, tail] where anchor.offset != current.offset {
                if let offset = position(matcher.verticalMatch(previous: anchor.frame, next: frame, columns: activeColumns), relativeTo: anchor.offset) {
                    candidates.insert(offset)
                }
            }
            if candidates.count > 1 { return fail(.ambiguous, at: time) }
            if let recovered = candidates.first {
                // 若恢复出的位置会扩展 current 所在的同一端点，而 current 本身已失配，则需交给下方的固定区/活跃列检测处理。
                let blockedByCurrent = (recovered < head.offset && current.offset == head.offset) ||
                                       (recovered > tail.offset && current.offset == tail.offset)
                if !blockedByCurrent { location = recovered }
            }
        }

        // 候选布局/列仅存于局部变量，整帧通过端点复核后才提交，避免失败帧污染状态。
        var matchedColumns = activeColumns
        var appliedDeltaInsets = FixedRegionInsets.none
        var workingFrame = frame
        var workingCurrent = current
        var workingHead = head
        var workingTail = tail

        // 若起步小位移（如 30fps 触控板 1-3px）绕过了首次检测，或之前漏检了薄底边边框，允许在失配时补检固定区；
        // 单次 consume 内若已尝试过同一对帧的 detectScrollLayout，不再重复执行。
        if location == nil, !triedLayoutDetection, reason != .ambiguous,
           (contentInsets == .none || contentInsets.bottom == 0),
           let layout = matcher.detectScrollLayout(previous: current.frame, next: frame) {
            let canApplyInsets: Bool
            if contentInsets == .none {
                canApplyInsets = layout.insets != .none || layout.activeColumns != nil
            } else {
                let maxLateBottom = max(24, frame.height / 20)
                let maxTopJitter = max(2, frame.height / 250)
                canApplyInsets = layout.insets.top <= maxTopJitter && layout.insets.bottom > 0 && layout.insets.bottom <= maxLateBottom
            }
            if canApplyInsets {
                let candCols: Range<Int>?
                var colsValid = true
                if let detectedCols = layout.activeColumns {
                    let lower = activeColumns.map { max($0.lowerBound, detectedCols.lowerBound) } ?? detectedCols.lowerBound
                    let upper = activeColumns.map { min($0.upperBound, detectedCols.upperBound) } ?? detectedCols.upperBound
                    if upper - lower >= max(24, frame.width / 2) {
                        candCols = lower..<upper
                    } else {
                        candCols = nil
                        colsValid = false
                    }
                } else {
                    candCols = activeColumns
                }
                let delta = layout.insets
                if colsValid && frame.height - delta.top - delta.bottom >= 80 {
                    let croppedFrame = delta == .none ? frame : delta.crop(frame)
                    let croppedCurrent = delta == .none ? current : Anchor(frame: delta.crop(current.frame), offset: current.offset)
                    let retried = matcher.verticalMatch(previous: croppedCurrent.frame, next: croppedFrame, columns: candCols)
                    if let loc = position(retried, relativeTo: croppedCurrent.offset) {
                        appliedDeltaInsets = delta
                        matchedColumns = candCols
                        workingFrame = croppedFrame
                        workingCurrent = croppedCurrent
                        workingHead = delta == .none ? head : Anchor(frame: delta.crop(head.frame), offset: head.offset)
                        workingTail = delta == .none ? tail : Anchor(frame: delta.crop(tail.frame), offset: tail.offset)
                        measured = retried
                        location = loc
                    }
                }
            }
        }

        // 若仍失配（例如开始滚动后才浮现的 macOS 滚动条或左右边缘侧边栏干扰），尝试在局部变量中动态收紧活跃列。
        if location == nil, reason != .ambiguous,
           let detectedCols = matcher.detectActiveColumns(previous: current.frame, next: frame, existingColumns: activeColumns) {
            let lower = activeColumns.map { max($0.lowerBound, detectedCols.lowerBound) } ?? detectedCols.lowerBound
            let upper = activeColumns.map { min($0.upperBound, detectedCols.upperBound) } ?? detectedCols.upperBound
            if upper - lower >= max(24, frame.width / 2) {
                let narrowed = lower..<upper
                let retried = matcher.verticalMatch(previous: current.frame, next: frame, columns: narrowed)
                if let loc = position(retried, relativeTo: current.offset) {
                    matchedColumns = narrowed
                    measured = retried
                    location = loc
                }
            }
        }

        guard let location else { return fail(reason, at: time) }
        let result: ScrollTrackingResult
        if location < workingHead.offset {
            let rows = workingHead.offset - location
            let edge = workingCurrent.offset == workingHead.offset ? measured : matcher.verticalMatch(previous: workingHead.frame, next: workingFrame, columns: matchedColumns)
            guard edge == .translated(rows: -rows) else {
                return fail(.changedContent, at: time)
            }
            workingHead = Anchor(frame: workingFrame, offset: location)
            lastExtensionWasUpward = true; result = .prepend(rows: rows)
        } else if location > workingTail.offset {
            let rows = location - workingTail.offset
            let edge = workingCurrent.offset == workingTail.offset ? measured : matcher.verticalMatch(previous: workingTail.frame, next: workingFrame, columns: matchedColumns)
            guard edge == .translated(rows: rows) else {
                return fail(.changedContent, at: time)
            }
            workingTail = Anchor(frame: workingFrame, offset: location)
            lastExtensionWasUpward = false; result = .append(rows: rows)
        } else { result = .duplicate }
        if appliedDeltaInsets != .none {
            contentInsets = FixedRegionInsets(top: contentInsets.top + appliedDeltaInsets.top,
                                              bottom: contentInsets.bottom + appliedDeltaInsets.bottom)
        }
        self.activeColumns = matchedColumns
        self.head = workingHead
        self.tail = workingTail
        self.current = Anchor(frame: workingFrame, offset: location)
        failureSince = nil; hasUnmatchedFrame = false
        return result
    }
    private func position(_ result: VerticalMatchResult, relativeTo offset: Int) -> Int? {
        switch result {
        case .unchanged: return offset
        case .translated(let rows): return offset + rows
        case .rejected: return nil
        }
    }
    private mutating func fail(_ reason: MatchResult, at time: Double) -> ScrollTrackingResult {
        hasUnmatchedFrame = true; lastFailure = reason
        if reason == .incompatibleSize { return .paused(reason) }
        if failureSince == nil { failureSince = time }
        return timeout(at: time) ?? .recovering(reason)
    }
    public func timeout(at time: Double) -> ScrollTrackingResult? {
        guard let failureSince, time - failureSince >= recoveryInterval else { return nil }
        return .paused(lastFailure)
    }
}
