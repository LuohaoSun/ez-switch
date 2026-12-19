import Foundation
import Testing
@testable import EZSwitch

@Suite("Core preferences")
@MainActor
struct CorePreferencesTests {
    /// 每个用例独立 suite，结束后清理，不触碰 `.standard`。
    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "ezs-core-prefs-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    @Test func defaultsAreLocalOn8788AndNotChosen() throws {
        try withDefaults { defaults in
            let prefs = CorePreferences(defaults: defaults)
            #expect(prefs.mode == .local)
            #expect(prefs.port == 8788)
            #expect(!prefs.hasChosenMode)
        }
    }

    @Test func chooseRoundTripsThroughDefaults() throws {
        try withDefaults { defaults in
            let prefs = CorePreferences(defaults: defaults)
            #expect(prefs.choose(mode: .connect, port: 9100))

            let reloaded = CorePreferences(defaults: defaults)
            #expect(reloaded.mode == .connect)
            #expect(reloaded.port == 9100)
            #expect(reloaded.hasChosenMode)
        }
    }

    @Test func assigningModeIsAnExplicitChoice() throws {
        try withDefaults { defaults in
            let prefs = CorePreferences(defaults: defaults)
            prefs.mode = .local
            #expect(prefs.hasChosenMode)
            #expect(CorePreferences(defaults: defaults).hasChosenMode)
        }
    }

    @Test func assigningPortDoesNotMarkModeAsChosen() throws {
        try withDefaults { defaults in
            let prefs = CorePreferences(defaults: defaults)
            prefs.port = 9200
            #expect(!prefs.hasChosenMode)
            #expect(CorePreferences(defaults: defaults).port == 9200)
        }
    }

    @Test func invalidPortAssignmentsAreIgnored() throws {
        try withDefaults { defaults in
            let prefs = CorePreferences(defaults: defaults)
            prefs.port = 9300
            prefs.port = 0
            prefs.port = 70000
            #expect(prefs.port == 9300)
            #expect(!prefs.choose(mode: .connect, port: -1))
            #expect(prefs.mode == .local)
            #expect(!prefs.hasChosenMode)
        }
    }

    @Test func corruptStoredValuesFallBackToDefaults() throws {
        try withDefaults { defaults in
            defaults.set("remote", forKey: CorePreferences.Key.mode)
            defaults.set(99999, forKey: CorePreferences.Key.port)
            let prefs = CorePreferences(defaults: defaults)
            #expect(prefs.mode == .local)
            #expect(prefs.port == 8788)
        }
    }

    @Test func separateDefaultsDoNotShareState() throws {
        try withDefaults { first in
            try withDefaults { second in
                CorePreferences(defaults: first).choose(mode: .connect, port: 9400)
                let other = CorePreferences(defaults: second)
                #expect(other.mode == .local)
                #expect(!other.hasChosenMode)
            }
        }
    }

    @Test func legacyPortIsAdoptedOnlyOnceBeforeAnyChoice() throws {
        try withDefaults { defaults in
            let prefs = CorePreferences(defaults: defaults)
            prefs.adoptLegacyPort(9000)
            #expect(prefs.port == 9000)
            #expect(!prefs.hasChosenMode)

            prefs.adoptLegacyPort(9001)
            #expect(prefs.port == 9000)
        }
    }

    @Test func legacyPortIsIgnoredAfterModeWasChosen() throws {
        try withDefaults { defaults in
            let prefs = CorePreferences(defaults: defaults)
            prefs.mode = .connect
            prefs.adoptLegacyPort(9000)
            #expect(prefs.port == 8788)
        }
    }

    @Test func portParsingAcceptsOnlyWholeValidNumbers() {
        #expect(CorePort.parse("8788") == 8788)
        #expect(CorePort.parse("  65535 ") == 65535)
        #expect(CorePort.parse("1") == 1)
        #expect(CorePort.parse("0") == nil)
        #expect(CorePort.parse("65536") == nil)
        #expect(CorePort.parse("") == nil)
        #expect(CorePort.parse("87a8") == nil)
        #expect(CorePort.parse("-1") == nil)
        #expect(CorePort.parse("+80") == nil)
        #expect(CorePort.parse("99999999999999999999") == nil)
    }

    @Test func modeRawValuesAreStable() {
        #expect(CoreMode.local.rawValue == "local")
        #expect(CoreMode.connect.rawValue == "connect")
        #expect(CoreMode(rawValue: "local") == .local)
    }
}
