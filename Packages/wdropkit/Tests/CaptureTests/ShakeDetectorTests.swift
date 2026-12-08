import CoreGraphics
import Foundation
import Testing

@testable import Capture

struct ShakeDetectorTests {
    /// 按固定的采样间隔，沿给定的折返点生成鼠标位置。
    private static func samples(
        through points: [CGFloat], strokeDuration: TimeInterval, interval: TimeInterval = 0.008
    ) -> [(x: CGFloat, time: TimeInterval)] {
        var result: [(CGFloat, TimeInterval)] = [(points[0], 0)]
        var time: TimeInterval = 0
        for (from, to) in zip(points, points.dropFirst()) {
            let steps = max(1, Int(strokeDuration / interval))
            for step in 1...steps {
                time += interval
                result.append((from + (to - from) * CGFloat(step) / CGFloat(steps), time))
            }
        }
        return result
    }

    /// 返回第一次检测到晃动时的序号，没有检测到时返回 nil。
    private static func firstShake(
        in samples: [(x: CGFloat, time: TimeInterval)], detector: inout ShakeDetector
    ) -> Int? {
        samples.firstIndex { detector.add(x: $0.x, time: $0.time) }
    }

    @Test func detectsQuickShake() {
        var detector = ShakeDetector()
        // 左右各 60 pt，每段 0.1 s
        let samples = Self.samples(through: [0, 60, 0, 60, 0, 60], strokeDuration: 0.1)
        #expect(Self.firstShake(in: samples, detector: &detector) != nil)
    }

    @Test func ignoresSlowBackAndForth() {
        var detector = ShakeDetector()
        // 每段 0.3 s：0.5 s 内最多折返 2 次
        let samples = Self.samples(through: [0, 60, 0, 60, 0, 60, 0], strokeDuration: 0.3)
        #expect(Self.firstShake(in: samples, detector: &detector) == nil)
    }

    @Test func ignoresSmallAmplitude() {
        var detector = ShakeDetector()
        let samples = Self.samples(through: [0, 30, 0, 30, 0, 30, 0], strokeDuration: 0.06)
        #expect(Self.firstShake(in: samples, detector: &detector) == nil)
        #expect(detector.lastReversal?.stroke == 30)
    }

    @Test func ignoresStraightDrag() {
        var detector = ShakeDetector()
        let samples = Self.samples(through: [0, 800, 600], strokeDuration: 0.3)
        #expect(Self.firstShake(in: samples, detector: &detector) == nil)
    }

    @Test func toleratesJitterWithinStroke() {
        var detector = ShakeDetector()
        // 每段中途往回抖 5 pt，不应拆成短段
        let samples = Self.samples(
            through: [0, 30, 25, 60, 30, 35, 0, 30, 25, 60, 0], strokeDuration: 0.03)
        #expect(Self.firstShake(in: samples, detector: &detector) != nil)
    }

    @Test func resetsAfterShake() {
        var detector = ShakeDetector()
        let samples = Self.samples(through: [0, 60, 0, 60, 0, 60], strokeDuration: 0.1)
        #expect(Self.firstShake(in: samples, detector: &detector) != nil)
        #expect(detector.turns.isEmpty)
    }

    @Test func resetClearsState() {
        var detector = ShakeDetector()
        let first = Self.samples(through: [0, 60, 0], strokeDuration: 0.1)
        _ = Self.firstShake(in: first, detector: &detector)
        #expect(detector.turns.count == 1)
        detector.reset()
        #expect(detector.turns.isEmpty)
        #expect(detector.lastReversal == nil)
    }
}
