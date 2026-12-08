import CoreGraphics
import Foundation

/// SH-03：根据拖拽中鼠标的水平位置判断用户是否在晃动。
///
/// 只看水平方向。每次折返时检查刚结束的这一段移动有多长：达到幅度的折返在时间窗口内累计到指定次数，
/// 就算一次晃动。纯计算，不依赖事件来源，方便测试。
public struct ShakeDetector: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// 时间窗口内至少折返几次。
        public var minimumTurns: Int
        /// 每一段移动至少多长才算数（pt）。
        public var minimumStroke: CGFloat
        /// 时间窗口（秒）。
        public var window: TimeInterval

        public init(minimumTurns: Int, minimumStroke: CGFloat, window: TimeInterval) {
            self.minimumTurns = minimumTurns
            self.minimumStroke = minimumStroke
            self.window = window
        }

        /// PRD-01 §4：0.5 s 内水平往返 ≥ 3 次、幅度 ≥ 40 pt。灵敏度的低 / 高档在设置中加入。
        public static let medium = Configuration(minimumTurns: 3, minimumStroke: 40, window: 0.5)
    }

    /// 一次达到幅度的折返。
    public struct Turn: Sendable, Equatable {
        /// 折返前这一段移动的长度（pt）。
        public let stroke: CGFloat
        public let time: TimeInterval
    }

    /// 往回移动多少才算折返，过滤手的轻微抖动；否则一段长的移动会被抖动拆成几段短的。
    static let reversalTolerance: CGFloat = 10

    public var configuration: Configuration
    /// 时间窗口内累计的折返，最新的在最后。
    public private(set) var turns: [Turn] = []
    /// 最近一次折返，不论幅度是否达到要求。调整灵敏度时用来观察实际的晃动。
    public private(set) var lastReversal: Turn?

    private var strokeStart: CGFloat?
    private var extreme: CGFloat = 0
    /// 当前移动方向：1 向右，-1 向左，0 还没有确定。
    private var direction: CGFloat = 0

    public init(configuration: Configuration = .medium) {
        self.configuration = configuration
    }

    /// 输入一个新的位置，返回是否构成一次晃动。检测到晃动后重新开始计数。
    public mutating func add(x: CGFloat, time: TimeInterval) -> Bool {
        guard let start = strokeStart else {
            strokeStart = x
            extreme = x
            return false
        }
        if direction == 0 {
            if abs(x - start) >= Self.reversalTolerance {
                direction = x > start ? 1 : -1
                extreme = x
            }
            return false
        }
        let delta = x - extreme
        if delta * direction >= 0 {
            extreme = x
            return false
        }
        guard abs(delta) >= Self.reversalTolerance else { return false }

        let turn = Turn(stroke: abs(extreme - start), time: time)
        lastReversal = turn
        strokeStart = extreme
        extreme = x
        direction = -direction
        turns.removeAll { time - $0.time > configuration.window }
        guard turn.stroke >= configuration.minimumStroke else { return false }
        turns.append(turn)
        guard turns.count >= configuration.minimumTurns else { return false }
        turns.removeAll()
        return true
    }

    public mutating func reset() {
        turns.removeAll()
        lastReversal = nil
        strokeStart = nil
        direction = 0
    }
}
