import Foundation
import simd

// 将连续握姿转换为相对转角，按实际发送间隔输出整数鼠标位移。
struct GamePointerMotion {
    static let maxSpeed = 2160.0
    static let maxSensitivity = 8.0
    static let maxEventDegrees = 7.2
    static let sendInterval = 0.0025
    static let maxSampleGap = 0.2

    private let eventLimit: Double
    private var previous: MotionFrame?
    private var sendReference: Double?
    private(set) var pending = SIMD2<Double>.zero

    init(maxEventDegrees: Double = Self.maxEventDegrees) {
        eventLimit = maxEventDegrees
    }

    mutating func reset() {
        previous = nil
        sendReference = nil
        pending = .zero
    }

    mutating func ingest(pose: Pose, stamp: Double, gripCenter: Pose, right: SIMD3<Double>, up: SIMD3<Double>,
                         sensitivity: Double) {
        let lengthSquared = pose.dot(pose)
        guard stamp.isFinite, lengthSquared.isFinite, lengthSquared > 1e-12 else {
            reset()
            return
        }
        let sample = MotionFrame(t: stamp, pose: pose)
        guard let previous else {
            self.previous = sample
            return
        }
        let dt = stamp - previous.t
        guard dt > 0 else { return }
        if dt > Self.maxSampleGap {
            reset()
            self.previous = sample
            return
        }
        self.previous = sample

        let rightLength = simd_length(right)
        guard rightLength.isFinite, rightLength > 1e-8, sensitivity.isFinite, sensitivity > 0 else { return }
        let horizontal = right / rightLength
        let orthogonalUp = up - horizontal * simd_dot(up, horizontal)
        let upLength = simd_length(orthogonalUp)
        guard upLength.isFinite, upLength > 1e-8 else { return }
        let vertical = orthogonalUp / upLength
        // The calibrated gesture axes stay fixed as the case turns, including across a pause.
        let worldDelta = pose.multiplied(by: previous.pose.inverse)
        let referenceDelta = gripCenter.inverse.multiplied(by: worldDelta).multiplied(by: gripCenter)
        let rotation = referenceDelta.rotation(from: Pose(w: 1, x: 0, y: 0, z: 0))
        let vector = SIMD3(rotation.x, rotation.y, rotation.z) * (180 / Double.pi)
        let delta = SIMD2(simd_dot(vector, horizontal), -simd_dot(vector, vertical))
        guard simd_length(delta) >= 0.5 * dt else { return }
        enqueue(delta * min(sensitivity, Self.maxSensitivity))
    }

    mutating func enqueue(_ delta: SIMD2<Double>) {
        let combined = pending + delta
        guard combined.x.isFinite, combined.y.isFinite else { return }
        pending = combined
    }

    func hasSendableMotion(countsPerDegree: Double) -> Bool {
        guard countsPerDegree.isFinite, countsPerDegree > 0 else { return false }
        return (max(abs(pending.x), abs(pending.y)) * countsPerDegree).nextUp >= 1
    }

    mutating func nextEvent(now: Double, speed: Double, countsPerDegree: Double) -> SIMD2<Int64>? {
        guard now.isFinite, speed.isFinite, speed > 0, hasSendableMotion(countsPerDegree: countsPerDegree) else {
            sendReference = nil
            return nil
        }
        guard let reference = sendReference, now >= reference else {
            sendReference = now
            return nil
        }
        let budget = min(eventLimit, min(speed, Self.maxSpeed) * (now - reference))
        guard (budget * countsPerDegree).nextUp >= 1 else { return nil }
        let length = hypot(pending.x, pending.y)
        let candidate = pending * min(1, budget / length) * countsPerDegree
        guard let dx = Self.wholeCounts(candidate.x), let dy = Self.wholeCounts(candidate.y) else { return nil }
        if dx != 0 || dy != 0 { return SIMD2(dx, dy) }

        // 斜向转角量化后可能两轴都不足一格，此时先发余额较大的那一轴。
        if abs(pending.x) >= abs(pending.y) {
            return SIMD2(pending.x > 0 ? 1 : -1, 0)
        }
        return SIMD2(0, pending.y > 0 ? 1 : -1)
    }

    mutating func commit(_ event: SIMD2<Int64>, now: Double, countsPerDegree: Double) {
        pending -= SIMD2(Double(event.x), Double(event.y)) / countsPerDegree
        sendReference = hasSendableMotion(countsPerDegree: countsPerDegree) ? now : nil
    }

    private static func wholeCounts(_ value: Double) -> Int64? {
        // 允许最后一位的浮点误差，避免精确到一格时无意义地多等一轮。
        let magnitude = abs(value).nextUp.rounded(.down)
        return Int64(exactly: value < 0 ? -magnitude : magnitude)
    }
}

func runGamePointerMotionChecks() throws {
    func fail(_ reason: String) -> Error { LessonError.message("Game pointer motion: \(reason)") }
    func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-8 }

    var motion = GamePointerMotion(maxEventDegrees: 28.8)
    motion.enqueue(SIMD2(40, 0))
    guard motion.nextEvent(now: 0, speed: 720, countsPerDegree: 10) == nil,
          let first = motion.nextEvent(now: 0.04, speed: 720, countsPerDegree: 10),
          first == SIMD2(288, 0), near(motion.pending.x, 40) else {
        throw fail("a 40° turn should propose only 28.8°, preserving the balance until submission")
    }
    motion.commit(first, now: 0.04, countsPerDegree: 10)
    guard near(motion.pending.x, 11.2) else { throw fail("the first event must leave 11.2° pending") }
    var reversing = motion
    guard let remainder = motion.nextEvent(now: 0.08, speed: 720, countsPerDegree: 10),
          remainder == SIMD2(112, 0) else { throw fail("pending motion should drain without new samples") }
    motion.commit(remainder, now: 0.08, countsPerDegree: 10)
    guard !motion.hasSendableMotion(countsPerDegree: 10) else { throw fail("drained motion must stop producing events") }
    reversing.enqueue(SIMD2(-15, 0))
    guard near(reversing.pending.x, -3.8),
          reversing.nextEvent(now: 0.08, speed: 720, countsPerDegree: 10) == SIMD2(-38, 0) else {
        throw fail("reverse movement must cancel the signed balance before changing direction")
    }

    motion = GamePointerMotion()
    motion.enqueue(SIMD2(20, 20))
    _ = motion.nextEvent(now: 0, speed: 720, countsPerDegree: 10)
    guard let diagonal = motion.nextEvent(now: 1, speed: 720, countsPerDegree: 10),
          diagonal == SIMD2(50, 50), hypot(Double(diagonal.x), Double(diagonal.y)) <= 72 else {
        throw fail("a late diagonal event must still obey the combined 7.2° limit")
    }

    motion = GamePointerMotion(maxEventDegrees: 1.1)
    motion.enqueue(SIMD2(3, 3))
    _ = motion.nextEvent(now: 0, speed: 720, countsPerDegree: 1)
    guard let x = motion.nextEvent(now: 0.01, speed: 720, countsPerDegree: 1), x == SIMD2(1, 0) else {
        throw fail("quantization must make progress when the budget holds a single diagonal count")
    }
    motion.commit(x, now: 0.01, countsPerDegree: 1)
    guard motion.nextEvent(now: 0.02, speed: 720, countsPerDegree: 1) == SIMD2(0, 1) else {
        throw fail("the quantized diagonal must preserve the other axis")
    }

    motion = GamePointerMotion()
    motion.enqueue(SIMD2(0.09, 0))
    guard motion.nextEvent(now: 1, speed: 0.1, countsPerDegree: 10) == nil else {
        throw fail("a sub-count remainder must be kept without emitting")
    }
    motion.enqueue(SIMD2(0.06, 0))
    guard motion.nextEvent(now: 10, speed: 0.1, countsPerDegree: 10) == nil,
          motion.nextEvent(now: 10.99, speed: 0.1, countsPerDegree: 10) == nil,
          let small = motion.nextEvent(now: 11, speed: 0.1, countsPerDegree: 10),
          small == SIMD2(1, 0) else {
        throw fail("slow output must wait for one full count without borrowing idle time")
    }
    motion.commit(small, now: 11, countsPerDegree: 10)
    guard near(motion.pending.x, 0.05) else { throw fail("quantization must preserve its fractional remainder") }

    motion = GamePointerMotion()
    motion.enqueue(SIMD2(300, 0))
    _ = motion.nextEvent(now: 0, speed: GamePointerMotion.maxSpeed, countsPerDegree: 10)
    var sent = 0.0
    for tick in 1...40 {
        let now = Double(tick) * GamePointerMotion.sendInterval
        guard let event = motion.nextEvent(now: now, speed: GamePointerMotion.maxSpeed, countsPerDegree: 10),
              event.x > 0, event.x <= 54, event.y == 0 else {
            throw fail("the faster sender must stay within its actual elapsed-time allowance")
        }
        motion.commit(event, now: now, countsPerDegree: 10)
        sent += Double(event.x) / 10
    }
    guard (210...216.000001).contains(sent), near(motion.pending.x, 300 - sent),
          motion.nextEvent(now: 0.2, speed: GamePointerMotion.maxSpeed, countsPerDegree: 10) == SIMD2(72, 0) else {
        throw fail("a queued turn should approach 2160°/s and still cap a late event at 7.2°")
    }

    let right = SIMD3<Double>(1, 0, 0)
    let up = SIMD3<Double>(0.2, 2, 0)
    let center = Pose(w: 1, x: 0, y: 0, z: 0)
    func pose(turn: Double, axis: SIMD3<Double>) -> Pose {
        let angle = turn * .pi / 360
        let part = axis * sin(angle)
        return Pose(w: cos(angle), x: part.x, y: part.y, z: part.z)
    }
    motion = GamePointerMotion()
    for i in 0...72 {
        let sample = pose(turn: Double(i) * 5, axis: SIMD3(0, 1, 0))
        motion.ingest(pose: sample, stamp: Double(i) * 0.01, gripCenter: center, right: right, up: up, sensitivity: 1)
    }
    guard near(motion.pending.x, 0), near(motion.pending.y, -360) else {
        throw fail("a full turn through the vertical poles must preserve direction and stay on the pitch axis")
    }

    let pitchAxis = SIMD3<Double>(0, 1, 0)
    let rollAxis = SIMD3<Double>(0, 0, 1)
    for turnAxis in [right, rollAxis] {
        for angle in [0.0, 90, 179, 180, 181, 270, 360] {
            for pitch in [-5.0, 5] {
                var flipped = GamePointerMotion()
                let turned = pose(turn: angle, axis: turnAxis)
                flipped.ingest(pose: center, stamp: 0, gripCenter: center, right: right, up: up, sensitivity: 1)
                flipped.ingest(pose: turned, stamp: 0.01, gripCenter: center, right: right, up: up, sensitivity: 1)
                let before = flipped.pending
                let pitched = pose(turn: pitch, axis: pitchAxis).multiplied(by: turned)
                flipped.ingest(pose: pitched, stamp: 0.02, gripCenter: center, right: right, up: up, sensitivity: 1)
                let change = flipped.pending - before
                guard near(change.x, 0), near(change.y, -pitch) else {
                    throw fail("the same pitch gesture must keep its direction and axis after turning or rolling the case")
                }
            }
        }
    }

    var resumed = GamePointerMotion()
    let calibrated = pose(turn: 37, axis: rollAxis)
    let flip = pose(turn: 180, axis: rollAxis)
    let flipped = calibrated.multiplied(by: flip)
    let pitched = calibrated.multiplied(by: pose(turn: 5, axis: pitchAxis)).multiplied(by: flip)
    resumed.ingest(pose: calibrated, stamp: 0, gripCenter: calibrated, right: right, up: up, sensitivity: 1)
    resumed.ingest(pose: flipped, stamp: 0.3, gripCenter: calibrated, right: right, up: up, sensitivity: 1)
    guard resumed.pending == .zero else { throw fail("a sampling gap must rebase without emitting a turn") }
    resumed.ingest(pose: pitched, stamp: 0.31, gripCenter: calibrated, right: right, up: up, sensitivity: 1)
    guard near(resumed.pending.x, 0), near(resumed.pending.y, -5) else {
        throw fail("resuming upside down must keep the calibrated pitch direction")
    }

    motion.ingest(pose: pose(turn: 180, axis: right), stamp: 1, gripCenter: center, right: right, up: up, sensitivity: 0.5)
    guard motion.pending == .zero else { throw fail("an interrupted pose stream must drop queued motion and rebase") }
    motion.ingest(pose: pose(turn: 180.01, axis: right), stamp: 1.1, gripCenter: center, right: right, up: up, sensitivity: 0.5)
    guard motion.pending == .zero else { throw fail("stillness drift must not accumulate") }
    motion.ingest(pose: pose(turn: 190.01, axis: right), stamp: 1.2, gripCenter: center, right: right, up: up, sensitivity: 0.5)
    guard near(motion.pending.x, 5), near(motion.pending.y, 0) else {
        throw fail("the slider must scale new movement without introducing cross-axis motion")
    }
    motion.reset()
    motion.ingest(pose: center, stamp: 0, gripCenter: center, right: right, up: up, sensitivity: 3)
    motion.ingest(pose: pose(turn: 10, axis: right), stamp: 0.01, gripCenter: center, right: right, up: up, sensitivity: 3)
    guard near(motion.pending.x, 30), near(motion.pending.y, 0),
          motion.nextEvent(now: 0, speed: 720, countsPerDegree: 10) == nil,
          motion.nextEvent(now: 0.005, speed: 720, countsPerDegree: 10) == SIMD2(36, 0),
          motion.nextEvent(now: 1, speed: 720, countsPerDegree: 10) == SIMD2(72, 0) else {
        throw fail("threefold sensitivity must triple queued motion while preserving both output limits")
    }
    motion.reset()
    guard motion.pending == .zero,
          motion.nextEvent(now: 20, speed: 720, countsPerDegree: 10) == nil else {
        throw fail("a reset must discard timing and queued movement")
    }
    print("PASS: game pointer rotation, pitch direction after a flip, pitch wrapping, signed backlog, 2160°/s send limit, fractional counts and reset")
}
