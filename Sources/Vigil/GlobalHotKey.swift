import AppKit
import Carbon.HIToolbox
import Combine
import CoreFoundation

public struct PanelShortcut: Equatable, Sendable {
    public let keyCode: UInt32
    public let modifiers: UInt32
    public let key: String

    static let supportedModifiers = UInt32(controlKey | optionKey | cmdKey | shiftKey)
    /// ⌃ or ⌥ is required: ⌘ alone (or with ⇧) would take ⌘W, ⌘Q, ⌘C… from every app.
    static let requiredModifiers = UInt32(controlKey | optionKey)
    public static let requirementHint = "Use ⌃ or ⌥ in the shortcut"
    public static let unsupportedKeyHint = "That key can't be used for a shortcut"
    static let modifierKeyCodes: Set<UInt32> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
    public static let suggestion = PanelShortcut(keyCode: 9, modifiers: UInt32(controlKey | optionKey), key: "V")!

    public init?(keyCode: UInt32, modifiers: UInt32, key: String) {
        guard keyCode <= 127, !Self.modifierKeyCodes.contains(keyCode),
              modifiers & ~Self.supportedModifiers == 0,
              modifiers & Self.requiredModifiers != 0 else { return nil }
        let named = Self.namedKeys[keyCode]
        // A named key shows its name, whatever AppKit reports: " ", "\r", "\t", "\u{1b}", "\u{7f}"
        // or a private-use character. Keys with no name must have a character that can be shown.
        guard named != nil || (!key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !key.unicodeScalars.contains(where: { [.control, .privateUse].contains($0.properties.generalCategory) }))
        else { return nil }
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = named?.display ?? (key.count == 1 ? key.uppercased() : key)
    }

    /// Keys shown by name instead of the character AppKit reports, with their VoiceOver name.
    private static let namedKeys: [UInt32: (display: String, spoken: String?)] = {
        var keys: [UInt32: (display: String, spoken: String?)] = [
            36: ("Return", nil), 48: ("Tab", nil), 49: ("Space", nil), 51: ("Delete", nil),
            53: ("Esc", "Escape"), 117: ("⌦", "Forward Delete"),
            123: ("←", "Left Arrow"), 124: ("→", "Right Arrow"), 125: ("↓", "Down Arrow"), 126: ("↑", "Up Arrow"),
            115: ("Home", nil), 119: ("End", nil), 116: ("Page Up", nil), 121: ("Page Down", nil),
        ]
        let functionKeys: [UInt32] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (index, code) in functionKeys.enumerated() { keys[code] = ("F\(index + 1)", nil) }
        return keys
    }()

    public var display: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
    }

    /// For VoiceOver: "Control Option V".
    public var spokenName: String {
        ([(controlKey, "Control"), (optionKey, "Option"), (shiftKey, "Shift"), (cmdKey, "Command")]
            .filter { modifiers & UInt32($0.0) != 0 }.map(\.1) + [Self.namedKeys[keyCode]?.spoken ?? key]).joined(separator: " ")
    }

    var storageValue: [String: Any] { ["keyCode": keyCode, "modifiers": modifiers, "key": key] }

    static func load(_ value: Any?) -> Self? {
        guard let value = value as? [String: Any], let key = value["key"] as? String else { return nil }
        func integer(_ name: String) -> UInt32? {
            guard let number = value[name] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0,
                  number.doubleValue <= Double(UInt32.max),
                  number.doubleValue.rounded() == number.doubleValue else { return nil }
            return UInt32(number.doubleValue)
        }
        guard let code = integer("keyCode"), let modifiers = integer("modifiers") else { return nil }
        return Self(keyCode: code, modifiers: modifiers, key: key)
    }

    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }
}

public enum PanelShortcutStatus: Equatable {
    case off
    case registered
    case unavailable(String)

    static func result(_ status: OSStatus) -> Self {
        if status == noErr { return .registered }
        return .unavailable(status == eventHotKeyExistsErr
            ? "In use by another app — choose another" : "Shortcut unavailable — choose another")
    }
}

@MainActor
protocol HotKeyRegistering: AnyObject {
    func register(_ shortcut: PanelShortcut, action: @escaping @MainActor () -> Void) -> OSStatus
    func unregister()
}

/// Created only by the running app; tests inject HotKeyRegistering instead.
@MainActor
final class GlobalHotKey: HotKeyRegistering {
    private nonisolated static let signature: OSType = 0x5649474C // VIGL
    private nonisolated static let identifier: UInt32 = 1
    nonisolated static func matches(_ id: EventHotKeyID) -> Bool {
        id.signature == signature && id.id == identifier
    }

    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var action: (@MainActor () -> Void)?

    func register(_ shortcut: PanelShortcut, action: @escaping @MainActor () -> Void) -> OSStatus {
        unregister()
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard status == noErr, GlobalHotKey.matches(id) else {
                return OSStatus(eventNotHandledErr)
            }
            // The application event target delivers on AppKit's main event loop.
            MainActor.assumeIsolated {
                Unmanaged<GlobalHotKey>.fromOpaque(context).takeUnretainedValue().action?()
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { return installed }
        self.action = action
        let id = EventHotKeyID(signature: Self.signature, id: Self.identifier)
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(),
                                         OptionBits(kEventHotKeyExclusive), &hotKey)
        if status != noErr { unregister() }
        return status
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        action = nil
    }
}

/// Registration and recording choices, independently testable without a window or real hot key.
@MainActor
final class PanelShortcutController: ObservableObject {
    @Published private(set) var isRecording = false
    /// Why the last key press was not taken as the shortcut; cleared when recording starts or ends.
    @Published private(set) var recordingHint: String?
    private let settings: SettingsStore
    private let registrar: any HotKeyRegistering
    private let action: @MainActor () -> Void
    private var subscription: AnyCancellable?

    init(settings: SettingsStore, registrar: any HotKeyRegistering, action: @escaping @MainActor () -> Void) {
        self.settings = settings
        self.registrar = registrar
        self.action = action
        subscription = settings.$panelShortcut.sink { [weak self] shortcut in
            self?.apply(shortcut)
        }
    }

    private func apply(_ shortcut: PanelShortcut?) {
        registrar.unregister()
        guard !isRecording, let shortcut else {
            settings.shortcutStatus = .off
            return
        }
        settings.shortcutStatus = .result(registrar.register(shortcut) { [weak self] in
            guard let self, !self.isRecording else { return }
            self.action()
        })
    }

    func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        recordingHint = nil
        registrar.unregister()
        settings.shortcutStatus = .off
    }

    func cancelRecording() {
        guard isRecording else { return }
        isRecording = false
        recordingHint = nil
        apply(settings.panelShortcut)
    }

    func select(_ shortcut: PanelShortcut?) {
        isRecording = false
        recordingHint = nil
        settings.panelShortcut = shortcut
    }

    /// True when the key press was taken. ⌘W and ⌘Q are not: they close the window or quit, as usual.
    @discardableResult
    func record(keyCode: UInt32, flags: NSEvent.ModifierFlags, key: String) -> Bool {
        guard isRecording else { return false }
        let modifiers = PanelShortcut.carbonModifiers(flags)
        if modifiers == UInt32(cmdKey), keyCode == 13 || keyCode == 12 { return false }
        if modifiers == 0, keyCode == 53 { cancelRecording(); return true }
        if modifiers == 0, keyCode == 51 || keyCode == 117 { select(nil); return true }
        guard let shortcut = PanelShortcut(keyCode: keyCode, modifiers: modifiers, key: key) else {
            if PanelShortcut.modifierKeyCodes.contains(keyCode) { return true }
            recordingHint = modifiers & PanelShortcut.requiredModifiers == 0
                ? PanelShortcut.requirementHint : PanelShortcut.unsupportedKeyHint
            return true
        }
        select(shortcut)
        return true
    }

    func stop() {
        subscription = nil
        isRecording = false
        registrar.unregister()
        settings.shortcutStatus = .off
    }
}
