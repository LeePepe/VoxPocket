#if os(macOS)
import SwiftUI
import Preferences
import PlatformAdapters
import XCTest
@testable import UIShared

@MainActor
final class MacOSSettingsViewTests: XCTestCase {
    private var suite: String!
    private var store: UserDefaultsPreferencesStore!

    override func setUp() async throws {
        await MainActor.run {
            suite = "MacOSSettingsViewTests.\(UUID().uuidString)"
            store = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suite)!)
        }
    }

    override func tearDown() async throws {
        await MainActor.run {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
    }

    func testExistingSelectionsSurviveSettingsMigration() async {
        await store.setValue(LLMProviderSelection.appleIntelligence.rawValue, for: .llmProvider)
        await store.setValue(true, for: .llmSkipContentAnalysis)
        let oldShortcuts = ShortcutsViewModel(preferences: store)
        await oldShortcuts.updateDirectToTextHotkey(keyCode: 80, modifiers: 0)
        await oldShortcuts.updateVoiceToTodoHotkey(
            keyCode: 80,
            modifiers: ShortcutsViewModel.carbonModifiers(from: [.option])
        )
        let provider = LLMProviderSettingsViewModel(preferences: store)
        let shortcuts = ShortcutsViewModel(preferences: store)
        _ = MacOSSettingsView(providerSettings: provider, shortcuts: shortcuts).body
        await provider.load()
        await shortcuts.load()
        XCTAssertEqual(provider.selectedProvider, .appleIntelligence)
        XCTAssertTrue(provider.skipContentAnalysis)
        XCTAssertEqual(shortcuts.directToTextDisplayName, "F19")
        XCTAssertEqual(shortcuts.voiceToTodoDisplayName, "⌥F19")
    }

    func testNewControlBindingsPersistUsingExistingKeysAndNotifications() async throws {
        let provider = LLMProviderSettingsViewModel(preferences: store)
        let shortcuts = ShortcutsViewModel(preferences: store)
        let textPane = MacOSTextSettingsPane(viewModel: provider, localModelLoadingStatus: nil)
        let providerChanged = expectation(forNotification: PreferencesNotification.llmProviderDidChange, object: nil)
        let keysChanged = expectation(forNotification: PreferencesNotification.hotkeysDidChange, object: nil)
        keysChanged.expectedFulfillmentCount = 2
        textPane.providerBinding.wrappedValue = .appleIntelligence
        await shortcuts.updateDirectToTextHotkey(keyCode: 80, modifiers: 0)
        await shortcuts.updateVoiceToTodoHotkey(
            keyCode: 15,
            modifiers: ShortcutsViewModel.carbonModifiers(from: [.command, .shift])
        )
        await fulfillment(of: [providerChanged, keysChanged], timeout: 2)
        let reloadedProvider = LLMProviderSettingsViewModel(preferences: store)
        let reloadedShortcuts = ShortcutsViewModel(preferences: store)
        await reloadedProvider.load()
        await reloadedShortcuts.load()
        XCTAssertEqual(reloadedProvider.selectedProvider, .appleIntelligence)
        XCTAssertTrue(reloadedProvider.skipContentAnalysis)
        XCTAssertEqual(reloadedShortcuts.directToTextDisplayName, "F19")
        XCTAssertEqual(reloadedShortcuts.voiceToTodoDisplayName, "⇧⌘R")
        await reloadedShortcuts.resetToDefaults()
        await shortcuts.load()
        XCTAssertEqual(shortcuts.directToTextDisplayName, "⌥Space")
        XCTAssertEqual(shortcuts.voiceToTodoDisplayName, "⌥⇧Space")
    }

    func testShortcutsKeepConflictFeedback() async {
        let shortcuts = ShortcutsViewModel(preferences: store)
        await shortcuts.load()
        await shortcuts.updateDirectToTextHotkey(
            keyCode: shortcuts.voiceToTodoHotkey.keyCode,
            modifiers: shortcuts.voiceToTodoHotkey.modifiers
        )
        XCTAssertTrue(shortcuts.hasConflict)
        await shortcuts.updateDirectToTextHotkey(keyCode: 80, modifiers: 0)
        XCTAssertFalse(shortcuts.hasConflict)
    }

    func testShortcutRecorderRowSupportsF19PresetAndKeyCombination() async throws {
        let shortcuts = ShortcutsViewModel(preferences: store)
        await shortcuts.load()

        await shortcuts.updateDirectToTextHotkey(keyCode: 80, modifiers: 0)
        XCTAssertEqual(shortcuts.directToTextDisplayName, "F19")

        await shortcuts.updateVoiceToTodoHotkey(
            keyCode: UInt16(49),
            modifiers: ShortcutsViewModel.carbonModifiers(from: [.option, .shift])
        )
        XCTAssertEqual(shortcuts.voiceToTodoDisplayName, "⌥⇧Space")

        XCTAssertEqual(
            MacOSShortcutSettingsPane.classifyRecordedEvent(
                type: .keyDown,
                keyCode: 80,
                modifierFlags: [],
                sawFnPress: false
            ),
            .commit(keyCode: 80, modifiers: 0)
        )
        XCTAssertEqual(
            MacOSShortcutSettingsPane.classifyRecordedEvent(
                type: .keyDown,
                keyCode: 49,
                modifierFlags: [.control, .option],
                sawFnPress: false
            ),
            .commit(
                keyCode: 49,
                modifiers: ShortcutsViewModel.carbonModifiers(from: [.control, .option])
            )
        )
        XCTAssertEqual(
            MacOSShortcutSettingsPane.classifyRecordedEvent(
                type: .keyDown,
                keyCode: 53,
                modifierFlags: [],
                sawFnPress: false
            ),
            .cancel
        )
        XCTAssertEqual(
            MacOSShortcutSettingsPane.classifyRecordedEvent(
                type: .flagsChanged,
                keyCode: 63,
                modifierFlags: [.function],
                sawFnPress: false
            ),
            .consumePending(sawFnPress: true)
        )
        XCTAssertEqual(
            MacOSShortcutSettingsPane.classifyRecordedEvent(
                type: .flagsChanged,
                keyCode: 63,
                modifierFlags: [],
                sawFnPress: true
            ),
            .commit(keyCode: 63, modifiers: 0)
        )
    }
}
#endif
