import Foundation
import Testing
@testable import EZSwitch

struct QuotaWalletTests {
    private func expectInvalid<Value>(_ work: () throws -> Value) {
        do {
            _ = try work()
            Issue.record("Expected QuotaError.invalidResponse")
        } catch QuotaError.invalidResponse {
            // 预期结果
        } catch {
            Issue.record("Expected QuotaError.invalidResponse, got \(error)")
        }
    }

    @Test func deepSeekParsesEveryOfficialCurrencyAndKeepsBreakdown() throws {
        let json = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"110.00","granted_balance":"10.00","topped_up_balance":"100.00"},{"currency":"USD","total_balance":"5.25","granted_balance":"0.25","topped_up_balance":"5.00"}]}"#
        let summary = try QuotaWalletAPI.deepSeek(Data(json.utf8))
        #expect(summary == QuotaSummary(meters: [], wallets: [
            QuotaWallet(currency: "CNY", available: 110, cash: 100, bonus: 10),
            QuotaWallet(currency: "USD", available: 5.25, cash: 5, bonus: 0.25)
        ]))
        #expect(summary.balance == nil)
        #expect(summary.unlimitedKey == nil)

        let arrears = #"{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"-2.50","granted_balance":"0.00","topped_up_balance":"-2.50"}]}"#
        #expect(try QuotaWalletAPI.deepSeek(Data(arrears.utf8)).wallets == [
            QuotaWallet(currency: "CNY", available: -2.5, cash: -2.5, bonus: 0)
        ])
    }

    @Test func deepSeekRejectsMalformedOrUnsupportedBalances() {
        let valid = #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"110.00","granted_balance":"10.00","topped_up_balance":"100.00"}]}"#
        let malformed = [
            #"{}"#,
            #"{"is_available":true,"balance_infos":null}"#,
            #"{"is_available":true,"balance_infos":[]}"#,
            valid.replacingOccurrences(of: #""is_available":true"#, with: #""is_available":"yes""#),
            #"{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"1","granted_balance":"0","topped_up_balance":"1"},{"currency":"CNY","total_balance":"2","granted_balance":"0","topped_up_balance":"2"}]}"#,
            valid.replacingOccurrences(of: #""CNY""#, with: #""EUR""#),
            valid.replacingOccurrences(of: #""110.00""#, with: #"110"#),
            valid.replacingOccurrences(of: #""110.00""#, with: #""NaN""#),
            valid.replacingOccurrences(of: #""110.00""#, with: #""12x""#),
            valid.replacingOccurrences(of: #","granted_balance":"10.00""#, with: "")
        ]
        for json in malformed {
            expectInvalid { try QuotaWalletAPI.deepSeek(Data(json.utf8)) }
        }
    }

    @Test func moonshotUsesCNYAndMapsVoucherToBonus() throws {
        let json = #"{"code":0,"data":{"available_balance":49.58894,"voucher_balance":46.58893,"cash_balance":3.00001},"scode":"0x0","status":true}"#
        let summary = try QuotaWalletAPI.moonshot(Data(json.utf8))
        #expect(summary == QuotaSummary(meters: [], wallets: [
            QuotaWallet(currency: "CNY", available: 49.58894, cash: 3.00001, bonus: 46.58893)
        ]))

        let arrears = #"{"code":0,"data":{"available_balance":46.58893,"voucher_balance":46.58893,"cash_balance":-2.5},"scode":"0x0","status":true}"#
        #expect(try QuotaWalletAPI.moonshot(Data(arrears.utf8)).wallets?.first?.cash == -2.5)
    }

    @Test func moonshotRejectsFailureEnvelopesAndInvalidBalances() {
        let valid = #"{"code":0,"data":{"available_balance":49.5,"voucher_balance":46.5,"cash_balance":3.0},"scode":"0x0","status":true}"#
        let malformed = [
            valid.replacingOccurrences(of: #""code":0"#, with: #""code":1"#),
            valid.replacingOccurrences(of: #""status":true"#, with: #""status":false"#),
            valid.replacingOccurrences(of: #","status":true"#, with: ""),
            valid.replacingOccurrences(of: #""voucher_balance":46.5"#, with: #""voucher_balance":-1"#),
            valid.replacingOccurrences(of: #""available_balance":49.5"#, with: #""available_balance":"49.5""#),
            valid.replacingOccurrences(of: #""cash_balance":3.0"#, with: #""cash_balance":null"#),
            valid.replacingOccurrences(of: #""code":0,"#, with: ""),
            #"{"code":0,"status":true,"data":null}"#
        ]
        for json in malformed {
            expectInvalid { try QuotaWalletAPI.moonshot(Data(json.utf8)) }
        }
    }

    @Test func openRouterSeparatesKeyCapFromAccountCredits() throws {
        let key = Data(#"{"data":{"label":"$999 account balance","limit":100,"limit_remaining":80,"usage":12.5}}"#.utf8)
        let credits = Data(#"{"data":{"total_credits":200,"total_usage":20,"grant_credits":50,"grant_usage":10}}"#.utf8)
        let summary = try QuotaWalletAPI.openRouter(key: key, credits: credits)

        #expect(summary == QuotaSummary(meters: [
            QuotaMeter(period: .key, percent: 20, used: 20, limit: 100, label: "Key 限额")
        ], wallets: [QuotaWallet(currency: "USD", available: 180)]))
        #expect(summary.balance == nil)
        #expect(summary.unlimitedKey == nil)
        // 官方公式只扣 total_usage；grant 字段不重复加入，也不冒充 bonus。
        #expect(summary.wallets?.first?.cash == nil)
        #expect(summary.wallets?.first?.bonus == nil)
    }

    @Test func openRouterKeyOnlyAndNoCapResponse() throws {
        let cappedKey = Data(#"{"data":{"limit":50,"limit_remaining":37.5,"usage":99}}"#.utf8)
        let withoutCredits = try QuotaWalletAPI.openRouter(key: cappedKey, credits: nil)
        #expect(withoutCredits == QuotaSummary(meters: [
            QuotaMeter(period: .key, percent: 25, used: 12.5, limit: 50, label: "Key 限额")
        ]))
        #expect(withoutCredits.wallets == nil)
        #expect(withoutCredits.balance == nil)

        let unlimitedKey = Data(#"{"data":{"limit":null,"limit_remaining":null,"usage":99}}"#.utf8)
        let withoutBoth = try QuotaWalletAPI.openRouter(key: unlimitedKey, credits: nil)
        #expect(withoutBoth == QuotaSummary(meters: [], unlimitedKey: true))
        #expect(withoutBoth.wallets == nil)

        let credits = Data(#"{"data":{"total_credits":25,"total_usage":5}}"#.utf8)
        let withCredits = try QuotaWalletAPI.openRouter(key: unlimitedKey, credits: credits)
        #expect(withCredits == QuotaSummary(meters: [], wallets: [
            QuotaWallet(currency: "USD", available: 20)
        ], unlimitedKey: true))

        let zeroCap = Data(#"{"data":{"limit":0,"limit_remaining":0,"usage":0}}"#.utf8)
        let exhausted = try QuotaWalletAPI.openRouter(key: zeroCap, credits: nil)
        #expect(exhausted == QuotaSummary(meters: [
            QuotaMeter(period: .key, percent: 100, used: 0, limit: 0, label: "Key 限额")
        ]))
    }

    @Test func openRouterCreditsCanBeNegativeButNeverFabricated() throws {
        let key = Data(#"{"data":{"limit":null,"limit_remaining":null,"usage":1}}"#.utf8)
        let credits = Data(#"{"data":{"total_credits":5,"total_usage":5.5}}"#.utf8)
        let summary = try QuotaWalletAPI.openRouter(key: key, credits: credits)
        #expect(summary.wallets == [QuotaWallet(currency: "USD", available: -0.5)])
        #expect(summary.unlimitedKey == true)

        // 403 的 credits 由 HTTP 层变成 nil；不能把 Key 的 limit_remaining 当余额。
        #expect(try QuotaWalletAPI.openRouter(key: key, credits: nil).wallets == nil)
        let denied = Data(#"{"error":{"code":403,"message":"Only management keys can perform this operation"}}"#.utf8)
        expectInvalid { try QuotaWalletAPI.openRouter(key: key, credits: denied) }
    }

    @Test func openRouterRejectsUnlimitedOrCreditsFieldsErrors() {
        let validKey = Data(#"{"data":{"limit":100,"limit_remaining":80,"usage":20}}"#.utf8)
        let validCredits = Data(#"{"data":{"total_credits":100,"total_usage":25}}"#.utf8)
        let malformedKeys = [
            #"{}"#,
            #"{"data":{}}"#,
            #"{"data":{"limit":100,"usage":20}}"#,
            #"{"data":{"limit_remaining":80,"usage":20}}"#,
            #"{"data":{"limit":null,"limit_remaining":80,"usage":20}}"#,
            #"{"data":{"limit":100,"limit_remaining":null,"usage":20}}"#,
            #"{"data":{"limit":-1,"limit_remaining":0,"usage":0}}"#,
            #"{"data":{"limit":100,"limit_remaining":-1,"usage":0}}"#,
            #"{"data":{"limit":100,"limit_remaining":101,"usage":0}}"#,
            #"{"data":{"limit":100,"limit_remaining":80,"usage":-1}}"#,
            #"{"data":{"limit":100,"limit_remaining":80,"usage":"20"}}"#,
            #"{"data":{"limit":"100","limit_remaining":80,"usage":20}}"#,
            #"{"error":{"code":401,"message":"No credits for you"}}"#
        ]
        for json in malformedKeys {
            expectInvalid { try QuotaWalletAPI.openRouter(key: Data(json.utf8), credits: validCredits) }
        }

        let malformedCredits = [
            #"{}"#,
            #"{"data":{}}"#,
            #"{"data":{"total_credits":100}}"#,
            #"{"data":{"total_usage":25}}"#,
            #"{"data":{"total_credits":-1,"total_usage":0}}"#,
            #"{"data":{"total_credits":100,"total_usage":-1}}"#,
            #"{"data":{"total_credits":"100","total_usage":25}}"#,
            #"{"data":null}"#
        ]
        for json in malformedCredits {
            expectInvalid { try QuotaWalletAPI.openRouter(key: validKey, credits: Data(json.utf8)) }
        }
    }
}
