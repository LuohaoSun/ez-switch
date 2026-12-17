import CryptoKit
import Foundation
import Security

// 代码签名校验。任何核心在被「执行」（包括 --version 探测）之前都必须先通过这里。

protocol CoreCodeVerifying: Sendable {
    /// 校验 `url` 处的可执行文件是否满足策略；不满足则抛 `CoreSupervisorError.signatureRejected`。
    func verify(executableAt url: URL, kind: CoreSourceKind, policy: CoreSigningPolicy) throws -> CoreSignerInfo
}

struct SecurityCoreCodeVerifier: CoreCodeVerifying {
    func verify(executableAt url: URL, kind: CoreSourceKind, policy: CoreSigningPolicy) throws -> CoreSignerInfo {
        var created: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, SecCSFlags(), &created)
        guard createStatus == errSecSuccess, let code = created else {
            throw CoreSupervisorError.signatureRejected("无法读取代码签名（OSStatus \(createStatus)）")
        }

        switch policy {
        case .requirement(let text):
            try check(code, requirementText: text)
        case .sameTeamAsHost(let identifier):
            guard let team = Self.hostTeamID() else {
                throw CoreSupervisorError.signatureRejected("宿主 App 没有 Team ID（ad-hoc/未签名），无法按同一签名者校验")
            }
            try check(code, requirementText: CoreSigningPolicy.requirementText(teamID: team, identifier: identifier))
        case .bundledOnly:
            guard kind == .bundled else {
                throw CoreSupervisorError.signatureRejected("bundledOnly 策略只信任随 App 内置的核心")
            }
            // 没有 requirement：ad hoc 没有可比对的身份。这里只要求签名存在且完整
            // （未签名 → errSecCSUnsigned；任何一页被改动 → 页哈希不符），所有架构都要通过。
            try check(code, requirementText: nil)
            guard Self.signerInfo(of: code).cdHash != nil else {
                throw CoreSupervisorError.signatureRejected("代码签名中没有 CDHash")
            }
        case .developmentUnsignedBundled:
            #if DEBUG
            guard kind == .bundled else {
                throw CoreSupervisorError.signatureRejected("开发期策略只适用于随 App 内置的核心")
            }
            #else
            throw CoreSupervisorError.signatureRejected("开发期策略在 Release 构建中不可用")
            #endif
        }
        return Self.signerInfo(of: code)
    }

    /// `requirementText == nil`：只校验签名完整性，不比对签名者。
    private func check(_ code: SecStaticCode, requirementText: String?) throws {
        var requirement: SecRequirement?
        if let requirementText {
            guard SecRequirementCreateWithString(requirementText as CFString, SecCSFlags(), &requirement) == errSecSuccess,
                  requirement != nil else {
                throw CoreSupervisorError.signatureRejected("签名要求（requirement）语法无效")
            }
        }
        var errors: Unmanaged<CFError>?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures | kSecCSStrictValidate))
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &errors)
        guard status == errSecSuccess else {
            let reason = errors?.takeRetainedValue().localizedDescription ?? "OSStatus \(status)"
            throw CoreSupervisorError.signatureRejected(reason)
        }
    }

    static func signerInfo(of code: SecStaticCode) -> CoreSignerInfo {
        var cfInfo: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &cfInfo) == errSecSuccess,
              let info = cfInfo as? [String: Any] else { return CoreSignerInfo() }
        let hash = (info[kSecCodeInfoUnique as String] as? Data)?.map { String(format: "%02x", $0) }.joined()
        return CoreSignerInfo(identifier: info[kSecCodeInfoIdentifier as String] as? String,
                              teamID: info[kSecCodeInfoTeamIdentifier as String] as? String,
                              cdHash: hash)
    }

    /// 当前进程（前端 App）的 Team ID；ad-hoc/未签名为 nil。
    static func hostTeamID() -> String? {
        var dynamicCode: SecCode?
        var staticCode: SecStaticCode?
        guard SecCodeCopySelf(SecCSFlags(), &dynamicCode) == errSecSuccess, let dynamicCode,
              SecCodeCopyStaticCode(dynamicCode, SecCSFlags(), &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        return signerInfo(of: staticCode).teamID
    }
}

// MARK: - 文件级检查

enum CoreFileChecks {
    /// 常规文件（非符号链接、非目录、非设备），大小在合理范围内。
    static func requireRegularFile(_ url: URL, maxBytes: Int64) throws -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw CoreSupervisorError.sourceNotFound(url.path)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw CoreSupervisorError.unsafeSource("必须是常规文件，不接受符号链接或目录：\(url.lastPathComponent)")
        }
        guard info.st_size > 0, Int64(info.st_size) <= maxBytes else {
            throw CoreSupervisorError.unsafeSource("文件大小不合理（\(info.st_size) 字节）")
        }
        return Int64(info.st_size)
    }

    /// 只接受 64 位 Mach-O（含 universal）。脚本、文本等一律拒绝，
    /// 这也保证 `proc_pidpath` 返回的就是核心本身的路径，而不是解释器。
    static func requireMachO(_ url: URL) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw CoreSupervisorError.notExecutableMachO("无法读取 \(url.lastPathComponent)")
        }
        defer { try? handle.close() }
        let magic = [UInt8]((try? handle.read(upToCount: 4)) ?? Data())
        let accepted: [[UInt8]] = [
            [0xCF, 0xFA, 0xED, 0xFE],   // MH_MAGIC_64（小端）
            [0xCA, 0xFE, 0xBA, 0xBE],   // FAT_MAGIC
            [0xCA, 0xFE, 0xBA, 0xBF],   // FAT_MAGIC_64
        ]
        guard accepted.contains(magic) else {
            throw CoreSupervisorError.notExecutableMachO(url.lastPathComponent)
        }
    }

    static func sha256(of url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw CoreSupervisorError.io("无法读取 \(url.lastPathComponent)")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
