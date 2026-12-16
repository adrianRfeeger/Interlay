import Foundation

nonisolated struct DisplayStreamStatistics: Sendable {
    let sentFPS: Double
    let megabitsPerSecond: Double
    let streamDrops: Int
    let backpressureDrops: Int
    let receiverFPS: Double?
    let receiverGapMilliseconds: Int?
    let receiverDrops: Int?
}

nonisolated struct DisplayBitrateRecovery {
    private var pressuredSamples = 0
    private var clearSamples = 0

    mutating func nextTarget(current: Int, ceiling: Int, statistics: DisplayStreamStatistics) -> Int {
        let floor = min(ceiling, max(4, ceiling / 3))
        if statistics.backpressureDrops >= 2 {
            pressuredSamples += 1
            clearSamples = 0
            if pressuredSamples >= 3 {
                pressuredSamples = 0
                return max(floor, current - max(2, current / 4))
            }
        } else {
            pressuredSamples = 0
            // A static desktop is not a useful bandwidth probe.
            if statistics.backpressureDrops == 0 && statistics.sentFPS >= 20 {
                clearSamples += 1
                if clearSamples >= 8 {
                    clearSamples = 0
                    return min(ceiling, current + 2)
                }
            } else {
                clearSamples = 0
            }
        }
        return current
    }
}
