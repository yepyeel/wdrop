import SwiftUI

extension View {
    /// 报告视图在窗口中的位置（左上角为原点）：出现时报告一次，之后位置每次变化都报告。
    /// `token` 变化时，位置没变也重新报告，用于接收方清空过记录、而视图被复用的情况。
    ///
    /// 不用 `onGeometryChange`：macOS 26 上，`LazyHStack` 一次换掉整批内容并滚动定位后，
    /// 新出现的视图可能一直收不到第一次回调，接收方就不知道它在哪里。
    func onGlobalFrameChange(token: Int = 0, perform action: @escaping (CGRect) -> Void) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear
                    .onChange(of: GlobalFrameReport(frame: proxy.frame(in: .global), token: token), initial: true) {
                        _, report in
                        action(report.frame)
                    }
            }
        }
    }
}

private struct GlobalFrameReport: Equatable {
    let frame: CGRect
    let token: Int
}
