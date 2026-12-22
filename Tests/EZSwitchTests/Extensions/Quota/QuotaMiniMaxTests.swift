import Foundation
import Testing
@testable import EZSwitch

struct QuotaMiniMaxTests {
    private func row(
        _ name: String = "general",
        intervalStatus: Int = 1, intervalUsed: String = "8%", intervalTotal: String = "100%",
        intervalEnd: Int64 = 1_796_731_215_319,
        weeklyStatus: Int = 1, weeklyUsed: String = "19%", weeklyTotal: String = "100%",
        weeklyEnd: Int64 = 1_797_274_352_477
    ) -> String {
        """
        {"model_name":"\(name)","current_interval_used_percent":"\(intervalUsed)",
         "current_interval_total_percent":"\(intervalTotal)","current_interval_status":\(intervalStatus),
         "end_time":\(intervalEnd),"remains_time":1553506,
         "current_weekly_used_percent":"\(weeklyUsed)","current_weekly_total_percent":"\(weeklyTotal)",
         "current_weekly_status":\(weeklyStatus),"weekly_end_time":\(weeklyEnd),"weekly_remains_time":544690664}
        """
    }

    private func wrapping(_ rows: [String]) -> String {
        "{\"model_remains\":[\(rows.joined(separator: ","))],\"base_resp\":{\"status_code\":0,\"status_msg\":\"success\"}}"
    }

    private func reply(_ rows: String...) -> String {
        wrapping(rows)
    }

    private func response(_ rows: String...) -> Data {
        Data(wrapping(rows).utf8)
    }

    @Test func documentedReply() throws {
        let summary = try QuotaMiniMax.parse(response(row()))
        #expect(summary.plan == nil && summary.balance == nil && summary.renewsAt == nil)
        #expect(summary.meters.map(\.period) == [.rolling, .weekly])
        #expect(summary.meters.map(\.percent) == [8, 19])
        #expect(summary.meters.map(\.title) == ["5 小时 · 通用", "1 周 · 通用"])
        #expect(summary.meters.map(\.resetsAt) == [
            Date(timeIntervalSince1970: 1_796_731_215.319),
            Date(timeIntervalSince1970: 1_797_274_352.477),
        ])
        #expect(summary.meters.allSatisfy { $0.used == nil && $0.limit == nil })
    }

    @Test func groupsAndStatuses() throws {
        let summary = try QuotaMiniMax.parse(response(
            row(intervalUsed: "40%", intervalTotal: "80%", weeklyStatus: 2, weeklyUsed: "99%"),
            row("video", intervalStatus: 3, intervalUsed: "not a percent", intervalEnd: 0, weeklyStatus: 3),
            row("private-account-name", weeklyStatus: 3, weeklyTotal: "0%")
        ))
        #expect(summary.meters.map(\.period) == [.rolling, .weekly, .rolling])
        #expect(summary.meters.map(\.percent) == [50, 100, 8])
        #expect(summary.meters.map(\.title) == [
            "5 小时 · 通用", "1 周 · 通用", "5 小时 · 分组 3",
        ])
        #expect(summary.meters.allSatisfy { !($0.label ?? "").contains("private-account-name") })
    }

    @Test func noLimitWindowsAreOmitted() throws {
        let summary = try QuotaMiniMax.parse(response(
            row(intervalStatus: 3, intervalUsed: "bad", intervalEnd: 0)
        ))
        #expect(summary.meters.count == 1)
        #expect(summary.meters[0].title == "1 周 · 通用")
    }

    @Test func invalidRepliesAreRejected() {
        let full = row()
        let bad = [
            "not json", "[]", "{}",
            #"{"base_resp":{"status_code":0}}"#,
            reply(full).replacingOccurrences(of: "\"status_code\":0", with: "\"status_code\":1016"),
            reply(full).replacingOccurrences(of: "8%", with: "8"),
            reply(full).replacingOccurrences(of: "8%", with: "-1%"),
            reply(full).replacingOccurrences(of: "8%", with: "101%"),
            reply(full).replacingOccurrences(of: "\"100%\"", with: "\"0%\""),
            reply(full.replacingOccurrences(of: "\"current_interval_status\":1", with: "\"current_interval_status\":4")),
            reply(full.replacingOccurrences(of: "1796731215319", with: "0")),
            reply(row(intervalStatus: 3, weeklyStatus: 3)),
            reply(full, full),
            reply(#"{"model_name":"","current_interval_status":3,"current_weekly_status":3}"#),
        ]
        for json in bad {
            do {
                _ = try QuotaMiniMax.parse(Data(json.utf8))
                Issue.record("Expected invalidResponse for \(json)")
            } catch let error as QuotaError {
                guard case .invalidResponse = error else {
                    Issue.record("Unexpected QuotaError: \(error)")
                    continue
                }
            } catch {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }
}
