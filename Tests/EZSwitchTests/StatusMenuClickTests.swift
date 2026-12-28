import Testing
import SwiftUI
@testable import EZSwitch

struct StatusMenuClickTests {
    @Test func closingPressReplayedAfterDismissal() {
        var state = StatusMenuClickState()
        #expect(state.press(at: 1) == .pass)
        state.opened()
        state.closed(at: 2.003)
        #expect(state.press(at: 2) == .consume)
        #expect(state.press(at: 2) == .consume)
        #expect(state.press(at: 2.004) == .pass)
    }

    @Test func secondClickWhileOpenClosesAndThirdReopens() {
        var state = StatusMenuClickState()
        state.opened()
        #expect(state.press(at: 4) == .cancel)
        state.closed(at: 4.001)
        #expect(state.press(at: 4) == .consume)
        #expect(state.press(at: 4.002) == .pass)
        state.opened()
        #expect(state.press(at: 5) == .cancel)
    }

    @Test func escapeOutsideClickAndSelectionDoNotBlockNextPress() {
        var state = StatusMenuClickState()
        for n in 1...3 {
            state.opened()
            state.closed(at: Double(n))
            #expect(state.press(at: Double(n) + 0.001) == .pass)
        }
    }

    @Test func longNamesTruncateByDisplayWidthAndShortOnesStayWhole() {
        #expect(MenuPresentation.truncated("openai · gpt-5", limit: 20) == "openai · gpt-5")
        #expect(MenuPresentation.truncated("abcdefghij", limit: 6) == "abc…ij")
        #expect(MenuPresentation.truncated("abcdefghij", limit: 6, edge: .end) == "abcde…")
        // 中文占两列：总宽恰为 9，头尾各留 2 个字。
        let cjk = MenuPresentation.truncated("你好世界你好世界", limit: 9)
        #expect(cjk == "你好…世界")
        #expect(MenuPresentation.columns(of: cjk) == 9)
        // 多行错误压成单行。
        #expect(MenuPresentation.truncated("first\n  second \n", limit: 40) == "first second")
    }

    @Test func statusTextUsesLocalRunningAndConnectConnected() {
        #expect(MenuPresentation.statusText(failed: false, running: true, mode: .local) == "运行中")
        #expect(MenuPresentation.statusText(failed: false, running: false, mode: .local) == "未运行")
        #expect(MenuPresentation.statusText(failed: false, running: true, mode: .connect) == "已连接")
        #expect(MenuPresentation.statusText(failed: false, running: false, mode: .connect) == "未连接")
        // 异常在两种模式下都是同一个独立用语，不与正常的未运行 / 未连接混淆。
        for mode in CoreMode.allCases {
            #expect(MenuPresentation.statusText(failed: true, running: false, mode: mode) == "启动失败")
        }
        #expect(MenuPresentation.accessibilityLabel(failed: false, running: true, updateVersion: nil, mode: .connect)
                .hasSuffix("，已连接"))
        #expect(MenuPresentation.accessibilityLabel(failed: false, running: true, updateVersion: "2.1.0", mode: .local)
                .hasSuffix("，运行中，新版本 2.1.0 可用"))
    }
}
