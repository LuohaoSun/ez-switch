import Darwin
import Foundation
import Testing
@testable import EZSwitch

@Suite("CoreAuth private storage")
final class CoreAuthStoreTests {
    private let fixture = CoreAuthFixture()

    private var directoryURL: URL { fixture.root.appendingPathComponent("private", isDirectory: true) }

    private func file(_ name: String, in directory: URL? = nil) -> URL {
        (directory ?? directoryURL).appendingPathComponent(name)
    }

    // MARK: 权限

    @Test func createsDirectory0700AndFiles0600() throws {
        let directory = try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        try directory.writeFile("a.json", Data("hello".utf8))
        #expect(coreAuthPermissions(directoryURL) == 0o700)
        #expect(coreAuthPermissions(file("a.json")) == 0o600)
        #expect(try directory.readFile("a.json") == Data("hello".utf8))
        #expect(try directory.readFile("missing.json") == nil)
    }

    @Test func serviceStorageIsPrivate() throws {
        let service = try fixture.makeService()
        _ = try fixture.pair(service)
        #expect(coreAuthPermissions(fixture.hostDirectory) == 0o700)
        #expect(coreAuthPermissions(file(CoreAuthService.localCredentialFile, in: fixture.hostDirectory)) == 0o600)
        #expect(coreAuthPermissions(file(CoreAuthService.devicesFile, in: fixture.hostDirectory)) == 0o600)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.hostDirectory.path).sorted()
        #expect(names == [CoreAuthService.devicesFile, CoreAuthService.localCredentialFile].sorted())
    }

    @Test func rejectsExistingDirectoryWithLoosePermissionsWithoutChangingIt() throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        #expect(chmod(directoryURL.path, 0o755) == 0)
        #expect(throws: CoreAuthError.unsafeStorage("auth directory permissions too open")) {
            try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        }
        #expect(throws: CoreAuthError.unsafeStorage("auth directory permissions too open")) {
            try CoreAuthService(directory: directoryURL)
        }
        #expect(coreAuthPermissions(directoryURL) == 0o755)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directoryURL.path).isEmpty)
    }

    @Test func rejectsSecretFilesWithGroupOrOtherAccess() throws {
        let directory = try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        try directory.writeFile("s.json", Data("x".utf8))
        let looseModes: [mode_t] = [0o640, 0o604, 0o644, 0o660]
        for mode in looseModes {
            #expect(chmod(file("s.json").path, mode) == 0)
            #expect(throws: CoreAuthError.unsafeStorage("s.json permissions too open")) { try directory.readFile("s.json") }
        }
        #expect(chmod(file("s.json").path, 0o600) == 0)
        #expect(try directory.readFile("s.json") == Data("x".utf8))
    }

    @Test func serviceRefusesToUseWorldReadableCredentialFile() throws {
        _ = try fixture.makeService()
        let local = file(CoreAuthService.localCredentialFile, in: fixture.hostDirectory)
        #expect(chmod(local.path, 0o644) == 0)
        #expect(throws: CoreAuthError.unsafeStorage("\(CoreAuthService.localCredentialFile) permissions too open")) {
            try fixture.makeService()
        }
    }

    // MARK: 符号链接 / 硬链接

    @Test func rejectsSymlinkedDirectoryAndWritesNothingThroughIt() throws {
        let real = fixture.root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        #expect(symlink(real.path, directoryURL.path) == 0)
        #expect(throws: CoreAuthError.unsafeStorage("auth directory is a symlink or not a directory")) {
            try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        }
        #expect(throws: CoreAuthError.unsafeStorage("auth directory is a symlink or not a directory")) {
            try CoreAuthPrivateDirectory.open(directoryURL)
        }
        #expect(throws: CoreAuthError.unsafeStorage("auth directory is a symlink or not a directory")) {
            try CoreAuthService(directory: directoryURL)
        }
        #expect(throws: CoreAuthError.unsafeStorage("auth directory is a symlink or not a directory")) {
            try CoreAuthService.loadLocalCredential(directory: directoryURL)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
    }

    @Test func rejectsDirectoryReplacedBySymlinkAfterOpen() throws {
        let directory = try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        try directory.writeFile("a.json", Data("x".utf8))
        let real = fixture.root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.moveItem(at: directoryURL, to: fixture.root.appendingPathComponent("moved"))
        #expect(symlink(real.path, directoryURL.path) == 0)
        #expect(throws: CoreAuthError.unsafeStorage("auth directory is a symlink or not a directory")) {
            try directory.writeFile("b.json", Data("y".utf8))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: real.path).isEmpty)
    }

    @Test func rejectsSymlinkedFileOnReadAndReplacesItOnWriteWithoutFollowing() throws {
        let directory = try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        let victim = fixture.root.appendingPathComponent("victim.txt")
        try Data("untouched".utf8).write(to: victim)
        #expect(chmod(victim.path, 0o600) == 0)
        #expect(symlink(victim.path, file("link.json").path) == 0)

        #expect(throws: CoreAuthError.unsafeStorage("link.json is a symlink")) { try directory.readFile("link.json") }

        try directory.writeFile("link.json", Data("secret".utf8))
        #expect(try Data(contentsOf: victim) == Data("untouched".utf8))
        var info = stat()
        #expect(lstat(file("link.json").path, &info) == 0)
        #expect((info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG))
        #expect(try directory.readFile("link.json") == Data("secret".utf8))
    }

    @Test func rejectsDanglingSymlinkFileAndCredentialSymlinkPoisoning() throws {
        let service = try fixture.makeService()
        _ = service
        let local = file(CoreAuthService.localCredentialFile, in: fixture.hostDirectory)
        let stolen = fixture.root.appendingPathComponent("attacker-controlled.json")
        try FileManager.default.moveItem(at: local, to: stolen)
        #expect(symlink(stolen.path, local.path) == 0)
        #expect(throws: CoreAuthError.unsafeStorage("\(CoreAuthService.localCredentialFile) is a symlink")) {
            try fixture.makeService()
        }
        try FileManager.default.removeItem(at: stolen)
        #expect(throws: CoreAuthError.unsafeStorage("\(CoreAuthService.localCredentialFile) is a symlink")) {
            try fixture.makeService()
        }
    }

    @Test func rejectsHardLinkedAndNonRegularFiles() throws {
        let directory = try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        try directory.writeFile("h.json", Data("x".utf8))
        #expect(link(file("h.json").path, fixture.root.appendingPathComponent("hard").path) == 0)
        #expect(throws: CoreAuthError.unsafeStorage("h.json has multiple hard links")) { try directory.readFile("h.json") }

        try FileManager.default.createDirectory(at: file("sub"), withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        #expect(throws: CoreAuthError.unsafeStorage("sub is not a regular file")) { try directory.readFile("sub") }
    }

    @Test func rejectsOversizedFilesAndBadNames() throws {
        let directory = try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        try directory.writeFile("big.json", Data(count: CoreAuthPrivateDirectory.maxFileBytes + 1))
        #expect(throws: CoreAuthError.unsafeStorage("big.json too large")) { try directory.readFile("big.json") }
        for name in ["", ".", "..", "a/b", "../x", String(repeating: "a", count: 65)] {
            #expect(throws: CoreAuthError.storage("invalid file name")) { try directory.writeFile(name, Data()) }
            #expect(throws: CoreAuthError.storage("invalid file name")) { try directory.readFile(name) }
        }
    }

    // MARK: 原子写

    @Test func writesAreAtomicReplacementsWithoutLeftovers() throws {
        let directory = try CoreAuthPrivateDirectory.openOrCreate(directoryURL)
        for index in 0..<20 { try directory.writeFile("c.json", Data("v\(index)".utf8)) }
        #expect(try directory.readFile("c.json") == Data("v19".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directoryURL.path) == ["c.json"])
        try directory.removeFile("c.json")
        try directory.removeFile("c.json")
        #expect(try directory.readFile("c.json") == nil)
    }

    // MARK: 服务启动：稳定身份 / 不静默重置

    @Test func serverIdentityAndLocalCredentialAreStableAcrossRestarts() throws {
        #expect(try CoreAuthService.loadLocalCredential(directory: fixture.hostDirectory) == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.hostDirectory.path))

        let first = try fixture.makeService()
        let second = try fixture.makeService()
        #expect(first.serverID == second.serverID)
        #expect(first.localCredential == second.localCredential)
        #expect(first.localCredential.keyID == "local")
        #expect(first.localCredential.secret.count == 32)
        #expect(try CoreAuthService.loadLocalCredential(directory: fixture.hostDirectory) == first.localCredential)

        // 另一个同账户进程（如 CLI）用只读加载的凭据也能通过认证。
        let external = try #require(try CoreAuthService.loadLocalCredential(directory: fixture.hostDirectory))
        #expect(try fixture.roundTrip(second, try fixture.makeSigner(external)).authenticated.principal == .local)
    }

    @Test func differentHostsGetDifferentIdentities() throws {
        let a = try fixture.makeService()
        let b = try fixture.makeService(directory: fixture.root.appendingPathComponent("b/auth"))
        #expect(a.serverID != b.serverID)
        #expect(a.localCredential.secret != b.localCredential.secret)
    }

    @Test func corruptedFilesFailClosedAndAreNotOverwritten() throws {
        let service = try fixture.makeService()
        let token = try fixture.pair(service)
        let devices = file(CoreAuthService.devicesFile, in: fixture.hostDirectory)
        let local = file(CoreAuthService.localCredentialFile, in: fixture.hostDirectory)
        let originalDevices = try Data(contentsOf: devices)
        let originalLocal = try Data(contentsOf: local)

        try Data("{not json".utf8).write(to: devices)
        #expect(throws: CoreAuthError.malformed(CoreAuthService.devicesFile)) { try fixture.makeService() }
        try Data("{not json".utf8).write(to: local)
        #expect(throws: CoreAuthError.malformed("credential file \(CoreAuthService.localCredentialFile)")) { try fixture.makeService() }
        #expect(try Data(contentsOf: devices) == Data("{not json".utf8))
        #expect(try Data(contentsOf: local) == Data("{not json".utf8))

        try originalDevices.write(to: devices)
        try originalLocal.write(to: local)
        let restored = try fixture.makeService()
        #expect(restored.pairedDevices().map(\.keyID) == [token.keyID])
    }

    @Test func devicesBoundToAnOldServerIdentityAreDroppedWhenLocalCredentialIsRecreated() throws {
        let service = try fixture.makeService()
        let token = try fixture.pair(service)
        try FileManager.default.removeItem(at: file(CoreAuthService.localCredentialFile, in: fixture.hostDirectory))
        let recreated = try fixture.makeService()
        #expect(recreated.serverID != service.serverID)
        #expect(recreated.pairedDevices().isEmpty)
        #expect(throws: CoreAuthError.unknownKey) { try fixture.roundTrip(recreated, try fixture.makeSigner(token)) }
    }

    @Test func duplicateOrReservedDeviceIDsInFileAreRejected() throws {
        let service = try fixture.makeService()
        let token = try fixture.pair(service)
        let devices = file(CoreAuthService.devicesFile, in: fixture.hostDirectory)
        var parsed = try CoreAuthJSON.decode(CoreAuthDeviceFile.self, from: Data(contentsOf: devices))
        parsed.devices.append(parsed.devices[0])
        try CoreAuthJSON.encode(parsed).write(to: devices)
        #expect(throws: CoreAuthError.malformed(CoreAuthService.devicesFile)) { try fixture.makeService() }

        parsed.devices = [CoreAuthDeviceRecord(keyID: "local", name: "x", secret: token.secret, createdAt: Date())]
        try CoreAuthJSON.encode(parsed).write(to: devices)
        #expect(throws: CoreAuthError.malformed(CoreAuthService.devicesFile)) { try fixture.makeService() }
    }

    @Test func clientCredentialRoundTripAndValidation() throws {
        let service = try fixture.makeService()
        let token = try fixture.pair(service)
        let directory = try CoreAuthPrivateDirectory.openOrCreate(fixture.clientDirectory)
        #expect(try directory.loadCredential() == nil)
        try directory.saveCredential(token)
        #expect(try directory.loadCredential() == token)

        var invalid = token
        invalid.secret = Data(count: 5)
        #expect(throws: CoreAuthError.malformed("credential")) { try directory.saveCredential(invalid, named: "bad.json") }
        try directory.writeFile("garbage.json", Data("nope".utf8))
        #expect(throws: CoreAuthError.malformed("credential file garbage.json")) { try directory.loadCredential(named: "garbage.json") }
    }
}
