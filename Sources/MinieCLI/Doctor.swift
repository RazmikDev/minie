import Darwin
import Foundation
import MinieCore
import MinieModels
import MinieTools
import Security

/// Deterministic capability and configuration diagnostics (spec §23). Never prints credentials or content.
enum Doctor {
    struct Check: Encodable {
        enum Status: String, Encodable {
            case ok, info, unavailable, unsupported

            var mark: String {
                switch self {
                case .ok: "✓"
                case .info: "·"
                case .unavailable, .unsupported: "✗"
                }
            }
        }

        var name: String
        var status: Status
        var detail: String
    }

    static func run(format: OutputFormat, storePath: String?, storeError: String?) async -> Int32 {
        var checks: [Check] = []
        let info = ProcessInfo.processInfo
        let version = info.operatingSystemVersion
        let osOK = version.majorVersion >= 27
        checks.append(Check(name: "macOS", status: osOK ? .ok : .unsupported, detail: info.operatingSystemVersionString))
        let computer = ComputerInfoTool.snapshot()
        let arch = computer.architecture
        checks.append(Check(name: "architecture", status: arch.hasPrefix("arm64") ? .ok : .unsupported, detail: arch))
        checks.append(Check(name: "computer", status: .info, detail: [computer.productName, computer.modelIdentifier].compactMap { $0 }.joined(separator: " · ")))
        checks.append(Check(name: "chip", status: .info, detail: computer.chip ?? "unknown"))
        checks.append(Check(name: "memory", status: .info, detail: "\(computer.memoryGB) GB"))

        let model = AppleModelClient()
        switch await model.availability() {
        case .available:
            checks.append(Check(name: "local model", status: .ok, detail: "\(model.variantName), context \(await model.contextSize()) tokens"))
        case .unavailable(let reason), .permissionRequired(let reason):
            checks.append(Check(name: "local model", status: .unavailable, detail: reason))
        }
        let locale = LocaleInfoTool().snapshot()
        checks.append(Check(
            name: "locale",
            status: model.supportsCurrentLocale ? .ok : .unsupported,
            detail: "\(locale.language), region \(locale.region) (\(locale.localeIdentifier))" + (model.supportsCurrentLocale ? "" : " — not supported by the local model")
        ))
        checks.append(Check(name: "time zone", status: .info, detail: ClockTool().snapshot().timeZone + " " + ClockTool().snapshot().utcOffset))
        checks.append(Check(name: "inference", status: .ok, detail: "on-device only; no cloud model is configured"))

        if let git = ProcessEnvironment.resolve("git") {
            checks.append(Check(name: "git", status: .ok, detail: git))
        } else {
            checks.append(Check(name: "git", status: .unavailable, detail: "not found on PATH; Git features disabled"))
        }
        checks.append(Check(name: "commands", status: CommandSandbox.isAvailable ? .ok : .unavailable, detail: CommandSandbox.isAvailable
            ? "read-only programs run sandboxed without asking (no writes, no network); others ask first"
            : "sandbox-exec not found; every command asks first"))
        checks.append(Check(name: "web pages", status: .ok, detail: "HTTPS fetch; asks before contacting each site; local addresses refused"))
        if FileManager.default.isExecutableFile(atPath: BrowserPageTool.driver) {
            checks.append(Check(name: "browser", status: .info, detail: "Safari via safaridriver for pages that need JavaScript; first use needs `safaridriver --enable`"))
        } else {
            checks.append(Check(name: "browser", status: .unavailable, detail: "safaridriver not found; pages that need JavaScript cannot be read"))
        }
        checks.append(Check(name: "search", status: .unavailable, detail: "no search provider configured (not implemented yet)"))
        checks.append(Check(name: "network policy", status: .info, detail: "ask before access (default)"))
        if let storePath {
            checks.append(Check(name: "history store", status: .ok, detail: storePath))
        } else {
            checks.append(Check(name: "history store", status: .unavailable, detail: storeError ?? "unavailable"))
        }
        checks.append(Check(name: "code signing", status: .info, detail: signingState()))
        checks.append(Check(name: "sandbox", status: .info, detail: info.environment["APP_SANDBOX_CONTAINER_ID"] == nil ? "not sandboxed" : "sandboxed"))
        checks.append(Check(name: "terminal", status: .info, detail: TerminalPrompter.isAvailable ? "interactive approvals available" : "no controlling terminal; approvals return permissionRequired"))

        switch format {
        case .json, .jsonl:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            struct Report: Encodable { var schemaVersion = 1; var checks: [Check] }
            if let data = try? encoder.encode(Report(checks: checks)) {
                standardOutput.write(String(decoding: data, as: UTF8.self) + "\n")
            }
        case .text, .markdown:
            let width = checks.map(\.name.count).max() ?? 10
            for check in checks {
                let padded = check.name.padding(toLength: width, withPad: " ", startingAt: 0)
                standardOutput.write("\(check.status.mark) \(padded)  \(check.detail)\n")
            }
        }
        return osOK && arch.hasPrefix("arm64") ? ExitCode.completed : ExitCode.unavailable
    }

    static func signingState() -> String {
        let url = URL(filePath: CommandLine.arguments[0]).resolvingSymlinksInPath() as CFURL
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code else { return "unknown" }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let dictionary = information as? [String: Any] else { return "unsigned" }
        let flags = (dictionary[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        if flags & 0x2 != 0 { return "ad-hoc signed (development build)" }
        if let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String { return "signed, team \(team)" }
        return "signed"
    }
}
