import Foundation
import XCTest
@testable import Acouplet

final class SettingsStoreTests: XCTestCase {
    @MainActor
    func testAppLanguageStoresOnlySupportedChoicesInItsOwnDomain() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let inheritedName = suiteName + ".inherited"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let inherited = try XCTUnwrap(UserDefaults(suiteName: inheritedName))
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            inherited.removePersistentDomain(forName: inheritedName)
        }
        inherited.set(["zh-Hans"], forKey: "AppleLanguages")
        defaults.addSuite(named: inheritedName)
        let inheritedLanguages = defaults.stringArray(forKey: "AppleLanguages")
        XCTAssertNotNil(inheritedLanguages)
        let systemLanguage = AppLanguage(preferredLanguages: Locale.preferredLanguages)
        let settings = SettingsStore(defaults: defaults, preferencesDomain: suiteName)
        XCTAssertEqual(settings.appLanguage, systemLanguage)
        XCTAssertFalse(settings.appLanguageNeedsRestart)
        XCTAssertNil(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"])

        XCTAssertEqual(Set(AppLanguage.allCases), [.simplifiedChinese, .english])
        for language in AppLanguage.allCases {
            settings.setAppLanguage(language)
            XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String], [language.rawValue])
            XCTAssertEqual(settings.appLanguageNeedsRestart, language != systemLanguage)
            let reopened = SettingsStore(defaults: defaults, preferencesDomain: suiteName)
            XCTAssertEqual(reopened.appLanguage, language)
            XCTAssertFalse(reopened.appLanguageNeedsRestart)
        }

        defaults.removeObject(forKey: "AppleLanguages")
        settings.refreshAppLanguage()
        XCTAssertEqual(settings.appLanguage, systemLanguage)
        XCTAssertFalse(settings.appLanguageNeedsRestart)
        XCTAssertEqual(defaults.stringArray(forKey: "AppleLanguages"), inheritedLanguages)
        XCTAssertEqual(inherited.persistentDomain(forName: inheritedName)?["AppleLanguages"] as? [String], ["zh-Hans"])
    }

    @MainActor
    func testAppLanguagePreservesRegionalOverridesAndRefreshesExternalChanges() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(["zh-CN", "en-GB"], forKey: "AppleLanguages")
        let settings = SettingsStore(defaults: defaults, preferencesDomain: suiteName)
        XCTAssertEqual(settings.appLanguage, .simplifiedChinese)
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String], ["zh-CN", "en-GB"])
        XCTAssertFalse(settings.appLanguageNeedsRestart)

        defaults.set(["en-GB"], forKey: "AppleLanguages")
        settings.refreshAppLanguage()
        XCTAssertEqual(settings.appLanguage, .english)
        XCTAssertTrue(settings.appLanguageNeedsRestart)
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName)?["AppleLanguages"] as? [String], ["en-GB"])
        settings.setAppLanguage(.simplifiedChinese)
        XCTAssertFalse(settings.appLanguageNeedsRestart)

        defaults.removeObject(forKey: "AppleLanguages")
        settings.refreshAppLanguage()
        let systemLanguage = AppLanguage(preferredLanguages: Locale.preferredLanguages)
        XCTAssertEqual(settings.appLanguage, systemLanguage)
        XCTAssertEqual(settings.appLanguageNeedsRestart, systemLanguage != .simplifiedChinese)
    }

    @MainActor
    func testAppLanguageHandlesInvalidPreferencesWithoutRewritingThem() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("tr", forKey: "AppleLanguages")
        let original = defaults.persistentDomain(forName: suiteName) as NSDictionary?
        let settings = SettingsStore(defaults: defaults, preferencesDomain: suiteName)
        XCTAssertEqual(settings.appLanguage, AppLanguage(preferredLanguages: Locale.preferredLanguages))
        XCTAssertEqual(defaults.persistentDomain(forName: suiteName) as NSDictionary?, original)
        XCTAssertEqual(AppLanguage(preferredLanguages: []), AppLanguage(preferredLanguages: Locale.preferredLanguages))
        XCTAssertEqual(AppLanguage(preferredLanguages: ["fr", "zh-CN"]), .simplifiedChinese)
        XCTAssertEqual(AppLanguage(preferredLanguages: ["fr"]), .english)
        XCTAssertEqual(AppLanguage(preferredLanguages: ["tr-TR"]), .english)
    }

    @MainActor
    func testSystemAccentDefaultsOnAndExplicitChoicePersists() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaults: defaults, preferencesDomain: suiteName)
        XCTAssertTrue(settings.useSystemAccentColor)
        XCTAssertNil(defaults.object(forKey: "preferences.useSystemAccentColor"))
        settings.useSystemAccentColor = false
        XCTAssertFalse(SettingsStore(defaults: defaults, preferencesDomain: suiteName).useSystemAccentColor)
        settings.useSystemAccentColor = true
        XCTAssertTrue(SettingsStore(defaults: defaults, preferencesDomain: suiteName).useSystemAccentColor)
    }

    @MainActor
    func testLegacyPreferencesMigrateOnceWithoutReplacingCurrentValuesOrUpdatePolicy() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let draft = EqualizerSettings(clearBass: 4, bands: [1, 2, 3, 4, 5])
        let profile = SavedEqualizerProfile(id: UUID(), name: "Night", settings: draft)
        let identity = try XCTUnwrap(SonyBLEIdentity.VerifiedDevice(classicAddress: "02:00:00:00:00:01",
                                                                  model: .wfXM5, hash: "12345678", peripheralIdentifier: nil))
        let history = Data("history".utf8)
        let legacy: [String: Any] = [
            "preferences.reconnectAutomatically": false,
            "preferences.showBatteryInMenuBar": true,
            "preferences.customEqualizerDraft": try JSONEncoder().encode(draft),
            "preferences.equalizerProfiles": try JSONEncoder().encode([profile]),
            "headphones.verifiedIdentities": [identity.classicAddress: identity.propertyList],
            "notifications.lowBatteryHistory": history,
            "firmwareUpdate.fixture.notified": "1.2.3",
            "SUEnableAutomaticChecks": false,
            "SUAutomaticallyUpdate": true,
            "SUFeedURL": "https://example.invalid/appcast.xml",
            "SUSkippedVersion": "56",
            "NSWindow Frame about": "old frame",
        ]
        defaults.set(false, forKey: "preferences.showBatteryInMenuBar")
        SettingsStore.migrateLegacyPreferences(from: legacy, to: defaults, bundleIdentifier: "dev.baglayan.Acouplet")
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.reconnectAutomatically)
        XCTAssertFalse(settings.showBatteryInMenuBar)
        XCTAssertEqual(settings.customEqualizerDraft, draft)
        XCTAssertEqual(settings.equalizerProfiles, [profile])
        XCTAssertEqual(SonyBLEIdentity.savedDevices(in: defaults)[identity.classicAddress], identity)
        XCTAssertEqual(defaults.data(forKey: "notifications.lowBatteryHistory"), history)
        XCTAssertEqual(defaults.string(forKey: "firmwareUpdate.fixture.notified"), "1.2.3")
        XCTAssertEqual(defaults.object(forKey: "SUEnableAutomaticChecks") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "SUAutomaticallyUpdate") as? Bool, true)
        for key in ["SUFeedURL", "SUSkippedVersion", "NSWindow Frame about"] {
            XCTAssertNil(defaults.object(forKey: key))
        }
        settings.reconnectAutomatically = true
        defaults.removeObject(forKey: "preferences.equalizerProfiles")
        SettingsStore.migrateLegacyPreferences(from: legacy, to: defaults, bundleIdentifier: "dev.baglayan.Acouplet")
        XCTAssertTrue(SettingsStore(defaults: defaults).reconnectAutomatically)
        XCTAssertTrue(SettingsStore(defaults: defaults).equalizerProfiles.isEmpty)
    }

    @MainActor
    func testLegacyPreferencesDoNotMigrateIntoOtherAppIdentities() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        for identifier in ["dev.baglayan.Acouplet.debug", "example.unrelated", nil] {
            SettingsStore.migrateLegacyPreferences(from: ["preferences.showBatteryInMenuBar": true],
                                                   to: defaults, bundleIdentifier: identifier)
            XCTAssertTrue(defaults.persistentDomain(forName: suiteName)?.isEmpty ?? true)
        }
    }

    #if !ACOUPLET_PUBLIC_APIS_ONLY
    func testLegacyBackgroundServiceMigrationReplacesUnconditionalAndConditionalPolicies() throws {
        for keepAlive: Any in [true, ["SuccessfulExit": false]] {
            let old: [String: Any] = ["Label": LegacyBackgroundService.label,
                                     "ProgramArguments": [LegacyBackgroundService.executablePath, "--background-service"],
                                     "KeepAlive": keepAlive, "StandardErrorPath": "/tmp/acouplet-fixture.log",
                                     "EnvironmentVariables": ["EXISTING_SETTING": "retained"]]
            let data = try PropertyListSerialization.data(fromPropertyList: old, format: .xml, options: 0)
            let migrated = try LegacyBackgroundService.configuration(from: data,
                                                                     executablePath: LegacyBackgroundService.executablePath)
            XCTAssertEqual(migrated["KeepAlive"] as? [String: Bool], ["SuccessfulExit": false])
            XCTAssertEqual(migrated["EnvironmentVariables"] as? [String: String],
                           [LegacyBackgroundService.policyKey: LegacyBackgroundService.policy, "EXISTING_SETTING": "retained"])
            XCTAssertEqual(migrated["StandardErrorPath"] as? String, "/tmp/acouplet-fixture.log")
            XCTAssertEqual(migrated["ProgramArguments"] as? [String],
                           [LegacyBackgroundService.executablePath, "--background-service"])
        }
    }

    func testLegacyBackgroundServiceMigrationRejectsUnrelatedOrOverriddenExecutables() throws {
        let valid: [String: Any] = ["Label": LegacyBackgroundService.label,
                                   "ProgramArguments": [LegacyBackgroundService.executablePath, "--background-service"]]
        for (key, value): (String, Any) in [("Label", "example.unrelated"),
                                           ("ProgramArguments", ["/bin/sh", "--background-service"]),
                                           ("ProgramArguments", [LegacyBackgroundService.executablePath, "--background-service", "--extra"]),
                                           ("Program", "/bin/sh"),
                                           ("EnvironmentVariables", ["INVALID": 1])] {
            var invalid = valid
            invalid[key] = value
            let data = try PropertyListSerialization.data(fromPropertyList: invalid, format: .xml, options: 0)
            XCTAssertThrowsError(try LegacyBackgroundService.configuration(from: data,
                                                                           executablePath: LegacyBackgroundService.executablePath))
        }
    }

    @MainActor
    func testLDACMatrixPreferencesRoundTripAndRejectInvalidFormats() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.ldacConfiguration, LDACConfiguration())
        let expected = [[303, 606, 909, 303], [330, 660, 990, 330], [303, 606, 909, 303], [330, 660, 990, 330]]
        for (rateIndex, rate) in LDACSampleRate.allCases.enumerated() {
            for (qualityIndex, quality) in LDACQuality.allCases.enumerated() {
                let configuration = LDACConfiguration(sampleRate: rate, quality: quality)
                settings.ldacConfiguration = configuration
                XCTAssertEqual(SettingsStore(defaults: defaults).ldacConfiguration, configuration)
                XCTAssertEqual(configuration.bitrateKbps, expected[rateIndex][qualityIndex])
                XCTAssertEqual(configuration.format.sampleRateHz, rate.rawValue)
                XCTAssertEqual(configuration.helperArguments, ["--sample-rate", String(rate.rawValue), "--quality", quality.rawValue])
            }
        }
        for invalid in [#"{"sampleRate":192000,"quality":"high"}"#, #"{"sampleRate":48000,"quality":"unsupported"}"#, "invalid"] {
            defaults.set(Data(invalid.utf8), forKey: "preferences.ldacConfiguration")
            XCTAssertEqual(SettingsStore(defaults: defaults).ldacConfiguration, LDACConfiguration())
        }
    }

    @MainActor
    func testLDACPlaybackSourceKeepsManualRateAndPersistsExclusivePreference() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(Data(#"{"sampleRate":48000,"quality":"mid"}"#.utf8), forKey: "preferences.ldacConfiguration")

        let settings = SettingsStore(defaults: defaults)
        XCTAssertEqual(settings.ldacPlaybackPreferences, LDACPlaybackPreferences())
        XCTAssertEqual(settings.ldacConfiguration, .init(sampleRate: .hz48000, quality: .balanced))
        settings.ldacPlaybackPreferences = .init(source: .appleMusic, exclusive: true)
        XCTAssertEqual(settings.ldacPlaybackConfiguration.sampleRate, .hz48000)
        settings.detectedAppleMusicRate = 192000
        XCTAssertEqual(settings.ldacPlaybackConfiguration, .init(sampleRate: .hz96000, quality: .balanced, exclusiveSource: .appleMusic))
        settings.detectedAppleMusicRate = 176400
        XCTAssertEqual(settings.ldacPlaybackConfiguration.sampleRate, .hz88200)
        settings.ldacPlaybackPreferences.source = .spotify
        XCTAssertEqual(settings.ldacPlaybackConfiguration, .init(sampleRate: .hz44100, quality: .balanced, exclusiveSource: .spotify))
        let reopened = SettingsStore(defaults: defaults)
        XCTAssertEqual(reopened.ldacPlaybackPreferences, .init(source: .spotify, exclusive: true))
        XCTAssertNil(reopened.detectedAppleMusicRate)
        reopened.ldacPlaybackPreferences.exclusive = false
        XCTAssertEqual(reopened.ldacPlaybackConfiguration, .init(sampleRate: .hz44100, quality: .balanced))
        reopened.ldacPlaybackPreferences.source = .manual
        XCTAssertEqual(reopened.ldacPlaybackConfiguration, .init(sampleRate: .hz48000, quality: .balanced))
    }

    func testAppleMusicRateUsesSourceFormat() {
        let parse = LDACAppleMusicRateMonitor.sampleRate(in:)
        XCTAssertEqual(parse("activeFormat: tier: Lossless; groupID: audio-alac-stereo-44100-16; sampleRate: 44khz"), 44100)
        XCTAssertEqual(parse("activeFormat: tier: Hi-Res Lossless; sampleRate: 88 kHz"), 88200)
        XCTAssertEqual(parse("activeFormat: tier: Hi-Res Lossless; sampleRate: 192000 Hz"), 192000)
        XCTAssertEqual(parse("<<<< FAQ >>>> subaq_performStartupSync: timeStamp { faq->srcASBD->mSampleRate 96000, mHostTime 123 }"), 96000)
        XCTAssertNil(parse("Core Audio output sampleRate: 48 kHz"))
        XCTAssertNil(parse("activeFormat: sampleRate: 0 kHz"))
        XCTAssertNil(parse("activeFormat: sampleRate: 99999999999999999999999 Hz"))
    }

    func testAppleMusicRateReportSeparatesPlayingAndPreparedQueues() throws {
        // Lines as logged by Music on macOS 27.2 when playback starts: the playing queue, then the next track's queue.
        let playing = "<<<< FAQ >>>> subaq_performStartupSync: [0x7ab77fbc00:0x7ab518c000] RP/HZ.03 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime -474 (-0.011 seconds), faq->srcASBD->mSampleRate 96000, mHostTime 265144447338 (11047.685 seconds) }"
        let prepared = "<<<< FAQ >>>> subaq_performStartupSync: [0x7ab77fb000:0x7ab518ca80] RP/HZ.2.03 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime -4933673 (-111.875 seconds), faq->srcASBD->mSampleRate 44100, mHostTime 265145832596 (11047.743 seconds) }"
        let resumed = "<<<< FAQ >>>> subaq_performStartupSync: [0x7ab8089c00:0x7ab518ce00] RP/HZ.07 AudioQueueGetCurrentTime -> timeStamp { mFlags 0x7, mSampleTime 112653 (2.554 seconds), faq->srcASBD->mSampleRate 48000, mHostTime 1 (1.000 seconds) }"
        let current = try XCTUnwrap(LDACAppleMusicRateMonitor.report(in: playing))
        XCTAssertEqual(current, AppleMusicRateReport(rate: 96000, queue: "[0x7ab77fbc00:0x7ab518c000]", lead: 0.011))
        let next = try XCTUnwrap(LDACAppleMusicRateMonitor.report(in: prepared))
        XCTAssertEqual(next.rate, 44100)
        XCTAssertEqual(next.queue, "[0x7ab77fb000:0x7ab518ca80]")
        XCTAssertEqual(next.lead, 111.875, accuracy: 0.0001)
        XCTAssertEqual(LDACAppleMusicRateMonitor.report(in: resumed)?.lead, 0)
        XCTAssertEqual(LDACAppleMusicRateMonitor.report(in: "activeFormat: sampleRate: 88 kHz"),
                       AppleMusicRateReport(rate: 88200, queue: nil, lead: 0))

        var schedule = AppleMusicRateSchedule()
        XCTAssertEqual(schedule.receive(current, at: 100), .apply(96000))
        XCTAssertEqual(schedule.receive(next, at: 100.05), .schedule(44100, after: next.lead))
        XCTAssertNil(schedule.fire(at: 150), "The next track's rate must not apply while the current track plays.")
        XCTAssertEqual(schedule.receive(current, at: 160), .apply(96000), "Resuming the playing queue keeps the next track pending.")
        XCTAssertNotNil(schedule.pending)
        XCTAssertEqual(schedule.fire(at: 100.05 + next.lead), 44100)
        XCTAssertNil(schedule.pending)

        XCTAssertEqual(schedule.receive(next, at: 300), .schedule(44100, after: next.lead))
        XCTAssertEqual(schedule.receive(AppleMusicRateReport(rate: 44100, queue: next.queue, lead: 0), at: 411), .apply(44100))
        XCTAssertNil(schedule.pending, "A prepared queue that starts on its own completes the scheduled switch.")

        XCTAssertEqual(schedule.receive(next, at: 500), .schedule(44100, after: next.lead))
        XCTAssertNil(schedule.trackChanged(at: 501), "The new track's own prepared queue survives its change notification.")
        XCTAssertNotNil(schedule.pending)
        XCTAssertEqual(schedule.trackChanged(at: 609), 44100)
        _ = schedule.receive(next, at: 700)
        XCTAssertNil(schedule.trackChanged(at: 720), "Skipping to another track discards the queue prepared for the old one.")
        XCTAssertNil(schedule.pending)
        _ = schedule.receive(next, at: 800)
        schedule.cancel()
        XCTAssertNil(schedule.fire(at: 1000))
    }
    #endif

    @MainActor
    func testLDACDefaultsOffAndExplicitPreferencePersists() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.experimentalLDACEnabled)
        XCTAssertNil(defaults.object(forKey: "preferences.experimentalLDACEnabled"))
        settings.experimentalLDACEnabled = true
        XCTAssertTrue(SettingsStore(defaults: defaults).experimentalLDACEnabled)
        settings.experimentalLDACEnabled = false
        XCTAssertFalse(SettingsStore(defaults: defaults).experimentalLDACEnabled)
    }

    @MainActor
    func testLaunchAtLoginDefaultMatchesDistributionAndRespectsExplicitChoice() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaults: defaults)
        settings.enableLaunchAtLoginByDefault()
        #if ACOUPLET_PUBLIC_APIS_ONLY
        XCTAssertFalse(settings.launchAtLogin)
        XCTAssertNil(defaults.object(forKey: "preferences.launchAtLoginDefaultApplied"))
        settings.setLaunchAtLogin(true)
        #endif
        XCTAssertTrue(settings.launchAtLogin)
        settings.setLaunchAtLogin(false)
        settings.enableLaunchAtLoginByDefault()
        XCTAssertFalse(settings.launchAtLogin)
        let restored = SettingsStore(defaults: defaults)
        restored.enableLaunchAtLoginByDefault()
        XCTAssertFalse(restored.launchAtLogin)
        defaults.removePersistentDomain(forName: suiteName)
        let optedOut = SettingsStore(defaults: defaults)
        optedOut.setLaunchAtLogin(false)
        optedOut.enableLaunchAtLoginByDefault()
        XCTAssertFalse(optedOut.launchAtLogin)
    }

    @MainActor
    func testLaunchAtLoginDefaultPreservesPriorInstallationAndFreshDistributionDefault() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "migration.legacyPreferences")
        XCTAssertNil(defaults.object(forKey: "preferences.launchAtLoginDefaultApplied"))

        SettingsStore.migrateLegacyPreferences(from: [:], to: defaults, bundleIdentifier: "dev.baglayan.Acouplet")
        let upgraded = SettingsStore(defaults: defaults)
        upgraded.enableLaunchAtLoginByDefault()
        XCTAssertFalse(upgraded.launchAtLogin)
        XCTAssertFalse(upgraded.experimentalLDACEnabled)
        let restored = SettingsStore(defaults: defaults)
        restored.enableLaunchAtLoginByDefault()
        XCTAssertFalse(restored.launchAtLogin)

        defaults.removePersistentDomain(forName: suiteName)
        SettingsStore.migrateLegacyPreferences(from: [:], to: defaults, bundleIdentifier: "dev.baglayan.Acouplet")
        let fresh = SettingsStore(defaults: defaults)
        fresh.enableLaunchAtLoginByDefault()
        #if ACOUPLET_PUBLIC_APIS_ONLY
        XCTAssertFalse(fresh.launchAtLogin)
        #else
        XCTAssertTrue(fresh.launchAtLogin)
        #endif
        XCTAssertFalse(fresh.experimentalLDACEnabled)
    }

    @MainActor
    func testGlobalShortcutConflictRecoversAfterRegistrationIsReleased() throws {
        let first = GlobalHotKeyController {}
        let second = GlobalHotKeyController {}
        guard first.setEnabled(true) == nil else {
            throw XCTSkip("The shortcut is registered outside this isolated test.")
        }
        defer {
            _ = first.setEnabled(false)
            _ = second.setEnabled(false)
        }
        XCTAssertNil(first.setEnabled(true))
        XCTAssertNotNil(second.setEnabled(true))
        XCTAssertNil(second.setEnabled(false))
        XCTAssertNil(first.setEnabled(false))
        XCTAssertNil(second.setEnabled(true))
    }

    @MainActor
    func testPresetNamePreflightMatchesSavedNamesAndPreservesReplacementIdentity() {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaults: defaults)
        for proposedName in ["  Night\n", String(repeating: "a", count: 40), "  "] {
            let expectedName = settings.equalizerProfileName(for: proposedName)
            XCTAssertEqual(settings.saveEqualizerProfile(named: proposedName).name, expectedName)
        }
        let original = settings.equalizerProfiles[0]
        let name = settings.equalizerProfileName(for: " NIGHT ")
        XCTAssertEqual(settings.equalizerProfiles.first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }?.id, original.id)
        XCTAssertEqual(SettingsStore(defaults: defaults).equalizerProfiles[0], original)
        settings.customEqualizerDraft = EqualizerSettings(clearBass: 4, bands: [1, 2, 3, 4, 5])
        let replacement = settings.saveEqualizerProfile(named: name)
        XCTAssertEqual(replacement.id, original.id)
        XCTAssertEqual(replacement.settings, settings.customEqualizerDraft)
        settings.deleteEqualizerProfile(id: replacement.id)
        XCTAssertFalse(SettingsStore(defaults: defaults).equalizerProfiles.contains { $0.id == original.id })
    }

    @MainActor
    func testAutomaticPresetNamesReuseUnusedNumbersWithoutReplacingExistingProfiles() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaults: defaults)
        let first = settings.saveEqualizerProfile(named: "")
        let second = settings.saveEqualizerProfile(named: "")
        let third = settings.saveEqualizerProfile(named: "")
        settings.deleteEqualizerProfile(id: second.id)
        XCTAssertEqual(settings.equalizerProfileName(for: "  "), second.name)
        let replacement = settings.saveEqualizerProfile(named: "  ")
        XCTAssertEqual(replacement.name, second.name)
        XCTAssertNotEqual(replacement.id, second.id)
        XCTAssertEqual(settings.equalizerProfiles, [first, third, replacement])
        let fourthName = String(localized: "My EQ \(4)")
        settings.saveEqualizerProfile(named: fourthName.lowercased())
        XCTAssertEqual(settings.equalizerProfileName(for: ""), String(localized: "My EQ \(5)"))
    }

    @MainActor
    func testRestoredEqualizerNormalizesBandCountAndLevels() {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(Data(#"{"clearBass":99,"bands":[-99,4]}"#.utf8), forKey: "preferences.customEqualizerDraft")

        let restored = SettingsStore(defaults: defaults)
        XCTAssertEqual(restored.customEqualizerDraft, EqualizerSettings(clearBass: 10, bands: [-10, 4, 0, 0, 0]))
        XCTAssertEqual(restored.customEqualizerDraft[band: 4], 0)
    }

    @MainActor
    func testEqualizerDraftsRemainIndependentAcrossDevicesAndRelaunches() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SettingsStore(defaults: defaults)
        let first = "02:00:00:00:00:01"
        let second = "02:00:00:00:00:02"
        let firstDraft = EqualizerSettings(clearBass: 4, bands: [1, 2, 3, 4, 5])
        let secondDraft = EqualizerSettings(clearBass: -2, bands: [0, -1, -2, -3, -4])
        settings.customEqualizerDraft = firstDraft
        settings.selectEqualizerDevice(address: first, defaultDraft: .flat)
        XCTAssertEqual(settings.customEqualizerDraft, firstDraft)
        settings.selectEqualizerDevice(address: second, defaultDraft: secondDraft)
        XCTAssertEqual(settings.customEqualizerDraft, secondDraft)
        settings.selectEqualizerDevice(address: first, defaultDraft: .flat)
        XCTAssertEqual(settings.customEqualizerDraft, firstDraft)
        settings.selectEqualizerDevice(address: first.replacingOccurrences(of: ":", with: "-"), defaultDraft: secondDraft)
        XCTAssertEqual(settings.customEqualizerDraft, firstDraft)
        let restored = SettingsStore(defaults: defaults)
        restored.selectEqualizerDevice(address: second, defaultDraft: .flat)
        XCTAssertEqual(restored.customEqualizerDraft, secondDraft)
        restored.selectEqualizerDevice(address: first, defaultDraft: .flat)
        XCTAssertEqual(restored.customEqualizerDraft, firstDraft)
    }

    @MainActor
    func testNewEqualizerDraftWaitsForReadbackAcrossSelectionsAndRelaunches() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = "02:00:00:00:00:01"
        let second = "02:00:00:00:00:02"
        let curve = EqualizerSettings(clearBass: 4, bands: [1, 2, 3, 4, 5])
        let settings = SettingsStore(defaults: defaults)
        settings.selectEqualizerDevice(address: first, defaultDraft: nil)
        settings.selectEqualizerDevice(address: second, defaultDraft: nil)
        settings.selectEqualizerDevice(address: first, defaultDraft: nil)
        XCTAssertEqual(settings.customEqualizerDraft, .flat)
        XCTAssertNil(defaults.data(forKey: "preferences.equalizerDraftsByDevice"))
        let restored = SettingsStore(defaults: defaults)
        restored.selectEqualizerDevice(address: first, defaultDraft: nil)
        restored.selectEqualizerDevice(address: first, defaultDraft: curve)
        XCTAssertEqual(restored.customEqualizerDraft, curve)
        restored.selectEqualizerDevice(address: first, defaultDraft: .flat)
        XCTAssertEqual(restored.customEqualizerDraft, curve)
        let relaunched = SettingsStore(defaults: defaults)
        relaunched.selectEqualizerDevice(address: first, defaultDraft: .flat)
        XCTAssertEqual(relaunched.customEqualizerDraft, curve)
    }

    @MainActor
    func testEditingProvisionalEqualizerDraftPreservesItWhenReadbackArrives() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let address = "02:00:00:00:00:01"
        let incoming = EqualizerSettings(layout: SonyEqualizerBand.tenBand, levelSteps: 13,
                                         values: Array(repeating: 2, count: 10))
        for edited in [EqualizerSettings.flat, EqualizerSettings(clearBass: 4, bands: [1, 2, 3, 4, 5])] {
            defaults.removePersistentDomain(forName: suiteName)
            let settings = SettingsStore(defaults: defaults)
            settings.selectEqualizerDevice(address: address, defaultDraft: nil)
            settings.customEqualizerDraft = edited
            settings.selectEqualizerDevice(address: address, defaultDraft: incoming)
            XCTAssertEqual(settings.customEqualizerDraft, edited)
            let restored = SettingsStore(defaults: defaults)
            restored.selectEqualizerDevice(address: address, defaultDraft: incoming)
            XCTAssertEqual(restored.customEqualizerDraft, edited)
        }
    }

    @MainActor
    func testEnvironmentSeedsOnlyTheFirstReceivedEqualizerCurveForTheSelectedDevice() throws {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = SonyHeadphonesController(startAutomatically: false, simulated: true)
        controller.simulateDeviceConnection(named: "WF-1000XM5")
        defer { controller.simulateControlLoss() }
        let environment = AppEnvironment(settings: SettingsStore(defaults: defaults), headphones: controller,
                                         audioRoute: MacAudioRouteObserver(startAutomatically: false))
        XCTAssertNil(controller.equalizer.settings)
        XCTAssertNil(defaults.data(forKey: "preferences.equalizerDraftsByDevice"))
        let curve = EqualizerSettings(clearBass: 4, bands: [1, 2, 3, 4, 5])
        controller.simulateProtocolMessage([0x59] + curve.sonySetPayload.dropFirst())
        XCTAssertEqual(controller.equalizer.settings, curve)
        XCTAssertEqual(environment.settings.customEqualizerDraft, curve)
        environment.settings.customEqualizerDraft = .flat
        let changedCurve = EqualizerSettings(clearBass: -2, bands: [0, -1, -2, -3, -4])
        controller.simulateProtocolMessage([0x59] + changedCurve.sonySetPayload.dropFirst())
        XCTAssertEqual(controller.equalizer.settings, changedCurve)
        XCTAssertEqual(environment.settings.customEqualizerDraft, .flat)
    }

    @MainActor
    func testMultipointSourcesWithTheSameNameRemainDistinguishable() {
        let first = SonyMultipointDevice(address: "02:00:00:00:00:01", connectionID: 1, classOfDevice: 0, name: "MacBook Pro")
        let second = SonyMultipointDevice(address: "02:00:00:00:00:02", connectionID: 2, classOfDevice: 0, name: "macbook pro")
        XCTAssertEqual(MultipointControls.title(for: first, among: [first]), first.name)
        XCTAssertEqual(MultipointControls.title(for: first, among: [first, second]), "MacBook Pro · 02:00:00:00:00:01")
        XCTAssertEqual(MultipointControls.title(for: second, among: [first, second]), "macbook pro · 02:00:00:00:00:02")
    }

    @MainActor
    func testDefaultsAndPersistence() {
        let suiteName = "dev.baglayan.Acouplet.tests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Could not create isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.keepMenuBarIconWhenDisconnected)
        settings.keepMenuBarIconWhenDisconnected = true
        XCTAssertTrue(SettingsStore(defaults: defaults).keepMenuBarIconWhenDisconnected)
        settings.keepMenuBarIconWhenDisconnected = false
        XCTAssertFalse(SettingsStore(defaults: defaults).keepMenuBarIconWhenDisconnected)
        XCTAssertFalse(settings.showBatteryInMenuBar)
        settings.showBatteryInMenuBar = true
        XCTAssertTrue(SettingsStore(defaults: defaults).showBatteryInMenuBar)
        XCTAssertTrue(settings.reconnectAutomatically)
        XCTAssertTrue(settings.globalShortcutEnabled)
        XCTAssertEqual(settings.customEqualizerDraft, .flat)

        settings.reconnectAutomatically = false
        settings.globalShortcutEnabled = false
        settings.customEqualizerDraft = EqualizerSettings(clearBass: 4, bands: [1, 2, 3, 4, 5])
        let profile = settings.saveEqualizerProfile(named: "Night")

        XCTAssertFalse(SettingsStore(defaults: defaults).reconnectAutomatically)
        XCTAssertFalse(SettingsStore(defaults: defaults).globalShortcutEnabled)
        let restored = SettingsStore(defaults: defaults)
        XCTAssertEqual(restored.customEqualizerDraft, settings.customEqualizerDraft)
        XCTAssertEqual(restored.equalizerProfiles, [profile])
    }
}
