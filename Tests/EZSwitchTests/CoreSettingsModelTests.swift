import Foundation
import Testing
@testable import EZSwitch

@Suite("Core settings model")
struct CoreSettingsModelTests {
    // MARK: 操作集合

    @Test func hostCanRestartUpdateAndStopButNotRetry() {
        let actions = CoreSettingsPolicy.actions(for: .local)
        #expect(actions == [.restart, .update, .stop])
        #expect(!CoreSettingsPolicy.permits(.retry, mode: .local))
    }

    @Test func connectorCanOnlyReconnect() {
        #expect(CoreSettingsPolicy.actions(for: .connect) == [.retry])
        for action in [CoreSettingsAction.restart, .update, .stop] {
            #expect(!CoreSettingsPolicy.permits(action, mode: .connect))
        }
        #expect(CoreSettingsPolicy.permits(.retry, mode: .connect))
        #expect(CoreSettingsPolicy.permits(.apply, mode: .connect))
    }

    @Test func onlyLocalModeSyncsLocalConfig() {
        #expect(CoreSettingsPolicy.syncsLocalConfig(mode: .local))
        #expect(!CoreSettingsPolicy.syncsLocalConfig(mode: .connect))
    }

    // MARK: 确认

    @Test func confirmationOnlyWhenRequestsAreAffected() {
        for action in [CoreSettingsAction.retry, .restart, .update, .stop] {
            #expect(!CoreSettingsPolicy.needsConfirmation(action, activeCount: 0))
            #expect(CoreSettingsPolicy.needsConfirmation(action, activeCount: 2))
        }
    }

    @Test func applyNeedsConfirmationOnlyWhenConnectionChanges() {
        #expect(!CoreSettingsPolicy.needsConfirmation(.apply, activeCount: 3, connectionChanges: false))
        #expect(CoreSettingsPolicy.needsConfirmation(.apply, activeCount: 3, connectionChanges: true))
        #expect(!CoreSettingsPolicy.needsConfirmation(.apply, activeCount: 0, connectionChanges: true))
    }

    @Test func confirmationMessageMentionsActiveCount() {
        for action in [CoreSettingsAction.apply, .retry, .restart, .update, .stop] {
            #expect(CoreSettingsPolicy.confirmationMessage(for: action, activeCount: 7).contains("7 个请求"))
        }
        #expect(CoreSettingsAction.apply.confirmationTitle == "应用更改？")
        #expect(CoreSettingsAction.stop.confirmationTitle == "停止核心？")
    }

    // MARK: 应用条件

    @Test func applyRequiresValidPortAndAChangeOrFirstChoice() {
        // 未改动且已选择过：不可应用
        #expect(!CoreSettingsPolicy.canApply(
            draftMode: .local, draftPort: 8788, appliedMode: .local, appliedPort: 8788, hasChosenMode: true))
        // 改了模式或端口：可应用
        #expect(CoreSettingsPolicy.canApply(
            draftMode: .connect, draftPort: 8788, appliedMode: .local, appliedPort: 8788, hasChosenMode: true))
        #expect(CoreSettingsPolicy.canApply(
            draftMode: .local, draftPort: 9000, appliedMode: .local, appliedPort: 8788, hasChosenMode: true))
        // 首次未选择：即使与默认相同也可确认
        #expect(CoreSettingsPolicy.canApply(
            draftMode: .local, draftPort: 8788, appliedMode: .local, appliedPort: 8788, hasChosenMode: false))
        // 端口无效：任何情况都不可应用
        #expect(!CoreSettingsPolicy.canApply(
            draftMode: .connect, draftPort: nil, appliedMode: .local, appliedPort: 8788, hasChosenMode: false))
        #expect(!CoreSettingsPolicy.connectionChanges(
            draftMode: .connect, draftPort: nil, appliedMode: .local, appliedPort: 8788))
    }

    @Test func endpointFollowsCorePortOnlyWhenConnecting() {
        #expect(CoreSettingsPolicy.endpointURL(mode: .connect, corePort: 9100, localURL: "http://127.0.0.1:8788")
                == "http://127.0.0.1:9100")
        #expect(CoreSettingsPolicy.endpointURL(mode: .local, corePort: 9100, localURL: "http://127.0.0.1:8788")
                == "http://127.0.0.1:8788")
    }

    // MARK: 状态展示

    @Test func statusPresentationFollowsSession() {
        let connected = CoreStatusPresentation.make(mode: .connect, connected: true, busy: false, message: "")
        #expect(connected == CoreStatusPresentation(tone: .connected, title: "核心已连接", detail: nil))

        let starting = CoreStatusPresentation.make(mode: .local, connected: false, busy: true, message: " 启动中 ")
        #expect(starting.tone == .working)
        #expect(starting.title == "正在启动核心…")
        #expect(starting.detail == "启动中")

        let connecting = CoreStatusPresentation.make(mode: .connect, connected: false, busy: true, message: "")
        #expect(connecting.title == "正在连接核心…")

        let processing = CoreStatusPresentation.make(mode: .local, connected: true, busy: true, message: "")
        #expect(processing.title == "正在处理…")

        let offlineLocal = CoreStatusPresentation.make(mode: .local, connected: false, busy: false, message: "端口被占用")
        #expect(offlineLocal.tone == .offline)
        #expect(offlineLocal.title == "核心未运行")
        #expect(offlineLocal.detail == "端口被占用")

        let offlineConnect = CoreStatusPresentation.make(mode: .connect, connected: false, busy: false, message: "")
        #expect(offlineConnect.title == "未连接到核心")
    }

    // MARK: 首次检测

    @Test func firstRunGuideStages() {
        func stage(chosen: Bool = false, started: Bool = true, connected: Bool = false,
                   busy: Bool = false, version: String = "") -> CoreFirstRunStage {
            CoreFirstRunGuide.stage(
                hasChosenMode: chosen, probeStarted: started,
                connected: connected, busy: busy, version: version
            )
        }
        #expect(stage(chosen: true, connected: true) == .notNeeded)
        #expect(stage(started: false) == .probing)
        #expect(stage(busy: true) == .probing)
        #expect(stage(connected: true, version: "2.0.1") == .found(version: "2.0.1"))
        #expect(stage(connected: true, version: " ") == .found(version: CoreVersionText.unknown))
        #expect(stage() == .notFound)
    }

    // MARK: 双版本

    @Test func versionTextFormatsBothVersions() {
        #expect(CoreVersionText.app(short: "1.6.0", build: "12") == "1.6.0 (12)")
        #expect(CoreVersionText.app(short: nil, build: nil) == "0 (0)")
        #expect(CoreVersionText.core("2.0.1") == "2.0.1")
        #expect(CoreVersionText.core("  ") == "—")
    }

    // MARK: 草稿

    @MainActor
    @Test func draftTracksPreferencesAndValidatesPort() throws {
        let suite = "ezs-core-draft-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = CorePreferences(defaults: defaults)
        let draft = CoreSettingsDraft(preferences: prefs)
        #expect(draft.mode == .local)
        #expect(draft.portText == "8788")
        #expect(draft.validPort == 8788)
        #expect(draft.canApply(to: prefs))          // 首次尚未确认
        #expect(!draft.connectionChanges(from: prefs))

        draft.mode = .connect
        draft.portText = "9100"
        #expect(draft.connectionChanges(from: prefs))

        draft.portText = "abc"
        #expect(draft.validPort == nil)
        #expect(!draft.canApply(to: prefs))

        prefs.choose(mode: .connect, port: 9100)
        draft.portText = "9100"
        #expect(!draft.canApply(to: prefs))         // 已确认且无改动

        draft.mode = .local
        draft.load(from: prefs)
        #expect(draft.mode == .connect)
        #expect(draft.portText == "9100")
    }
}
