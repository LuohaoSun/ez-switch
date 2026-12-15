import Combine
import Darwin
import Foundation
import Testing
@testable import EZSwitch

@MainActor
@Suite("CLI extension lifecycle")
struct CLIExtensionTests {
    private func fixture() throws -> URL {
        // Keep paths short enough for Darwin's sockaddr_un.sun_path.
        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("ezs-cli-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let url = dir.appendingPathComponent("config.json")
        try JSONEncoder().encode(AppConfig(port: 0, remotes: [], fakes: [])).write(to: url)
        return url
    }

    @Test func defaultAndOpaqueSettingsSurviveToggle() throws {
        var settings = ExtensionSettings()
        #expect(settings.cliEnabled)
        settings.setExtensionValue(.object(["future": .int(7)]), for: CLIExtension.settingsKey)
        #expect(settings.cliEnabled)
        settings.setCLIEnabled(false)
        let data = try JSONEncoder().encode(settings)
        var decoded = try JSONDecoder().decode(ExtensionSettings.self, from: data)
        #expect(!decoded.cliEnabled)
        decoded.setCLIEnabled(true)
        #expect(decoded.cliEnabled)
        #expect(decoded.extensionValue(for: "cli")?.objectValue?["future"] == .int(7))
        decoded.setExtensionValue(.string("unknown"), for: "cli")
        decoded.setCLIEnabled(true)
        #expect(!decoded.cliEnabled)
        #expect(decoded.extensionValue(for: "cli") == .string("unknown"))
    }

    @Test func togglingAndReloadManageOnlyTheControlSocket() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let socket = CLIControlPath.socket(for: url)
        let store = ConfigStore(configURL: url)
        let running = CurrentValueSubject<Bool, Never>(false)
        let service = CLIService()
        defer { service.stop() }
        service.observe(store, running: running.eraseToAnyPublisher())
        #expect(!FileManager.default.fileExists(atPath: socket.path))
        running.send(true)
        #expect(service.errorMessage == nil)
        var info = stat()
        #expect(lstat(socket.path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)
        #expect(info.st_mode & 0o777 == 0o600)
        let other = CLIControlServer(configURL: url)
        defer { other.stop() }
        #expect(throws: (any Error).self) { try other.start(store: store) }
        other.stop()
        #expect(FileManager.default.fileExists(atPath: socket.path))

        store.updateExtensions { $0.setCLIEnabled(false) }
        #expect(!FileManager.default.fileExists(atPath: socket.path))
        store.flushPendingConfigWrites()
        var disk = try JSONDecoder().decode(AppConfig.self, from: Data(contentsOf: url))
        #expect(!disk.extensions.cliEnabled)
        disk.extensions.setCLIEnabled(true)
        try JSONEncoder().encode(disk).write(to: url, options: .atomic)
        store.reloadFromDisk()
        #expect(FileManager.default.fileExists(atPath: socket.path))
        running.send(false)
        #expect(!FileManager.default.fileExists(atPath: socket.path))
        running.send(true)
        #expect(FileManager.default.fileExists(atPath: socket.path))
        service.stop()
        #expect(!FileManager.default.fileExists(atPath: socket.path))
    }

    @Test func conflictDoesNotRemoveAnUnrelatedFile() throws {
        let url = try fixture()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let socket = CLIControlPath.socket(for: url)
        try FileManager.default.createDirectory(at: socket.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = Data("keep".utf8)
        try original.write(to: socket)
        let store = ConfigStore(configURL: url)
        let service = CLIService()
        defer { service.stop() }
        service.observe(store, running: Just(true).eraseToAnyPublisher())
        #expect(service.errorMessage != nil)
        store.updateExtensions { $0.setCLIEnabled(false) }
        #expect(service.errorMessage == nil)
        #expect(try Data(contentsOf: socket) == original)
    }
}
