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
        #expect(TPSFormat.tps(12.34) == "12.3 TPS")
        #expect(TPSFormat.tps(8_300) == "8.3k TPS")
    }

    @Test func approximateTPSKeepsApproximationAndMissing() {
        #expect(TPSFormat.approximateTPS(nil) == "—")
        #expect(TPSFormat.approximateTPS(.nan) == "—")
        #expect(TPSFormat.approximateTPS(-1) == "—")
        #expect(TPSFormat.approximateTPS(0) == "0 TPS")
        #expect(TPSFormat.approximateTPS(0.01) == "<0.1 TPS")
        #expect(TPSFormat.approximateTPS(12.34) == "≈12.3 TPS")
        #expect(TPSFormat.approximateTPS(8_300) == "≈8.3k TPS")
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

    @Test func countsShowMissingSeparatelyFromIdle() {
        #expect(TPSFormat.count(nil) == "—")
        #expect(TPSFormat.count(-1) == "—")
        #expect(TPSFormat.count(0) == "0")
        #expect(TPSFormat.count(3) == "3")
    }

    @Test func indicatorLabelUsesClearTermsAndCarriesUnit() {
        #expect(TPSExtension.indicatorLabel(concurrency: "—", output: TPSFormat.approximateTPS(nil))
                == "并发请求 — 个\n预估输出速度 —")
        let label = TPSExtension.indicatorLabel(concurrency: "3", output: TPSFormat.approximateTPS(12.34))
        #expect(label == "并发请求 3 个\n预估输出速度 ≈12.3 TPS")
        #expect(!label.contains("TPM"))
        #expect(!label.contains("上行"))
        #expect(!label.contains("下行"))
    }
}
