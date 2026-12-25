import Foundation

/// A hold without a horizontal drag is still a space tap. Cursor motion is
/// explicitly armed by both time and displacement, and never emits a space.
struct SpaceHoldTracker {
    private var beganAt: TimeInterval?
    private var originX = 0.0
    private var anchorX = 0.0
    private(set) var movingCursor = false
    let holdThreshold: TimeInterval = 0.32
    let activationDistance = 7.0
    let stepWidth = 6.0

    mutating func begin(time: TimeInterval, x: Double) {
        beganAt = time; originX = x; anchorX = x; movingCursor = false
    }

    mutating func move(time: TimeInterval, x: Double) -> Int {
        guard let beganAt = beganAt else { return 0 }
        if !movingCursor {
            guard time - beganAt >= holdThreshold, abs(x - originX) >= activationDistance else { return 0 }
            movingCursor = true
        }
        let steps = Int((x - anchorX) / stepWidth)
        anchorX += Double(steps) * stepWidth
        return steps
    }

    struct Finish: Equatable { let offset: Int; let insertSpace: Bool }
    mutating func finish(time: TimeInterval, x: Double, inside: Bool) -> Finish {
        guard beganAt != nil else { return Finish(offset: 0, insertSpace: false) }
        let step = move(time: time, x: x)
        let insert = inside && !movingCursor
        cancel()
        return Finish(offset: step, insertSpace: insert)
    }

    mutating func cancel() { beganAt = nil; movingCursor = false }
}

/// Idle gates keep expensive non-input work out of active key bursts.
enum KeyboardIdlePolicy {
    static let quietInterval: TimeInterval = 0.22
    static func mayRunMaintenance(now: TimeInterval, lastInput: TimeInterval,
                                  repeatingDelete: Bool, cursorDragging: Bool) -> Bool {
        !repeatingDelete && !cursorDragging && now - lastInput >= quietInterval
    }
}
