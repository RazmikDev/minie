import Foundation
import MinieTesting
import Testing
@testable import MinieCore
@testable import MinieTools
@testable import MinieWorkflows

@Suite struct SystemInfoToolTests {
    // 2026-09-28 07:30:00 UTC = 09:30 CEST in Amsterdam.
    static let fixed = Date(timeIntervalSince1970: 1_790_580_600)
    static let amsterdam = TimeZone(identifier: "Europe/Amsterdam")!

    @Test func clockReportsLocalDateTimeZoneAndOffset() {
        let clock = ClockTool(now: { Self.fixed }, timeZone: Self.amsterdam, locale: Locale(identifier: "en_GB"))
        let output = clock.snapshot()
        #expect(output.iso8601 == "2026-09-28T09:30:00+02:00")
        #expect(output.weekday == "Monday")
        #expect(output.date == "Monday 28 September 2026" || output.date == "Monday, 28 September 2026")
        #expect(output.time == "09:30")
        #expect(output.utcOffset == "UTC+02:00")
        #expect(output.isDaylightSavingTime)
        #expect(output.timeZone == "Europe/Amsterdam")
        #expect(output.summary.contains("09:30"))
        #expect(output.summary.contains("Europe/Amsterdam"))
    }

    @Test func clockHandlesNegativeOffsets() {
        let clock = ClockTool(now: { Self.fixed }, timeZone: TimeZone(identifier: "America/Los_Angeles")!, locale: Locale(identifier: "en_US"))
        let output = clock.snapshot()
        #expect(output.utcOffset == "UTC-07:00")
        #expect(output.iso8601 == "2026-09-28T00:30:00-07:00")
    }

    @Test func localeDescribesUSSettings() {
        let output = LocaleInfoTool(locale: Locale(identifier: "en_US"), preferredLanguages: ["en-US"], timeZone: TimeZone(identifier: "America/New_York")!).snapshot()
        #expect(output.language == "English")
        #expect(output.region == "United States")
        #expect(output.currency?.hasPrefix("USD") == true)
        #expect(output.measurementSystem == "US customary")
        #expect(output.temperatureUnit == "Fahrenheit")
        #expect(!output.uses24HourClock)
        #expect(output.firstWeekday == "Sunday")
    }

    @Test func localeDescribesGermanSettingsInEnglish() {
        let output = LocaleInfoTool(locale: Locale(identifier: "de_DE"), preferredLanguages: ["de-DE", "en-US"], timeZone: Self.amsterdam).snapshot()
        #expect(output.language == "German")
        #expect(output.region == "Germany")
        #expect(output.currency?.hasPrefix("EUR") == true)
        #expect(output.measurementSystem == "metric")
        #expect(output.uses24HourClock)
        #expect(output.firstWeekday == "Monday")
        #expect(output.decimalSeparator == ",")
        #expect(output.summary.contains("preferred languages: German (Germany), English (United States)"))
    }

    /// A language/region override (English UI, Dutch region) is reported as such.
    @Test func localeReportsRegionOverride() {
        let output = LocaleInfoTool(locale: Locale(identifier: "en_US@rg=nlzzzz"), preferredLanguages: ["en-US"], timeZone: Self.amsterdam).snapshot()
        #expect(output.language == "English")
        #expect(output.regionCode == "NL")
        #expect(output.currency?.hasPrefix("EUR") == true)
    }

    @Test func computerSnapshotHasCoreFactsAndUnambiguousWording() {
        let output = ComputerInfoTool.snapshot()
        #expect(output.memoryGB > 0)
        #expect(output.operatingSystem.hasPrefix("macOS "))
        #expect(output.activeProcessors > 0)
        if let free = output.startupDiskFreeGB, let total = output.startupDiskTotalGB {
            #expect(free <= total, "free space must be measured on the data volume")
        }
        #expect(!output.summary.contains("free of"))
        #expect(output.summary.contains("uptime"))
    }

    @Test func uptimeFormatting() {
        #expect(ComputerInfoTool.formatUptime(59) == "0 min")
        #expect(ComputerInfoTool.formatUptime(3 * 3600 + 5 * 60) == "3 h 5 min")
        #expect(ComputerInfoTool.formatUptime(2 * 86_400 + 3600) == "2 days, 1 h")
    }
}

@Suite struct DateResolverTests {
    let resolver = DateResolverTool()

    @Test func resolvesRelativeExpressions() {
        let output = resolver.resolve("What day will it be in 10 days, and what was the date 3 weeks ago? Also two days ago.")
        let byPhrase = Dictionary(output.dates.map { ($0.phrase.lowercased(), $0.daysFromToday) }, uniquingKeysWith: { first, _ in first })
        #expect(byPhrase["in 10 days"] == 10)
        #expect(byPhrase["3 weeks ago"] == -21)
        #expect(byPhrase["two days ago"] == -2)
        #expect(output.summary.contains("10 days from today"))
    }

    @Test func tomorrowAndWeekdayNamesMatchTheCalendar() throws {
        let output = resolver.resolve("tomorrow")
        let tomorrow = try #require(output.dates.first)
        #expect(tomorrow.daysFromToday == 1)
        let expected = Calendar.current.date(byAdding: .day, value: 1, to: Date())!
        #expect(tomorrow.date.contains(expected.formatted(.dateTime.weekday(.wide))))
    }

    @Test func textWithoutDatesResolvesNothing() {
        #expect(resolver.resolve("Explain Swift actors in one sentence.").dates.isEmpty)
    }
}

@Suite struct EnvironmentContextTests {
    func respond(_ text: String, policy: SessionPolicy = SessionPolicy(interactive: false)) async -> (SessionResult, ModelRequest?) {
        let model = FakeModel(reply: "ok")
        let result = await run(WorkflowKind.chat, input: .null, policy: policy, model: model, text: text)
        return (result, model.requests.first { $0.templateID == "respond" })
    }

    @Test func everyAnswerKnowsTheTimeAndLocaleWithoutPrompting() async throws {
        let (result, request) = await respond("What time is it?")
        #expect(result.status == .completed)
        let instructions = try #require(request?.instructions)
        #expect(instructions.contains("Current date and time: It is "))
        #expect(instructions.contains("Language and region settings: Language: "))
        #expect(!instructions.contains("Computer: "))
        #expect(result.sources.contains { $0.identity == "system.clock" })
        #expect(result.effects.isEmpty)
        // Environment facts are trusted instructions, never mixed into the (untrusted) prompt.
        #expect(request?.prompt == "What time is it?")
    }

    @Test func computerFactsOnlyWhenAsked() async throws {
        let (_, asked) = await respond("How much memory does my Mac have?")
        #expect(asked?.instructions.contains("Computer: This Mac") == true)
        let (_, unrelated) = await respond("Write a haiku about autumn.")
        #expect(unrelated?.instructions.contains("Computer: ") == false)
    }

    @Test func resolvedDatesAreProvided() async throws {
        let (_, request) = await respond("What weekday is it in 10 days?")
        #expect(request?.instructions.contains("\"in 10 days\" is ") == true)
    }

    @Test func exhaustedToolBudgetStillAnswers() async throws {
        var policy = SessionPolicy(interactive: false)
        policy.budget.maxToolCalls = 0
        let (result, request) = await respond("What time is it?", policy: policy)
        #expect(result.status == .completed)
        #expect(request?.instructions.contains("Current date and time") == false)
    }

    @Test func computerTermDetection() {
        #expect(EnvironmentContext.asksAboutComputer("how much RAM do I have", history: []))
        #expect(EnvironmentContext.asksAboutComputer("and the battery?", history: []))
        #expect(EnvironmentContext.asksAboutComputer("what about now?", history: [ChatTurn(role: .user, text: "which chip is in my computer")]))
        #expect(!EnvironmentContext.asksAboutComputer("explain Swift macros", history: []))
    }
}
