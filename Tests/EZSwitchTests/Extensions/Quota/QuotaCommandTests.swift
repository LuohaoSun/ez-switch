import Foundation
import Testing
@testable import EZSwitch

@Suite("Command Code quota")
struct QuotaCommandTests {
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
        #expect(abs(actual.timeIntervalSince1970 - expected) <= 0.001,
                sourceLocation: sourceLocation)
    }

    private func expectInvalidResponse(
        credits: Data,
        subscriptions: Data? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        do {
            _ = try QuotaCommand.parse(credits: credits, subscriptions: subscriptions)
            Issue.record("invalid response was accepted", sourceLocation: sourceLocation)
        } catch QuotaError.invalidResponse {
            // The only error allowed to escape is the value-free parser error.
        } catch {
            Issue.record("unexpected error type", sourceLocation: sourceLocation)
        }
    }

    // MARK: - Successful responses

    @Test
    func parsesAllReportedWindowsAndSubscription() throws {
        let credits = payload("""
        {
          "credits": {
            "monthlyCredits": 68.9,
            "purchasedCredits": 5,
            "freeCredits": 17,
            "monthlyCreditsGranted": 70
          },
          "windowLimits": {
            "limited": true,
            "exceeded": null,
            "fiveHour": {"used": 0.24, "cap": 14, "resetAt": 1792296463098},
            "weekly": {"used": 1.1, "cap": 35, "resetAt": 1792844516740}
          },
          "sandboxAccess": false
        }
        """)
        let subscriptions = payload("""
        {
          "success": true,
          "data": {
            "planId": "individual-goat-monthly",
            "status": "active",
            "currentPeriodStart": "2026-10-17T12:03:26.000Z",
            "currentPeriodEnd": "2026-11-17T12:03:26.000Z",
            "cancelAtPeriodEnd": false
          }
        }
        """)

        let summary = try QuotaCommand.parse(credits: credits, subscriptions: subscriptions)

        #expect(summary.plan == "GOAT")
        // Only purchased credits are the extra top-up balance. Remaining
        // monthly credits and free credits are not added to it.
        expectClose(summary.balance, 5)
        expectDate(summary.renewsAt, 1_794_917_006)
        #expect(summary.meters.count == 2)

        let rolling = summary.meters[0]
        #expect(rolling.period == .rolling)
        expectClose(rolling.percent, 0.24 / 14 * 100)
        expectClose(rolling.used, 0.24)
        expectClose(rolling.limit, 14)
        expectDate(rolling.resetsAt, 1_792_296_463.098)

        let weekly = summary.meters[1]
        #expect(weekly.period == .weekly)
        expectClose(weekly.percent, 1.1 / 35 * 100)
        expectClose(weekly.used, 1.1)
        expectClose(weekly.limit, 35)
        expectDate(weekly.resetsAt, 1_792_844_516.740)

        expectClose(summary.monthlyRemaining, 68.9)
    }

    @Test
    func withoutSubscriptionUsesValidatedCreditPlanAndKeepsMonthlyRemaining() throws {
        let credits = payload("""
        {
          "credits": {
            "planId": "individual-max-monthly",
            "monthlyCredits": "46.2",
            "purchasedCredits": "0",
            "freeCredits": 3,
            "monthlyCreditsGranted": "150"
          },
          "windowLimits": null
        }
        """)

        let summary = try QuotaCommand.parse(credits: credits, subscriptions: nil)

        #expect(summary.plan == "Max")
        #expect(summary.balance == 0)
        #expect(summary.renewsAt == nil)
        #expect(summary.meters.isEmpty)
        expectClose(summary.monthlyRemaining, 46.2)
    }

    @Test
    func doesNotInferMonthlyGrantFromKnownPlan() throws {
        // No grant is required to display the remaining credits.
        let credits = payload("""
        {
          "credits": {
            "planId": "individual-goat",
            "monthlyCredits": 41.2,
            "purchasedCredits": 5,
            "freeCredits": 0
          },
          "windowLimits": null
        }
        """)

        let summary = try QuotaCommand.parse(credits: credits, subscriptions: nil)

        #expect(summary.plan == "GOAT")
        #expect(summary.meters.isEmpty)
        expectClose(summary.monthlyRemaining, 41.2)
        expectClose(summary.balance, 5)
        #expect(summary.renewsAt == nil)
    }

    @Test
    func payAsYouGoHasBalanceOnlyAndMissingFieldsStayMissing() throws {
        let payg = payload("""
        {
          "credits": {"purchasedCredits": 20, "freeCredits": 1},
          "windowLimits": null
        }
        """)
        let paygSummary = try QuotaCommand.parse(credits: payg, subscriptions: nil)
        #expect(paygSummary.plan == nil)
        #expect(paygSummary.meters.isEmpty)
        expectClose(paygSummary.balance, 20)
        #expect(paygSummary.renewsAt == nil)

        let partial = payload("""
        {
          "credits": {"monthlyCredits": 69.5, "monthlyCreditsGranted": 70},
          "windowLimits": null
        }
        """)
        let partialSummary = try QuotaCommand.parse(credits: partial, subscriptions: nil)
        // purchasedCredits was not returned: balance is unknown, not 0 or 0.5.
        #expect(partialSummary.balance == nil)
        #expect(partialSummary.meters.isEmpty)
        expectClose(partialSummary.monthlyRemaining, 69.5)
    }

    @Test
    func acceptsNumericStringsAndAllKnownResetTimeShapes() throws {
        let credits = payload("""
        {
          "credits": {
            "planId": "individual-go-monthly",
            "monthlyCredits": "40",
            "purchasedCredits": "10.5",
            "monthlyCreditsGranted": "80"
          },
          "windowLimits": {
            "fiveHour": {
              "used": "3.25", "cap": "10", "resetAt": "2026-10-18T04:07:43.098Z"
            },
            "weekly": {"used": "25", "cap": "40", "resetAt": 1792844516}
          }
        }
        """)
        let subscriptions = payload("""
        {
          "success": true,
          "data": {
            "planId": "individual-ultra-monthly",
            "currentPeriodEnd": 1794917006000
          }
        }
        """)

        let summary = try QuotaCommand.parse(credits: credits, subscriptions: subscriptions)

        // Subscription plan takes precedence over the credits plan.
        #expect(summary.plan == "Ultra")
        expectClose(summary.balance, 10.5)
        expectDate(summary.renewsAt, 1_794_917_006)
        #expect(summary.meters.count == 2)

        expectDate(summary.meters[0].resetsAt, 1_792_296_463.098)
        expectClose(summary.meters[0].percent, 32.5)
        expectDate(summary.meters[1].resetsAt, 1_792_844_516)
        expectClose(summary.meters[1].percent, 62.5)
        expectClose(summary.monthlyRemaining, 40)
    }

    @Test
    func clampsPercentAndSkipsWindowsWithoutBothUsableAmounts() throws {
        let credits = payload("""
        {
          "credits": {"purchasedCredits": 2},
          "windowLimits": {
            "fiveHour": {"used": 12, "cap": 10, "resetAt": 0},
            "weekly": {"used": 5, "cap": 0, "resetAt": 1792844516740}
          }
        }
        """)

        let summary = try QuotaCommand.parse(credits: credits, subscriptions: nil)

        #expect(summary.meters.count == 1)
        let rolling = summary.meters[0]
        #expect(rolling.period == .rolling)
        #expect(rolling.percent == 100)
        expectClose(rolling.used, 12)
        expectClose(rolling.limit, 10)
        // A zero resetAt is the API's placeholder, not 1970-01-01.
        #expect(rolling.resetsAt == nil)
    }

    @Test
    func missingWindowSideDoesNotBecomeZero() throws {
        let credits = payload("""
        {
          "credits": {"purchasedCredits": 2},
          "windowLimits": {
            "fiveHour": {"used": 4, "cap": 10},
            "weekly": {"used": 5}
          }
        }
        """)

        let summary = try QuotaCommand.parse(credits: credits, subscriptions: nil)

        #expect(summary.meters.count == 1)
        #expect(summary.meters[0].period == .rolling)
        expectClose(summary.meters[0].percent, 40)
        #expect(summary.meters[0].resetsAt == nil)
    }

    // MARK: - Plan and optional subscription boundaries

    @Test
    func mapsOnlyValidatedKnownPlanFamilies() throws {
        let plans: [(String, String?)] = [
            ("individual-provider-monthly", "Provider"),
            ("individual-pro-v1-monthly", "Pro"),
            ("individual-pro-monthly", "Pro"),
            ("individual-goat-monthly", "GOAT"),
            ("individual-go-v1-monthly", "Go"),
            ("individual-ultra-monthly", "Ultra"),
            ("individual-max-monthly", "Max"),
            ("teams-pro-monthly", "Teams Pro"),
            ("individual-goldfish", nil),
            ("individual-goat account secret", nil),
        ]
        for (planID, expected) in plans {
            let credits: [String: Any] = [
                "planId": planID,
                "purchasedCredits": 1,
            ]
            let object: [String: Any] = [
                "credits": credits,
                "windowLimits": NSNull(),
            ]
            let data = try JSONSerialization.data(withJSONObject: object)
            let summary = try QuotaCommand.parse(credits: data, subscriptions: nil)
            #expect(summary.plan == expected)
        }
    }

    @Test
    func malformedOrRefusedOptionalSubscriptionLeavesCoreSummaryIntact() throws {
        let credits = payload("""
        {
          "credits": {"planId": "individual-go-monthly", "purchasedCredits": 3},
          "windowLimits": {
            "fiveHour": {"used": 4, "cap": 10, "resetAt": 1792296463098}
          }
        }
        """)

        for subscriptions in [
            payload("this is not JSON"),
            payload("[]"),
            payload(#"{"success": false, "data": {"planId": "individual-ultra", "currentPeriodEnd": "2026-11-17T12:03:26Z"}}"#),
            payload(#"{"success": true, "data": {"planId": "unknown-vendor-message", "currentPeriodEnd": "not a date"}}"#),
            payload(#"{"success": true, "data": null}"#),
        ] {
            let summary = try QuotaCommand.parse(credits: credits, subscriptions: subscriptions)
            // Fallback is the validated credits.planId, never the arbitrary
            // plan value in the optional subscription reply.
            #expect(summary.plan == "Go")
            #expect(summary.renewsAt == nil)
            #expect(summary.meters.count == 1)
            expectClose(summary.balance, 3)
        }
    }

    @Test
    func ignoresBadResetTimestampsWithoutInventingDatesOrZeroes() throws {
        let credits = payload("""
        {
          "credits": {"purchasedCredits": 1, "monthlyCredits": 5, "monthlyCreditsGranted": 10},
          "windowLimits": {
            "fiveHour": {"used": 1, "cap": 5, "resetAt": "soon"},
            "weekly": {"used": 1, "cap": 5, "resetAt": -1}
          }
        }
        """)
        let subscriptions = payload("""
        {"success": true, "data": {"planId": "individual-goat", "currentPeriodEnd": "invalid"}}
        """)

        let summary = try QuotaCommand.parse(credits: credits, subscriptions: subscriptions)

        #expect(summary.plan == "GOAT")
        #expect(summary.renewsAt == nil)
        #expect(summary.meters.count == 2)
        #expect(summary.meters.allSatisfy { $0.resetsAt == nil })
    }

    @Test func remainderAloneIsEnoughEvenAtZero() throws {
        for amount in [0.0, 3.1415] {
            let data = payload("""
            {"credits":{"monthlyCredits":\(amount)}}
            """)
            let summary = try QuotaCommand.parse(credits: data, subscriptions: nil)
            #expect(summary.monthlyRemaining == amount)
            #expect(summary.meters.isEmpty && summary.balance == nil)
            let encoded = try JSONEncoder().encode(summary)
            #expect(try JSONDecoder().decode(QuotaSummary.self, from: encoded) == summary)
        }
    }

    @Test func oldCoreMonthlyBarBecomesRemainingOnly() {
        let weekly = QuotaMeter(period: .weekly, percent: 10)
        var summary = QuotaSummary(meters: [weekly, QuotaMeter(period: .monthly, percent: 95, used: 95, limit: 100)])
        summary.normalizeCommandMonth()
        #expect(summary.meters == [weekly])
        #expect(summary.monthlyRemaining == 5)
    }

    // MARK: - Invalid responses

    @Test
    func rejectsMalformedAndUnrecognizedCoreResponsesWithOnlyInvalidResponse() {
        let cases: [(String, Data)] = [
            ("empty body", Data()),
            ("not JSON", payload("upstream account=secret")),
            ("top-level array", payload("[]")),
            ("arbitrary error object", payload(#"{"error": {"message": "account secret"}}"#)),
            ("missing credits", payload(#"{"windowLimits": {}}"#)),
            ("null credits", payload(#"{"credits": null}"#)),
            ("credits is not an object", payload(#"{"credits": ["purchasedCredits", 1]}"#)),
            ("only unknown fields", payload(#"{"credits": {"account": "secret"}}"#)),
            ("invalid credit number", payload(#"{"credits": {"purchasedCredits": "secret"}}"#)),
            ("boolean is not a number", payload(#"{"credits": {"purchasedCredits": true}}"#)),
            ("negative credit", payload(#"{"credits": {"purchasedCredits": -1}}"#)),
            ("invalid monthly remainder", payload(#"{"credits": {"monthlyCredits": "secret"}}"#)),
            ("invalid window container", payload(#"{"credits": {"purchasedCredits": 1}, "windowLimits": []}"#)),
            ("invalid window entry", payload(#"{"credits": {"purchasedCredits": 1}, "windowLimits": {"fiveHour": []}}"#)),
            ("invalid used amount", payload(#"{"credits": {"purchasedCredits": 1}, "windowLimits": {"fiveHour": {"used": -1, "cap": 10}}}"#)),
        ]

        for (_, body) in cases {
            expectInvalidResponse(credits: body)
        }
    }

    /// The optional subscription can never rescue an error-shaped required reply.
    @Test
    func validSubscriptionDoesNotMakeInvalidCreditsAcceptable() {
        let validSubscription = payload("""
        {"success": true, "data": {"planId": "individual-pro", "currentPeriodEnd": "2026-11-17T12:03:26Z"}}
        """)
        expectInvalidResponse(
            credits: payload(#"{"error": {"message": "secret account"}}"#),
            subscriptions: validSubscription
        )
    }
}
