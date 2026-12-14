import Foundation

enum PreviewCadence {
    enum Mode: Equatable {
        case hidden, visible, key, lowRefresh
    }

    static let staticFrameThreshold = 3
    static let maximumUnchangedFrames = 12
    static let inputBoost: Duration = .seconds(1)

    static func delay(mode: Mode, unchangedFrames: Int, recentlyInteracted: Bool, work: Duration) -> Duration? {
        let isStatic = unchangedFrames >= staticFrameThreshold
        switch mode {
        case .hidden:
            return nil
        case .visible:
            return .milliseconds(isStatic ? 1_400 : 850)
        case .lowRefresh:
            return .milliseconds(isStatic ? 1_600 : 850)
        case .key:
            if isStatic && !recentlyInteracted {
                if unchangedFrames >= maximumUnchangedFrames { return .milliseconds(1500) }
                if unchangedFrames >= 6 { return .seconds(1) }
                return .milliseconds(750)
            }
            // Target a start-to-start interval. Keep a small yield after slower captures.
            return max(.milliseconds(15), .milliseconds(105) - work)
        }
    }
}
