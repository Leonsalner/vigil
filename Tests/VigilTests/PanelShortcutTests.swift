import AppKit
import Carbon.HIToolbox
import Combine
import Foundation
import Testing
@testable import Vigil

@MainActor
@Suite("Panel shortcut")
struct PanelShortcutTests {
    private final class Storage: SettingsStorage {
        static func upgraded() -> Storage {
            let storage = Storage()
            storage.values["pollInterval"] = 2.0
            return storage
        }
        var values: [String: Any] = [:]
        func object(forKey key: String) -> Any? { values[key] }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    private final class Registrar: HotKeyRegistering {
        var registered: [PanelShortcut] = []
        var unregistrations = 0
        var result: OSStatus = noErr
        var callback: (@MainActor () -> Void)?
        func register(_ shortcut: PanelShortcut, action: @escaping @MainActor () -> Void) -> OSStatus {
            registered.append(shortcut)
            callback = action
            return result
        }
        func unregister() { unregistrations += 1; callback = nil }
    }

    private func fixture(_ storage: Storage = Storage.upgraded()) -> (SettingsStore, ThreadStore) {
        let threads = ThreadStore(
            database: T3Database(databasePath: "/dev/null/vigil-test"),
            powerAssertion: PowerAssertionController(operations: .init(create: { _ in (0, 0) }, rename: { _, _ in 0 }, release: { _ in 0 })),
            batteryMonitor: BatteryMonitor(reader: { nil }),
            closedLid: ClosedLidController(run: { _, _ in (0, Data("System-wide power settings:\n SleepDisabled 0\n".utf8)) })
        )
        let codex = CodexUsageStore(clock: { ContinuousClock().now }, wallClock: Date.init,
            probe: { _ in throw CodexUsageError.cancelled }, homeCheck: { _ in false })
        let claude = ClaudeUsageStore(clock: { ContinuousClock().now }, probe: { throw ClaudeUsageError.cancelled },
            setupCheck: { .init(configExists: false, executableExists: false) })
        return (SettingsStore(storage: storage, threadStore: threads, codexStore: codex, claudeStore: claude), threads)
    }

    @Test("Hot-key handler accepts only Vigil's signature and identifier")
    func eventIdentity() {
        #expect(GlobalHotKey.matches(EventHotKeyID(signature: 0x5649474C, id: 1)))
        #expect(!GlobalHotKey.matches(EventHotKeyID(signature: 0x5649474C, id: 2)))
        #expect(!GlobalHotKey.matches(EventHotKeyID(signature: 0x12345678, id: 1)))
    }

    @Test("Stored shortcut validates numeric types, modifiers and display; absent is off")
    func validation() {
        #expect(PanelShortcut.suggestion.display == "⌃⌥V")
        #expect(PanelShortcut.load(nil) == nil)
        #expect(PanelShortcut.load(PanelShortcut.suggestion.storageValue) == .suggestion)
        let invalid: [[String: Any]] = [
            [:], ["keyCode": -1, "modifiers": controlKey, "key": "V"],
            ["keyCode": 128, "modifiers": controlKey, "key": "V"],
            ["keyCode": 9.5, "modifiers": controlKey, "key": "V"],
            ["keyCode": true, "modifiers": controlKey, "key": "V"],
            ["keyCode": "9", "modifiers": controlKey, "key": "V"],
            ["keyCode": 9, "modifiers": shiftKey, "key": "V"],
            ["keyCode": 9, "modifiers": cmdKey, "key": "V"],
            ["keyCode": 9, "modifiers": cmdKey | shiftKey, "key": "V"],
            ["keyCode": 9, "modifiers": controlKey | alphaLock, "key": "V"],
            ["keyCode": 59, "modifiers": controlKey, "key": "Control"],
            ["keyCode": 9, "modifiers": controlKey, "key": " "],
        ]
        for value in invalid { #expect(PanelShortcut.load(value) == nil) }
        #expect(PanelShortcut.carbonModifiers([.control, .option, .capsLock, .function]) == UInt32(controlKey | optionKey))
    }

    @Test("Nil does not register; explicit assign, change, reload and clear use emitted new values")
    func registration() {
        let storage = Storage.upgraded()
        let (settings, threads) = fixture(storage)
        let registrar = Registrar()
        var toggles = 0
        let controller = PanelShortcutController(settings: settings, registrar: registrar) { toggles += 1 }
        #expect(registrar.registered.isEmpty && settings.shortcutStatus == .off)
        controller.select(.suggestion)
        #expect(registrar.registered == [.suggestion] && settings.shortcutStatus == .registered)
        registrar.callback?()
        #expect(toggles == 1 && threads.hold == .automatic)
        let other = PanelShortcut(keyCode: 0, modifiers: UInt32(optionKey | shiftKey), key: "A")!
        let before = registrar.unregistrations
        controller.select(other)
        #expect(registrar.unregistrations > before && registrar.registered.last == other)
        let reloaded = fixture(storage).0
        #expect(reloaded.panelShortcut == other)
        let restored = Registrar()
        let restoredController = PanelShortcutController(settings: reloaded, registrar: restored) {}
        #expect(restored.registered == [other])
        controller.select(nil)
        #expect(storage.values["panelShortcut"] == nil && settings.shortcutStatus == .off && registrar.callback == nil)
        #expect(!storage.values.keys.contains("shortcutStatus"))
        restoredController.stop()
        controller.stop()
    }

    @Test("Conflict versus other failure keeps the selected choice and never substitutes")
    func failures() {
        let (settings, _) = fixture()
        let registrar = Registrar()
        let controller = PanelShortcutController(settings: settings, registrar: registrar) {}
        registrar.result = OSStatus(eventHotKeyExistsErr)
        controller.select(.suggestion)
        #expect(settings.shortcutStatus == .unavailable("In use by another app — choose another"))
        #expect(settings.panelShortcut == .suggestion)
        registrar.result = -50
        controller.select(.suggestion)
        #expect(settings.shortcutStatus == .unavailable("Shortcut unavailable — choose another"))
        #expect(settings.panelShortcut == .suggestion && registrar.registered == [.suggestion, .suggestion])
        controller.stop()
    }

    @Test("Recording suspends registration; cancel restores, success and Delete clear recording")
    func recording() {
        let (settings, _) = fixture()
        let registrar = Registrar()
        var toggles = 0
        let controller = PanelShortcutController(settings: settings, registrar: registrar) { toggles += 1 }
        controller.select(.suggestion)
        let staleCallback = registrar.callback
        controller.beginRecording()
        #expect(controller.isRecording && registrar.callback == nil)
        staleCallback?()
        #expect(toggles == 0)
        controller.record(keyCode: 0, flags: [], key: "A")
        #expect(controller.isRecording && settings.panelShortcut == .suggestion)
        controller.record(keyCode: 53, flags: [], key: "Escape")
        #expect(!controller.isRecording && registrar.registered == [.suggestion, .suggestion])
        controller.beginRecording()
        controller.record(keyCode: 0, flags: [.option, .command], key: "A")
        #expect(!controller.isRecording && settings.panelShortcut?.display == "⌥⌘A")
        controller.beginRecording()
        controller.record(keyCode: 51, flags: [], key: "Delete")
        #expect(!controller.isRecording && settings.panelShortcut == nil && registrar.callback == nil)
        controller.select(.suggestion)
        controller.beginRecording()
        controller.cancelRecording() // Window close/focus loss share this cancellation path.
        #expect(!controller.isRecording && settings.panelShortcut == .suggestion && settings.shortcutStatus == .registered)
        controller.beginRecording()
        controller.select(nil) // Clear while recording.
        #expect(!controller.isRecording && settings.shortcutStatus == .off)
        controller.beginRecording()
        controller.stop()
        #expect(!controller.isRecording && registrar.callback == nil)
    }
}
