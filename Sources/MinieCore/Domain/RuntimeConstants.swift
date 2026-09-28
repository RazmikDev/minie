import Darwin
import Foundation

/// Facts fixed when the Minie process starts. Captured once, passed to every task through the runtime
/// environment, and given to agents as trusted context so they never have to guess them.
public struct RuntimeConstants: Codable, Sendable, Hashable {
    public var startedAt: Date
    public var workingDirectory: String
    public var homeDirectory: String
    public var timeZone: String
    public var locale: String
    public var operatingSystem: String
    public var version: String
    public var interface: InterfaceKind
    public var processID: Int32

    public init(
        startedAt: Date,
        workingDirectory: String,
        homeDirectory: String,
        timeZone: String,
        locale: String,
        operatingSystem: String,
        version: String,
        interface: InterfaceKind,
        processID: Int32
    ) {
        self.startedAt = startedAt
        self.workingDirectory = workingDirectory
        self.homeDirectory = homeDirectory
        self.timeZone = timeZone
        self.locale = locale
        self.operatingSystem = operatingSystem
        self.version = version
        self.interface = interface
        self.processID = processID
    }

    /// Captures the constants of the current process. Call as early as possible after launch.
    public static func capture(interface: InterfaceKind, version: String, workingDirectory: String? = nil, now: Date = Date()) -> RuntimeConstants {
        let info = ProcessInfo.processInfo
        let os = info.operatingSystemVersion
        let directory = workingDirectory ?? FileManager.default.currentDirectoryPath
        return RuntimeConstants(
            startedAt: now,
            workingDirectory: trimmingTrailingSlash(URL(filePath: directory).standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false)),
            homeDirectory: trimmingTrailingSlash(FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)),
            timeZone: TimeZone.current.identifier,
            locale: Locale.current.identifier,
            operatingSystem: "macOS \(os.majorVersion).\(os.minorVersion)\(os.patchVersion > 0 ? ".\(os.patchVersion)" : "")",
            version: version,
            interface: interface,
            processID: getpid()
        )
    }

    static func trimmingTrailingSlash(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Start time in the captured time zone, e.g. "Mon 28 Sep 2026 11:40:12 CEST".
    public var startedAtText: String {
        let zone = TimeZone(identifier: timeZone) ?? .current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "EEE d MMM yyyy HH:mm:ss"
        return formatter.string(from: startedAt) + " " + Self.zoneAbbreviation(zone, at: startedAt, locale: Locale(identifier: locale))
    }

    /// A readable zone abbreviation ("CEST", "EDT"). Foundation only knows abbreviations common in a locale's
    /// region (en_US has EDT but renders CEST as GMT+2), so try the user's locale, then en_GB and en_US, and fall
    /// back to the GMT offset.
    public static func zoneAbbreviation(_ zone: TimeZone, at date: Date, locale: Locale = .current) -> String {
        var fallback = zone.abbreviation(for: date) ?? zone.identifier
        for candidate in [locale, Locale(identifier: "en_GB"), Locale(identifier: "en_US")] {
            let formatter = DateFormatter()
            formatter.locale = candidate
            formatter.timeZone = zone
            formatter.dateFormat = "zzz"
            let text = formatter.string(from: date)
            if !text.hasPrefix("GMT"), !text.hasPrefix("UTC") { return text }
            if text != "GMT" { fallback = text }
        }
        return fallback
    }

    /// One compact line for trusted model context.
    public func summary(now: Date = Date()) -> String {
        let mode = interface == .chat ? "chat session" : interface == .app ? "app session" : "command-line run"
        // "running for N min" rather than "(N min ago)" next to a clock time, which the small model misread.
        return "Minie \(version) \(mode) started \(startedAtText), running for \(runningFor(now: now)) · working folder (.) \(workingDirectory) · home (~) \(homeDirectory) · time zone \(timeZone) · locale \(locale) · \(operatingSystem)"
    }

    public func runningFor(now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(startedAt)))
        if seconds < 60 { return "less than a minute" }
        if seconds < 3600 { return "\(seconds / 60) minute\(seconds / 60 == 1 ? "" : "s")" }
        let hours = seconds / 3600
        let minutes = seconds % 3600 / 60
        return "\(hours) hour\(hours == 1 ? "" : "s") \(minutes) minute\(minutes == 1 ? "" : "s")"
    }
}
