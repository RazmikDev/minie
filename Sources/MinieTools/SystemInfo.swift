import Darwin
import Foundation
import MinieCore
#if os(macOS)
import IOKit.ps
import SystemConfiguration
#endif

/// Deterministic, effect-free facts about "now", this computer and its language/region settings.
///
/// These read only process/system metadata (no user files, no network), so they carry no permission-bearing effects.
/// Each output has a one-line `summary` suitable for a trusted model context block.

// MARK: - Clock

public struct ClockTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public init() {}
    }

    public struct Output: Codable, Sendable, Hashable {
        /// ISO 8601 with UTC offset, e.g. 2026-09-28T09:30:00+02:00.
        public var iso8601: String
        public var date: String
        public var time: String
        public var weekday: String
        public var timeZone: String
        public var timeZoneAbbreviation: String
        public var utcOffset: String
        public var isDaylightSavingTime: Bool
        public var weekOfYear: Int
        public var dayOfYear: Int
        public var unixTime: Int
        public var summary: String
    }

    public let descriptor = ToolDescriptor(
        name: "system.clock",
        purpose: "Current date, time, weekday and time zone.",
        capability: .system,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(1)
    )

    let now: @Sendable () -> Date
    let timeZone: TimeZone
    let locale: Locale

    public init(now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .current, locale: Locale = .current) {
        self.now = now
        self.timeZone = timeZone
        self.locale = locale
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects { .none }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        let output = snapshot()
        return ToolOutcome(output, sources: [SourceReference(kind: .tool, identity: descriptor.name, retrievedAt: now())])
    }

    public func snapshot() -> Output {
        let date = now()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = locale

        let iso = ISO8601DateFormatter()
        iso.timeZone = timeZone
        iso.formatOptions = [.withInternetDateTime]

        func format(_ style: Date.FormatStyle) -> String { date.formatted(style) }
        let base = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
        let dateText = format(base.year().month(.wide).day().weekday(.wide))
        let timeText = format(base.hour().minute())
        let weekday = format(base.weekday(.wide))

        let seconds = timeZone.secondsFromGMT(for: date)
        let offset = String(format: "UTC%@%02d:%02d", seconds >= 0 ? "+" : "-", abs(seconds) / 3600, abs(seconds) % 3600 / 60)
        let abbreviation = RuntimeConstants.zoneAbbreviation(timeZone, at: date, locale: locale)
        let dst = timeZone.isDaylightSavingTime(for: date)

        return Output(
            iso8601: iso.string(from: date),
            date: dateText,
            time: timeText,
            weekday: weekday,
            timeZone: timeZone.identifier,
            timeZoneAbbreviation: abbreviation,
            utcOffset: offset,
            isDaylightSavingTime: dst,
            weekOfYear: calendar.component(.weekOfYear, from: date),
            dayOfYear: calendar.ordinality(of: .day, in: .year, for: date) ?? 0,
            unixTime: Int(date.timeIntervalSince1970),
            summary: "It is \(dateText), \(timeText) \(abbreviation) (time zone \(timeZone.identifier), \(offset)\(dst ? ", daylight saving time" : "")), week \(calendar.component(.weekOfYear, from: date)) of the year."
        )
    }
}

// MARK: - Language and region

public struct LocaleInfoTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public init() {}
    }

    public struct Output: Codable, Sendable, Hashable {
        public var localeIdentifier: String
        public var language: String
        public var languageCode: String?
        public var region: String
        public var regionCode: String?
        public var preferredLanguages: [String]
        public var calendar: String
        public var firstWeekday: String
        public var currency: String?
        public var measurementSystem: String
        public var temperatureUnit: String
        public var uses24HourClock: Bool
        public var decimalSeparator: String?
        public var timeZone: String
        public var summary: String
    }

    public let descriptor = ToolDescriptor(
        name: "system.locale",
        purpose: "Language, region, calendar, currency, units and time zone settings.",
        capability: .system,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(1)
    )

    let locale: Locale
    let preferredLanguages: [String]
    let timeZone: TimeZone

    public init(locale: Locale = .current, preferredLanguages: [String] = Locale.preferredLanguages, timeZone: TimeZone = .current) {
        self.locale = locale
        self.preferredLanguages = preferredLanguages
        self.timeZone = timeZone
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects { .none }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        ToolOutcome(snapshot(), sources: [SourceReference(kind: .tool, identity: descriptor.name, retrievedAt: Date())])
    }

    public func snapshot() -> Output {
        // Describe settings in English so the model reads them reliably, whatever the UI language is.
        let english = Locale(identifier: "en_US")
        let languageCode = locale.language.languageCode?.identifier
        let regionCode = locale.region?.identifier
        let language = locale.language.languageCode.flatMap { english.localizedString(forLanguageCode: $0.identifier) } ?? "unknown"
        let region = regionCode.flatMap { english.localizedString(forRegionCode: $0) } ?? "unknown"
        let preferred = preferredLanguages.map { english.localizedString(forIdentifier: $0) ?? $0 }

        let calendarName = english.localizedString(for: locale.calendar.identifier) ?? "\(locale.calendar.identifier)"
        let weekdays = english.calendar.weekdaySymbols
        let firstWeekday = weekdays[(locale.firstDayOfWeek.calendarIndex - 1) % 7]

        let measurement = switch locale.measurementSystem {
        case .us: "US customary"
        case .uk: "UK imperial"
        default: "metric"
        }
        let temperature = locale.measurementSystem == .us ? "Fahrenheit" : "Celsius"
        let hourTemplate = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale) ?? "H"
        let uses24Hour = !hourTemplate.contains("a")
        let currency = locale.currency.map { code in
            "\(code.identifier)" + (english.localizedString(forCurrencyCode: code.identifier).map { " (\($0))" } ?? "")
        }

        var summary = "Language: \(language)"
        if let languageCode { summary += " [\(languageCode)]" }
        summary += "; region: \(region)"
        if let regionCode { summary += " [\(regionCode)]" }
        if preferred.count > 1 { summary += "; preferred languages: \(preferred.prefix(4).joined(separator: ", "))" }
        summary += "; \(measurement) units, \(temperature); \(uses24Hour ? "24-hour" : "12-hour") clock"
        if let currency { summary += "; currency \(currency)" }
        summary += "; calendar \(calendarName); week starts \(firstWeekday); time zone \(timeZone.identifier)."

        return Output(
            localeIdentifier: locale.identifier,
            language: language,
            languageCode: languageCode,
            region: region,
            regionCode: regionCode,
            preferredLanguages: preferredLanguages,
            calendar: calendarName,
            firstWeekday: firstWeekday,
            currency: currency,
            measurementSystem: measurement,
            temperatureUnit: temperature,
            uses24HourClock: uses24Hour,
            decimalSeparator: locale.decimalSeparator,
            timeZone: timeZone.identifier,
            summary: summary
        )
    }
}

extension Locale.Weekday {
    /// 1 = Sunday … 7 = Saturday, matching `Calendar.weekdaySymbols`.
    var calendarIndex: Int {
        switch self {
        case .sunday: 1
        case .monday: 2
        case .tuesday: 3
        case .wednesday: 4
        case .thursday: 5
        case .friday: 6
        case .saturday: 7
        @unknown default: 2
        }
    }
}

// MARK: - Computer

public struct ComputerInfoTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public init() {}
    }

    public struct Output: Codable, Sendable, Hashable {
        public var computerName: String?
        /// Marketing name, e.g. "MacBook Pro (14-inch, Nov 2024)".
        public var productName: String?
        public var modelIdentifier: String?
        public var chip: String?
        public var architecture: String
        public var performanceCores: Int?
        public var efficiencyCores: Int?
        public var activeProcessors: Int
        public var memoryGB: Int
        public var operatingSystem: String
        public var uptime: String
        public var startupDiskFreeGB: Double?
        public var startupDiskTotalGB: Double?
        public var power: String?
        public var batteryPercent: Int?
        public var lowPowerMode: Bool
        public var thermalState: String
        public var summary: String
    }

    public let descriptor = ToolDescriptor(
        name: "system.computer",
        purpose: "This Mac's model, chip, memory, macOS version, storage, power and uptime.",
        capability: .system,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(2)
    )

    public init() {}

    public func effects(for arguments: Arguments) throws -> ToolEffects { .none }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        ToolOutcome(Self.snapshot(), sources: [SourceReference(kind: .tool, identity: descriptor.name, retrievedAt: Date())])
    }

    public static func snapshot() -> Output {
        let info = ProcessInfo.processInfo
        let version = info.operatingSystemVersion
        let build = sysctlString("kern.osversion").map { " (\($0))" } ?? ""
        let os = RuntimeConstants.operatingSystemName(version) + build
        let chip = sysctlString("machdep.cpu.brand_string")
        let model = sysctlString("hw.model")
        let performance = sysctlInt("hw.perflevel0.physicalcpu")
        let efficiency = sysctlInt("hw.perflevel1.physicalcpu")
        let memoryGB = Int(info.physicalMemory >> 30)
        let disk = startupDisk()
        let power = powerSource()
        let thermal = switch info.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }

        let product = productName()
        var summary = "This Mac"
        if let name = computerName() { summary += " (\"\(name)\")" }
        switch (product, model) {
        case let (product?, model?): summary += " is a \(product) [\(model)]"
        case let (nil, model?): summary += " is a \(model)"
        default: break
        }
        if let chip { summary += " with an \(chip)" }
        if let performance, let efficiency {
            summary += " (\(performance) performance + \(efficiency) efficiency cores)"
        } else {
            summary += " (\(info.activeProcessorCount) cores)"
        }
        summary += ", \(memoryGB) GB memory, running \(os)"
        if let disk {
            // Labeled figures: "X free of Y" was easy for the small model to swap.
            summary += "; startup disk capacity \(String(format: "%.0f", disk.total)) GB, available (free) space \(String(format: "%.0f", disk.free)) GB"
        }
        if let power {
            if power.source == "battery" {
                summary += "; running on battery power\(power.percent.map { " (\($0)% remaining)" } ?? "")"
            } else {
                summary += "; plugged in to a power adapter, not running on battery"
                if let percent = power.percent { summary += " (battery \(percent)%\(power.charging ? ", charging" : ""))" }
            }
        }
        if info.isLowPowerModeEnabled { summary += "; Low Power Mode on" }
        summary += "; time since the last restart (uptime): \(formatUptime(info.systemUptime))."

        return Output(
            computerName: computerName(),
            productName: product,
            modelIdentifier: model,
            chip: chip,
            architecture: machine(),
            performanceCores: performance,
            efficiencyCores: efficiency,
            activeProcessors: info.activeProcessorCount,
            memoryGB: memoryGB,
            operatingSystem: os,
            uptime: formatUptime(info.systemUptime),
            startupDiskFreeGB: disk.map { ($0.free * 10).rounded() / 10 },
            startupDiskTotalGB: disk.map { ($0.total * 10).rounded() / 10 },
            power: power?.source,
            batteryPercent: power?.percent,
            lowPowerMode: info.isLowPowerModeEnabled,
            thermalState: thermal,
            summary: summary
        )
    }

    static func formatUptime(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let days = total / 86_400
        let hours = total % 86_400 / 3600
        let minutes = total % 3600 / 60
        if days > 0 { return "\(days) day\(days == 1 ? "" : "s"), \(hours) h" }
        if hours > 0 { return "\(hours) h \(minutes) min" }
        return "\(minutes) min"
    }

    /// Free space as `df` reports it, measured on the volume holding the user's data. `/` is the sealed system
    /// volume, and "available for important usage" includes purgeable space, which can exceed the volume size.
    static func startupDisk() -> (free: Double, total: Double)? {
        let values = try? FileManager.default.homeDirectoryForCurrentUser.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        guard let free = values?.volumeAvailableCapacity, let total = values?.volumeTotalCapacity else { return nil }
        return (Double(free) / 1e9, Double(total) / 1e9)
    }

    static func productName() -> String? {
        #if os(macOS)
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let data = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data else {
            return nil
        }
        let name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        return name.isEmpty ? nil : name
        #else
        return nil
        #endif
    }

    static func computerName() -> String? {
        #if os(macOS)
        return SCDynamicStoreCopyComputerName(nil, nil) as String?
        #else
        return nil
        #endif
    }

    static func powerSource() -> (source: String, percent: Int?, charging: Bool)? {
        #if os(macOS)
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        let providing = (IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?) ?? kIOPSACPowerValue
        let source = providing == kIOPSBatteryPowerValue ? "battery" : "power adapter"
        for item in sources {
            guard let description = IOPSGetPowerSourceDescription(blob, item)?.takeUnretainedValue() as? [String: Any],
                  (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            let current = description[kIOPSCurrentCapacityKey] as? Int
            let maximum = description[kIOPSMaxCapacityKey] as? Int
            let percent = current.flatMap { current in maximum.map { $0 > 0 ? current * 100 / $0 : current } }
            return (source, percent, (description[kIOPSIsChargingKey] as? Bool) ?? false)
        }
        // Desktop Macs have no internal battery.
        return (source, nil, false)
        #else
        return nil
        #endif
    }

    static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
}

// MARK: - Date resolution

/// Resolves date expressions in text ("tomorrow", "in 10 days", "next Friday", "3 weeks ago", "14 March 2027")
/// against the current date, so day-of-week and date arithmetic never depend on the model.
public struct DateResolverTool: MinieTool {
    public struct Arguments: Codable, Sendable {
        public var text: String
        public init(text: String) { self.text = text }
    }

    public struct Resolved: Codable, Sendable, Hashable {
        public var phrase: String
        public var date: String
        public var iso8601Date: String
        /// Whole calendar days from today; negative for the past.
        public var daysFromToday: Int
    }

    public struct Output: Codable, Sendable, Hashable {
        public var dates: [Resolved]
        public var summary: String
    }

    public let descriptor = ToolDescriptor(
        name: "system.dates",
        purpose: "Resolve relative and absolute dates mentioned in text.",
        capability: .system,
        maximumRisk: .readOnly,
        retrySafety: .readOnly,
        timeout: .seconds(1)
    )

    let now: @Sendable () -> Date
    let timeZone: TimeZone
    let locale: Locale

    public init(now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .current, locale: Locale = .current) {
        self.now = now
        self.timeZone = timeZone
        self.locale = locale
    }

    public func effects(for arguments: Arguments) throws -> ToolEffects { .none }

    public func describe(_ arguments: Arguments) -> String { "resolve dates" }

    public func execute(_ arguments: Arguments, context: ToolExecutionContext) async throws -> ToolOutcome<Output> {
        ToolOutcome(resolve(arguments.text), sources: [SourceReference(kind: .tool, identity: descriptor.name, retrievedAt: now())])
    }

    public func resolve(_ text: String) -> Output {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let reference = now()
        let today = calendar.startOfDay(for: reference)
        var found: [(String, Date)] = []

        // NSDataDetector resolves relative phrases against the real system clock and time zone, not `now`.
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) {
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let date = match.date, let range = Range(match.range, in: text) else { continue }
                found.append((String(text[range]), date))
            }
        }
        // NSDataDetector does not handle "N days/weeks/months/years ago".
        let numbers = ["a": 1, "an": 1, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12]
        if let regex = try? NSRegularExpression(pattern: #"\b(\d+|a|an|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)\s+(day|week|month|year)s?\s+ago\b"#, options: .caseInsensitive) {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let whole = Range(match.range, in: text), let countRange = Range(match.range(at: 1), in: text),
                      let unitRange = Range(match.range(at: 2), in: text) else { continue }
                let countText = text[countRange].lowercased()
                guard let count = Int(countText) ?? numbers[countText] else { continue }
                let component: Calendar.Component = switch text[unitRange].lowercased() {
                case "day": .day
                case "week": .weekOfYear
                case "month": .month
                default: .year
                }
                if let date = calendar.date(byAdding: component, value: -count, to: reference) {
                    found.append((String(text[whole]), date))
                }
            }
        }

        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).year().month(.wide).day().weekday(.wide)
        let iso = Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day()
        // Each phrase once: a text that repeats a request ("… yesterday. The user wrote: … yesterday") names it twice.
        var seen = Set<String>()
        let resolved = found.map { phrase, date in
            Resolved(
                phrase: phrase,
                date: date.formatted(style),
                iso8601Date: date.formatted(iso),
                daysFromToday: calendar.dateComponents([.day], from: today, to: calendar.startOfDay(for: date)).day ?? 0
            )
        }.filter { seen.insert($0.phrase.lowercased() + " " + $0.iso8601Date).inserted }
        let summary = resolved.map { item in
            let relative = switch item.daysFromToday {
            case 0: "today"
            case 1: "tomorrow"
            case -1: "yesterday"
            case let days where days > 0: "\(days) days from today"
            case let days: "\(-days) days ago"
            }
            // The ISO form is how Git logs and file dates write it, so the model can match "yesterday" to a log line.
            return "\"\(item.phrase)\" is \(item.date) (\(item.iso8601Date), \(relative))"
        }.joined(separator: "; ")
        return Output(dates: resolved, summary: summary)
    }
}
