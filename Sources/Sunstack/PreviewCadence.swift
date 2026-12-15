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
            // Short repeats are common during animations. Ease into idle polling.
            if !recentlyInteracted {
                if unchangedFrames >= maximumUnchangedFrames { return .milliseconds(1500) }
                if unchangedFrames >= 9 { return .seconds(1) }
                if unchangedFrames >= 6 { return .milliseconds(400) }
                if isStatic { return .milliseconds(100) }
            }
            // Include capture and comparison in the frame budget, even on slow devices.
            return max(.milliseconds(4), .milliseconds(33) - work)
        }
    }
}
