import Foundation
import Testing
@testable import EZSwitch

/// 菜单栏与面板共用的读数格式：明确 TPS 单位、近似符号，并区分缺样本与空闲。
@MainActor
@Suite("TPS 前端格式")
struct TPSFormatTests {
    @Test func tpsCarriesExplicitUnitAndKeepsMissingDistinct() {
        #expect(TPSFormat.tps(nil) == "—")
        #expect(TPSFormat.tps(.nan) == "—")
        #expect(TPSFormat.tps(.infinity) == "—")
        #expect(TPSFormat.tps(-1) == "—")
        #expect(TPSFormat.tps(0) == "0 TPS")
        #expect(TPSFormat.tps(12.34) == "12 TPS")
        #expect(TPSFormat.tps(8_300) == "8300 TPS")
    }

    @Test func approximateTPSKeepsApproximationAndMissing() {
        #expect(TPSFormat.approximateTPS(nil) == "—")
        #expect(TPSFormat.approximateTPS(.nan) == "—")
        #expect(TPSFormat.approximateTPS(-1) == "—")
        #expect(TPSFormat.approximateTPS(0) == "0 TPS")
        #expect(TPSFormat.approximateTPS(0.01) == "<1 TPS")
        #expect(TPSFormat.approximateTPS(12.34) == "≈12 TPS")
        #expect(TPSFormat.approximateTPS(8_300) == "≈8300 TPS")
        #expect(!TPSFormat.approximateTPS(8_300).contains("TPM"))
        #expect(!TPSFormat.approximateTPS(8_300).contains("Token/s"))
    }

    @Test func tokenCountsUseTokenUnitInsteadOfTPM() {
        #expect(TPSFormat.tokens(nil) == "—")
        #expect(TPSFormat.tokens(.nan) == "—")
        #expect(TPSFormat.tokens(-1) == "—")
        #expect(TPSFormat.tokens(0) == "0 Token")
        #expect(TPSFormat.tokens(1_234) == "1.2k Token")
        #expect(!TPSFormat.tokens(1_234).contains("TPM"))
    }

    @Test func compactDigitsAndMonitoringDestinations() {
        #expect(TPSPopover.destinations == [.activity, .usage, .performance, .quota])
        #expect(TPSPopover.symbol(for: .quota) == "chart.pie")
        #expect(TPSFormat.integerRate(123.5) == "124")
        #expect(TPSFormat.integerRate(9999) == "9999")
        #expect(TPSFormat.integerRate(10_000) == "10k")
        #expect(TPSFormat.integerRate(nil) == "—")
        #expect(TPSFormat.integerRate(.infinity) == "—")
    }

    @Test func countsShowMissingSeparatelyFromIdle() {
        #expect(TPSFormat.count(nil) == "—")
        #expect(TPSFormat.count(-1) == "—")
        #expect(TPSFormat.count(0) == "0")
        #expect(TPSFormat.count(3) == "3")
    }

    @Test func indicatorLabelUsesClearTermsAndCarriesUnit() {
        #expect(TPSExtension.indicatorLabel(concurrency: "—", output: TPSFormat.approximateTPS(nil))
                == "生成中/总并发 —\n预估 TPS —")
        let label = TPSExtension.indicatorLabel(concurrency: "1/3", output: TPSFormat.integerRate(12.34))
        #expect(label == "生成中/总并发 1/3\n预估 TPS 12")
        #expect(!label.contains("TPM"))
        #expect(!label.contains("上行"))
        #expect(!label.contains("下行"))
    }

    @Test func countsOnlyGenerationInNumerator() {
        let mirror = TPSMirror(source: CoreLiveMirror())
        var frame = CoreLiveThroughput(concurrent: 0, rolling: nil, samples: [], historyError: false)
        mirror.apply(frame)
        #expect(mirror.concurrencyText == "0/0")
        frame.concurrent = 5
        mirror.apply(frame)
        #expect(mirror.concurrencyText == "—/5")
        frame.estimate = .init(outputTPS: nil, generating: 2, waiting: 2, stalled: 1, unrated: 1)
        mirror.apply(frame)
        #expect(mirror.concurrencyText == "2/5")
        #expect(mirror.estimatedTPSIndicator == "—")
    }
}
