import AppKit
import Foundation

/// The SF Symbols the badge picker's More… sheet offers (plans/badge-symbol-picker.md). Built from
/// Apple's own symbol metadata, read-only and defensively, with a checked-in curated fallback when
/// that metadata is missing or has changed shape. Symbols that cannot be read at the 7 pt badge
/// size are left out.
public struct SymbolCatalog: Sendable {
    public struct Category: Hashable, Identifiable, Sendable {
        public let id: String
        public let title: String
        public let icon: String
    }

    struct Entry: Sendable {
        let name: String
        let categories: Set<String>
        let keywords: [String]
    }

    public let categories: [Category]
    let entries: [Entry]

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }

    /// The curated "Shortcuts-style" category: public symbols that look like Shortcuts glyphs.
    public static let shortcutsID = "shortcuts"

    // MARK: Queries

    /// Names in a category (nil = all), matching every word of `query`, in name order.
    public func names(in category: String? = nil, matching query: String = "") -> [String] {
        let tokens = query.lowercased().split(whereSeparator: { $0 == " " }).map(String.init)
        return entries.compactMap { entry in
            if let category, !entry.categories.contains(category) { return nil }
            return Self.matches(entry, tokens: tokens) ? entry.name : nil
        }
    }

    /// Every token is a substring of the name or of one of its keywords.
    static func matches(_ entry: Entry, tokens: [String]) -> Bool {
        tokens.allSatisfy { token in
            entry.name.contains(token) || entry.keywords.contains { $0.contains(token) }
        }
    }

    // MARK: Validation

    /// A name `NSImage(systemSymbolName:)` resolves on this macOS. Anything else (other characters,
    /// too long, unknown here) is not a badge symbol.
    public static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 80,
              name.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "." })
        else { return false }
        return resolves(name)
    }

    public static func resolves(_ name: String) -> Bool {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    }

    // MARK: Filters

    /// Script suffixes of localised variants (`bolt.ar`, `star.rtl`, ...).
    static let localisedSuffixes: Set<String> = [
        "ar", "hi", "he", "ja", "ko", "th", "zh", "rtl", "sat", "mni", "ml", "kn", "bn", "gu", "or", "mr", "pa",
        "te", "ta", "si", "el", "ru", "km", "my",
    ]

    static func isLocalisedVariant(_ name: String) -> Bool {
        name.split(separator: ".").dropFirst().contains { localisedSuffixes.contains(String($0)) }
    }

    /// Detail tokens: glyphs that carry text, strokes or fine structure.
    static let detailTokens = ["text", "character", "signature", "chart", "richtext", "textformat", "keyboard"]

    /// Not legible at 7 pt: more than three name parts (not counting a trailing `fill`), a detail
    /// token, or an outline name whose `.fill` sibling reads better. Curated sets are exempt.
    static func isIllegibleAt7pt(_ name: String, hasFillSibling: Bool) -> Bool {
        var parts = name.split(separator: ".")
        let isFill = parts.last == "fill"
        if isFill { parts.removeLast() }
        if parts.count > 3 { return true }
        if detailTokens.contains(where: { name.contains($0) }) { return true }
        return !isFill && hasFillSibling
    }

    /// Categories that describe a rendering mode or a release, not a kind of symbol.
    static let pseudoCategories: Set<String> = ["all", "whatsnew", "draw", "variable", "multicolor", "indices"]

    // MARK: Parsing

    /// Builds the catalog from the three decoded plists. Nil when the structure is not what is
    /// expected or nothing usable is left, so the caller can fall back.
    static func parse(
        categories rawCategories: Any?, symbolCategories rawSymbols: Any?, search rawSearch: Any?,
        resolves: (String) -> Bool = SymbolCatalog.resolves
    ) -> SymbolCatalog? {
        guard let categoryList = rawCategories as? [[String: Any]],
              let symbolMap = rawSymbols as? [String: Any] else { return nil }
        let searchMap = rawSearch as? [String: Any] ?? [:]

        var icons: [String: String] = [:]
        var order: [String] = []
        for item in categoryList {
            guard let key = item["key"] as? String, !pseudoCategories.contains(key) else { continue }
            icons[key] = item["icon"] as? String
            order.append(key)
        }
        guard !order.isEmpty else { return nil }

        let allNames = Set(symbolMap.keys)
        var entries: [Entry] = []
        for name in symbolMap.keys.sorted() {
            guard let raw = symbolMap[name] as? [Any], !isLocalisedVariant(name) else { continue }
            let kinds = Set(raw.compactMap { $0 as? String }.filter { icons[$0] != nil })
            if kinds.isEmpty { continue }
            let hasFill = !name.hasSuffix(".fill") && allNames.contains(name + ".fill")
            if isIllegibleAt7pt(name, hasFillSibling: hasFill) || !resolves(name) { continue }
            let keywords = (searchMap[name] as? [Any])?.compactMap { ($0 as? String)?.lowercased() } ?? []
            entries.append(Entry(name: name, categories: kinds, keywords: keywords))
        }
        guard !entries.isEmpty else { return nil }

        let used = Set(entries.flatMap(\.categories))
        let sidebar = order.filter(used.contains).map {
            Category(id: $0, title: title(for: $0), icon: icons[$0] ?? knownIcons[$0] ?? "square.grid.2x2")
        }
        return withShortcuts(categories: sidebar, entries: entries, resolves: resolves)
    }

    /// Adds the curated Shortcuts-style category first; those symbols bypass the legibility rule.
    static func withShortcuts(
        categories: [Category], entries: [Entry], resolves: (String) -> Bool
    ) -> SymbolCatalog {
        let curated = shortcutsStyle.filter(resolves)
        var byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })
        for name in curated {
            let existing = byName[name]
            byName[name] = Entry(
                name: name, categories: (existing?.categories ?? []).union([shortcutsID]),
                keywords: existing?.keywords ?? name.split(separator: ".").map(String.init)
            )
        }
        let sidebar = curated.isEmpty ? categories : [Category(id: shortcutsID, title: "Shortcuts-style", icon: "bolt.fill")] + categories
        return SymbolCatalog(categories: sidebar, entries: byName.values.sorted { $0.name < $1.name })
    }

    // MARK: Loading

    /// Where Apple keeps the symbol metadata on this macOS, newest layout first.
    static let systemDirectories = [
        "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources",
        "/System/Library/PrivateFrameworks/SFSymbols.framework/Versions/A/Resources/CoreGlyphs.bundle/Contents/Resources",
        "/System/Library/CoreGlyphs.bundle/Contents/Resources",
    ].map { URL(fileURLWithPath: $0, isDirectory: true) }

    /// The first directory whose three plists parse; otherwise the curated fallback. Read-only.
    static func load(
        directories: [URL] = systemDirectories, resolves: (String) -> Bool = SymbolCatalog.resolves
    ) -> SymbolCatalog {
        for directory in directories {
            func plist(_ file: String) -> Any? {
                guard let data = try? Data(contentsOf: directory.appendingPathComponent(file)) else { return nil }
                return try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            }
            if let catalog = parse(
                categories: plist("categories.plist"), symbolCategories: plist("symbol_categories.plist"),
                search: plist("symbol_search.plist"), resolves: resolves
            ) { return catalog }
        }
        return fallback(resolves: resolves)
    }

    /// Loaded once, off the main thread, on first use.
    private static let system = Task.detached(priority: .utility) { SymbolCatalog.load() }

    public static func shared() async -> SymbolCatalog { await system.value }

    // MARK: Curated data

    static func title(for key: String) -> String {
        knownTitles[key] ?? key.prefix(1).uppercased() + key.dropFirst()
    }

    static let knownTitles = [
        "communication": "Communication", "weather": "Weather", "maps": "Maps", "objectsandtools": "Objects & Tools",
        "devices": "Devices", "cameraandphotos": "Camera & Photos", "gaming": "Gaming", "connectivity": "Connectivity",
        "transportation": "Transportation", "automotive": "Automotive", "accessibility": "Accessibility",
        "privacyandsecurity": "Privacy & Security", "human": "People", "home": "Home", "fitness": "Fitness",
        "nature": "Nature", "editing": "Editing", "textformatting": "Text Formatting", "media": "Media",
        "keyboard": "Keyboard", "commerce": "Commerce", "time": "Time", "health": "Health", "shapes": "Shapes",
        "arrows": "Arrows", "math": "Math",
    ]

    static let knownIcons = [
        "communication": "message", "weather": "cloud.sun", "maps": "map", "objectsandtools": "folder",
        "devices": "desktopcomputer", "cameraandphotos": "camera", "gaming": "gamecontroller",
        "connectivity": "antenna.radiowaves.left.and.right", "transportation": "car", "automotive": "steeringwheel",
        "accessibility": "accessibility", "privacyandsecurity": "lock", "human": "person", "home": "house",
        "fitness": "figure.run", "nature": "leaf", "editing": "scissors", "textformatting": "textformat",
        "media": "playpause", "keyboard": "keyboard", "commerce": "cart", "time": "clock", "health": "heart",
        "shapes": "square.on.circle", "arrows": "arrow.right", "math": "plusminus",
    ]

    /// Public symbols that read like Shortcuts glyphs. Not Apple's private WorkflowKit artwork.
    static let shortcutsStyle = [
        "bolt.fill", "wand.and.stars", "square.stack.3d.up.fill", "list.bullet", "list.bullet.rectangle",
        "gearshape.fill", "terminal.fill", "play.fill", "arrow.triangle.branch", "arrow.triangle.2.circlepath",
        "repeat", "shuffle", "link", "doc.fill", "folder.fill", "calendar", "clock.fill", "bell.fill",
        "bookmark.fill", "tag.fill", "paperplane.fill", "envelope.fill", "message.fill", "phone.fill",
        "camera.fill", "photo.fill", "music.note", "mic.fill", "location.fill", "map.fill", "globe",
        "house.fill", "lightbulb.fill", "power", "wifi", "lock.fill", "key.fill", "cart.fill", "gift.fill",
        "heart.fill", "star.fill", "sparkles", "flag.fill", "checklist", "slider.horizontal.3", "curlybraces",
        "hammer.fill", "cpu",
    ]

    /// About 150 hand-picked symbols by category, used when the system metadata is unavailable.
    static let fallbackSymbols: [String: [String]] = [
        "objectsandtools": [
            "briefcase.fill", "hammer.fill", "wrench.fill", "paperclip", "pin.fill", "bookmark.fill", "tag.fill",
            "folder.fill", "tray.fill", "archivebox.fill", "trash", "scissors", "pencil", "paintbrush.fill",
            "lightbulb.fill", "flag.fill", "gift.fill", "key.fill", "magnifyingglass", "gearshape.fill",
        ],
        "communication": [
            "message.fill", "bubble.left.fill", "envelope.fill", "phone.fill", "paperplane.fill", "bell.fill",
            "megaphone.fill", "mic.fill", "video.fill", "at",
        ],
        "weather": [
            "sun.max.fill", "moon.fill", "cloud.fill", "cloud.rain.fill", "snowflake", "wind", "flame.fill",
            "drop.fill", "bolt.fill", "tornado",
        ],
        "nature": [
            "leaf.fill", "tree.fill", "pawprint.fill", "hare.fill", "tortoise.fill", "ant.fill", "ladybug.fill",
            "fish.fill", "bird.fill", "carrot.fill",
        ],
        "devices": [
            "desktopcomputer", "laptopcomputer", "iphone", "ipad", "applewatch", "tv.fill", "headphones",
            "keyboard", "printer.fill", "server.rack", "cpu", "externaldrive.fill",
        ],
        "human": [
            "person.fill", "person.2.fill", "person.3.fill", "figure.walk", "hand.raised.fill", "hand.thumbsup.fill",
            "face.smiling.fill", "brain.head.profile", "eye.fill", "ear.fill",
        ],
        "home": [
            "house.fill", "building.2.fill", "bed.double.fill", "lamp.desk.fill", "sofa.fill", "washer.fill",
            "fanblades.fill", "door.left.hand.closed", "lightswitch.on.fill", "bathtub.fill",
        ],
        "commerce": [
            "cart.fill", "creditcard.fill", "bag.fill", "banknote.fill", "dollarsign.circle.fill", "gift.fill",
            "giftcard.fill", "tag.fill", "basket.fill", "storefront.fill",
        ],
        "time": ["clock.fill", "timer", "stopwatch.fill", "alarm.fill", "hourglass", "calendar", "hourglass.bottomhalf.filled"],
        "health": [
            "heart.fill", "cross.fill", "cross.case.fill", "pills.fill", "bandage.fill", "lungs.fill",
            "waveform.path.ecg", "stethoscope",
        ],
        "maps": ["map.fill", "location.fill", "mappin", "globe", "signpost.right.fill", "compass.drawing", "flag.fill"],
        "media": [
            "play.fill", "pause.fill", "stop.fill", "music.note", "speaker.wave.2.fill", "film.fill", "photo.fill",
            "backward.fill", "forward.fill", "shuffle", "repeat",
        ],
        "shapes": [
            "circle.fill", "square.fill", "triangle.fill", "diamond.fill", "hexagon.fill", "pentagon.fill",
            "octagon.fill", "star.fill", "capsule.fill", "seal.fill",
        ],
        "arrows": [
            "arrow.up", "arrow.down", "arrow.left", "arrow.right", "arrow.clockwise", "arrow.counterclockwise",
            "arrow.up.right", "arrow.triangle.2.circlepath", "chevron.up", "chevron.down",
        ],
        "privacyandsecurity": [
            "lock.fill", "lock.open.fill", "shield.fill", "hand.raised.fill", "key.fill", "eye.slash.fill",
            "checkmark.shield.fill", "faceid",
        ],
        "gaming": ["gamecontroller.fill", "dice.fill", "puzzlepiece.fill", "trophy.fill", "flag.checkered", "target"],
        "transportation": [
            "car.fill", "bus.fill", "tram.fill", "airplane", "bicycle", "ferry.fill", "scooter", "fuelpump.fill",
        ],
        "connectivity": ["wifi", "antenna.radiowaves.left.and.right", "network", "bolt.horizontal.fill", "link", "personalhotspot"],
        "fitness": ["figure.run", "figure.yoga", "dumbbell.fill", "flame.fill", "heart.circle.fill", "medal.fill"],
        "cameraandphotos": ["camera.fill", "photo.fill", "photo.on.rectangle", "camera.viewfinder", "livephoto", "flashlight.on.fill"],
        "editing": ["slider.horizontal.3", "crop", "wand.and.stars", "paintpalette.fill", "pencil.tip", "eraser.fill"],
        "math": ["plus", "minus", "multiply", "divide", "equal", "percent", "sum", "function"],
    ]

    static func fallback(resolves: (String) -> Bool = SymbolCatalog.resolves) -> SymbolCatalog {
        var kinds: [String: Set<String>] = [:]
        for (key, names) in fallbackSymbols {
            for name in names { kinds[name, default: []].insert(key) }
        }
        let available = Set(kinds.keys.filter(resolves))
        let entries = available.sorted().filter {
            !isIllegibleAt7pt($0, hasFillSibling: !$0.hasSuffix(".fill") && available.contains($0 + ".fill"))
        }.map {
            Entry(name: $0, categories: kinds[$0] ?? [], keywords: $0.split(separator: ".").map(String.init))
        }
        let used = Set(entries.flatMap(\.categories))
        let sidebar = fallbackSymbols.keys.sorted().filter(used.contains).map {
            Category(id: $0, title: title(for: $0), icon: knownIcons[$0] ?? "square.grid.2x2")
        }
        return withShortcuts(categories: sidebar, entries: entries, resolves: resolves)
    }
}
