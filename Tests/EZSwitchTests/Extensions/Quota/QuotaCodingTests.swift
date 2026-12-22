import Foundation
import Testing
@testable import EZSwitch

@Suite("Coding Plan quota")
struct QuotaCodingTests {
    private func payload(_ json: String) -> Data {
        Data(json.utf8)
    }

    private func expectClose(
        _ actual: Double?,
        _ expected: Double,
        accuracy: Double = 1e-9,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let actual else {
            Issue.record("expected \(expected), got nil", sourceLocation: sourceLocation)
            return
        }
        #expect(abs(actual - expected) <= accuracy, sourceLocation: sourceLocation)
    }

    private func expectDate(
        _ actual: Date?,
        _ expected: TimeInterval,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard let actual else {
            Issue.record("expected date \(expected), got nil", sourceLocation: sourceLocation)
            return
        }
        #expect(abs(actual.timeIntervalSince1970 - expected) <= 0.001, sourceLocation: sourceLocation)
    }

    private func expectInvalid(
        _ operation: () throws -> QuotaSummary,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        do {
            _ = try operation()
            Issue.record("invalid response was accepted", sourceLocation: sourceLocation)
        } catch QuotaError.invalidResponse {
            // Errors must stay value-free; never forward an upstream message.
        } catch {
            Issue.record("unexpected error type", sourceLocation: sourceLocation)
        }
    }

    // MARK: - GLM / Z.AI

    @Test func glmCurrentCreditWindowsAndToolPoolUseReportedUsedShares() throws {
        let summary = try QuotaCoding.glm(payload("""
        {
          "code": 200, "msg": "account-message-must-not-leak", "success": true,
          "data": {
            "level": "pro",
            "limits": [
              {"type": "TIME_LIMIT", "unit": 5, "number": 1, "usage": 100,
               "currentValue": 12, "remaining": 88, "percentage": 12, "nextResetTime": 1781345721976},
              {"type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 12000,
               "currentValue": 8789, "remaining": 3211, "percentage": 73, "nextResetTime": 1792150266904},
              {"type": "CREDIT_LIMIT", "unit": 6, "number": 1, "usage": 60000,
               "currentValue": 8400, "remaining": 51600, "percentage": 14, "nextResetTime": 1792637746983}
            ]
          }
        }
        """))

        #expect(summary.plan == "Pro")
        #expect(summary.meters.count == 3)
        #expect(summary.meters.map(\.period) == [.rolling, .weekly, .other])
        #expect(summary.meters.map(\.title) == ["5 小时", "本周", "工具月额度"])
        #expect(summary.meters[0].label == nil && summary.meters[1].label == nil)
        expectClose(summary.meters[0].percent, 73) // used, not the 27% remaining
        expectClose(summary.meters[0].used, 8789)
        expectClose(summary.meters[0].limit, 12000)
        expectDate(summary.meters[0].resetsAt, 1_792_150_266.904)
        expectClose(summary.meters[1].percent, 14)
        expectDate(summary.meters[1].resetsAt, 1_792_637_746.983)
        #expect(summary.meters[2].label == "工具月额度")
        expectClose(summary.meters[2].percent, 12)
        expectClose(summary.meters[2].used, 12)
        expectClose(summary.meters[2].limit, 100)
        expectDate(summary.meters[2].resetsAt, 1_781_345_721.976)
    }

    @Test func glmLegacyTokensAndOptionalFieldsAreHandledWithoutInventingWindows() throws {
        let summary = try QuotaCoding.glm(payload("""
        {
          "code": 200, "msg": "操作成功", "success": true,
          "data": {
            "level": "lite",
            "limits": [
              {"type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 1,
               "nextResetTime": 1778753640304},
              {"type": "TIME_LIMIT", "unit": 5, "number": 1, "usage": 100,
               "currentValue": 0, "remaining": 100, "percentage": 0,
               "nextResetTime": 1781345721976, "usageDetails": [{"modelCode": "private-account"}]},
              {"type": "TOKENS_LIMIT", "unit": 6, "percentage": 14,
               "nextResetTime": 1790909746984},
              {"type": "TOKENS_LIMIT", "unit": 3, "number": 10, "percentage": 99},
              {"type": "TIME_LIMIT", "unit": 3, "number": 5, "percentage": 99}
            ]
          }
        }
        """))

        #expect(summary.plan == "Lite")
        #expect(summary.meters.count == 3)
        expectClose(summary.meters[0].percent, 1)
        expectDate(summary.meters[0].resetsAt, 1_778_753_640.304)
        #expect(summary.meters[0].used == nil && summary.meters[0].limit == nil)
        expectClose(summary.meters[1].percent, 14)
        expectClose(summary.meters[2].percent, 0)
        #expect(summary.meters[2].label == "工具月额度")
        expectClose(summary.meters[2].used, 0)
        expectClose(summary.meters[2].limit, 100)

        let sparse = try QuotaCoding.glm(payload("""
        {"code": 200, "success": true, "data": {"level": "max", "limits": [
          {"type": "CREDIT_LIMIT", "unit": 3, "number": 5, "percentage": 0}
        ]}}
        """))
        #expect(sparse.plan == "Max")
        #expect(sparse.meters.count == 1)
        expectClose(sparse.meters[0].percent, 0)
        #expect(sparse.meters[0].resetsAt == nil && sparse.meters[0].used == nil)

        let empty = try QuotaCoding.glm(payload(#"{"code":200,"success":true,"data":{"level":"max","limits":[]}}"#))
        #expect(empty.plan == "Max" && empty.meters.isEmpty)
    }

    @Test func glmPrefersCreditDuplicatesAndNeverEchoesUnknownPlanText() throws {
        let summary = try QuotaCoding.glm(payload("""
        {"code": 200, "success": true, "data": {"level": "account-secret", "limits": [
          {"type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 10, "nextResetTime": 1778753640304},
          {"type": "CREDIT_LIMIT", "unit": 3, "number": 5, "usage": 12000, "currentValue": 8789,
           "percentage": 73, "nextResetTime": 1792150266904},
          {"type": "CREDIT_LIMIT", "unit": 3, "number": 5, "percentage": 0}
        ]}}
        """))

        #expect(summary.plan == nil)
        #expect(summary.meters.count == 1)
        expectClose(summary.meters[0].percent, 73)
        #expect(summary.meters[0].period == .rolling)
    }

    @Test func glmResetTimestampsAreMillisecondsAndBounded() throws {
        let summary = try QuotaCoding.glm(payload("""
        {"code": 200, "success": true, "data": {"level": "pro", "limits": [
          {"type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 30,
           "nextResetTime": 253402300799000},
          {"type": "TOKENS_LIMIT", "unit": 6, "number": 1, "percentage": 40,
           "nextResetTime": 253402300799001}
        ]}}
        """))

        expectDate(summary.meters[0].resetsAt, 253_402_300_799)
        #expect(summary.meters[1].resetsAt == nil)
    }

    @Test func glmRejectsMalformedErrorsAndUnrecognizedQuotaFields() {
        let bodies = [
            "", "upstream account secret", "[]",
            #"{"success":false,"code":200,"message":"secret","data":{"level":"pro","limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":1}]}}"#,
            #"{"success":true,"code":1001,"data":{"level":"pro","limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":1}]}}"#,
            #"{"success":true,"code":200,"data":{}}"#,
            #"{"success":true,"code":200,"data":{"level":"pro","limits":{}}}"#,
            #"{"success":true,"code":200,"data":{"level":"pro","limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5}]}}"#,
            #"{"success":true,"code":200,"data":{"level":"pro","limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":101}]}}"#,
            #"{"success":true,"code":200,"data":{"level":"pro","limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":-1}]}}"#,
            #"{"success":true,"code":200,"data":{"level":"pro","limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":"secret"}]}}"#,
            #"{"success":true,"code":200,"data":{"level":"pro","limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":true}]}}"#,
            #"{"success":true,"code":200,"data":{"level":"pro","limits":[{"type":"CREDIT_LIMIT","unit":3,"number":5,"percentage":73,"currentValue":-1}]}}"#,
            #"{"success":true,"code":200,"data":{"level":"unknown","limits":[{"type":"FUTURE_LIMIT","unit":3,"percentage":1}]}}"#,
        ]
        for body in bodies {
            expectInvalid { try QuotaCoding.glm(payload(body)) }
        }
    }

    // MARK: - Kimi Coding

    @Test func kimiCurrentUsagesWinOverLegacyCountsAndKeepMonthlyPoolsSeparate() throws {
        let summary = try QuotaCoding.kimi(payload("""
        {
          "limits": [
            {"window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"},
             "detail": {"limit": "100", "used": "57", "remaining": "43",
                        "resetTime": "2026-09-23T04:08:05.435444Z"}}
          ],
          "usages": {
            "limit_5h": {"used_ratio": 0.405, "reset_time": "2026-09-23T04:08:05Z"},
            "limit_month_total": {"used_ratio": 0.6564, "reset_time": "2026-11-26T00:00:00Z"},
            "limit_month_code": {"used_ratio": 0.6252, "reset_time": "2026-11-20T00:00:00Z"}
          }
        }
        """))

        #expect(summary.plan == nil)
        #expect(summary.meters.count == 3)
        #expect(summary.meters.map(\.period) == [.rolling, .other, .other])
        #expect(summary.meters.map(\.title) == ["5 小时", "月总额度", "编码月额度"])
        let labels: [String?] = summary.meters.map(\.label)
        #expect(labels == [nil, "月总额度", "编码月额度"])
        expectClose(summary.meters[0].percent, 40.5) // ratio, not the legacy 57 count
        #expect(summary.meters[0].used == nil && summary.meters[0].limit == nil)
        expectDate(summary.meters[0].resetsAt, 1_790_136_485)
        expectClose(summary.meters[1].percent, 65.64, accuracy: 1e-8)
        expectDate(summary.meters[1].resetsAt, 1_795_651_200)
        expectClose(summary.meters[2].percent, 62.52, accuracy: 1e-8)
        expectDate(summary.meters[2].resetsAt, 1_795_132_800)
    }

    @Test func kimiNewWeeklyRatioWinsWithoutDuplicatingLegacyWindows() throws {
        let summary = try QuotaCoding.kimi(payload("""
        {
          "usage": {"limit": "100", "used": "58", "remaining": "42",
                    "resetTime": "2026-10-07T05:04:39.713183Z"},
          "limits": [
            {"window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"},
             "detail": {"limit": "100", "used": "57", "remaining": "43",
                        "resetTime": "2026-09-23T04:08:05.435444Z"}}
          ],
          "usages": {
            "limit_5h": {"used_ratio": 0.4, "reset_time": "2026-09-23T04:08:05Z"},
            "limit_7d": {"used_ratio": 0.578, "reset_time": "2026-10-07T05:04:39.713183Z"}
          }
        }
        """))

        #expect(summary.meters.count == 2)
        #expect(summary.meters.map(\.period) == [.rolling, .weekly])
        expectClose(summary.meters[0].percent, 40)
        expectDate(summary.meters[0].resetsAt, 1_790_136_485)
        expectClose(summary.meters[1].percent, 57.8)
        expectDate(summary.meters[1].resetsAt, 1_791_349_479.713183)
        #expect(summary.meters.allSatisfy { $0.used == nil && $0.limit == nil })
    }

    @Test func kimiLegacyCountsAreFallbackAndRemainingIsNotUsedWhenUsedIsReported() throws {
        let summary = try QuotaCoding.kimi(payload("""
        {
          "usage": {"limit": "100", "used": "58", "remaining": "42",
                    "resetTime": "2026-10-07T05:04:39.713183Z"},
          "limits": [
            {"window": {"duration": 600, "timeUnit": "TIME_UNIT_MINUTE"},
             "detail": {"limit": "100", "used": "90", "remaining": "10"}},
            {"window": {"duration": 300, "timeUnit": "TIME_UNIT_MINUTE"},
             "detail": {"limit": "100", "remaining": "42",
                        "resetTime": "2026-09-23T04:08:05.435444Z"}}
          ]
        }
        """))

        #expect(summary.plan == nil)
        #expect(summary.meters.count == 2)
        #expect(summary.meters.map(\.period) == [.rolling, .weekly])
        #expect(summary.meters.allSatisfy { $0.label == nil })
        expectClose(summary.meters[0].percent, 58)
        expectClose(summary.meters[0].used, 58)
        expectClose(summary.meters[0].limit, 100)
        expectDate(summary.meters[0].resetsAt, 1_790_136_485.435444)
        expectClose(summary.meters[1].percent, 58)
        expectClose(summary.meters[1].used, 58)
        expectClose(summary.meters[1].limit, 100)
        expectDate(summary.meters[1].resetsAt, 1_791_349_479.713183)
    }

    @Test func kimiMonthPoolsDoNotBorrowLegacyWeeklyOrEachOthersReset() throws {
        let summary = try QuotaCoding.kimi(payload("""
        {
          "usage": {"limit": "100", "used": "98", "remaining": "2",
                    "resetTime": "2026-10-07T05:04:39.713183Z"},
          "usages": {
            "limit_5h": {"used_ratio": 0.1, "reset_time": "2026-09-23T04:08:05Z"},
            "limit_month_total": {"used_ratio": 0.6564, "reset_time": "2026-11-26T00:00:00Z"},
            "limit_month_code": {"used_ratio": 0.6252, "reset_time": "2026-11-20T00:00:00Z"}
          }
        }
        """))

        #expect(summary.meters.count == 3)
        #expect(summary.meters.map(\.title) == ["5 小时", "月总额度", "编码月额度"])
        expectClose(summary.meters[1].percent, 65.64, accuracy: 1e-8)
        expectClose(summary.meters[2].percent, 62.52, accuracy: 1e-8)
        expectDate(summary.meters[1].resetsAt, 1_795_651_200)
        expectDate(summary.meters[2].resetsAt, 1_795_132_800)
    }

    @Test func kimiZeroAndFullRatiosAreValidButOutOfRangeRatiosAreNot() throws {
        let summary = try QuotaCoding.kimi(payload("""
        {"usages": {
          "limit_5h": {"used_ratio": 0, "reset_time": "2026-09-23T04:08:05Z"},
          "limit_7d": {"used_ratio": 1}
        }}
        """))
        #expect(summary.meters.count == 2)
        #expect(summary.meters.map(\.percent) == [0, 100])
        expectDate(summary.meters[0].resetsAt, 1_790_136_485)
        #expect(summary.meters[1].resetsAt == nil)

        for ratio in ["-0.01", "1.01", "65", "true", "\"NaN\""] {
            let body = #"{"usages":{"limit_5h":{"used_ratio":\#(ratio)}}}"#
            expectInvalid { try QuotaCoding.kimi(payload(body)) }
        }
    }

    @Test func kimiRejectsMalformedEmptyAndUnknownReplies() {
        let bodies = [
            "", "upstream account secret", "[]", "{}",
            #"{"usages":[]}"#,
            #"{"usages":{"future_window":{"used_ratio":0.1}}}"#,
            #"{"usages":{"limit_5h":null}}"#,
            #"{"usages":{"limit_5h":[]}}"#,
            #"{"usages":{"limit_5h":{}}}"#,
            #"{"limits":"secret"}"#,
            #"{"usage":"secret"}"#,
            #"{"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"100","used":"-1"}}]}"#,
            #"{"limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"0","used":"0"}}]}"#,
            #"{"usages":{"limit_month_code":{"used_ratio":0.2}},"error":"secret"}"#,
        ]
        for body in bodies.dropLast() {
            expectInvalid { try QuotaCoding.kimi(payload(body)) }
        }
        // Unknown top-level fields are ignored when a valid quota pool is present.
        let summary = try? QuotaCoding.kimi(payload(bodies.last!))
        #expect(summary?.meters.count == 1)
        #expect(summary?.meters.first?.label == "编码月额度")
    }
}
