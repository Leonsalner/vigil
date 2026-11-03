import Foundation
import Testing
@testable import Vigil

/// plans/badge-symbol-picker.md. Fixtures stand in for Apple's plists; the system bundle is only
/// touched by the one test that checks the real layout still parses.
@Suite("Symbol catalog")
struct SymbolCatalogTests {
    private let categories: [[String: String]] = [
        ["key": "all", "icon": "square.grid.2x2"], ["key": "multicolor", "icon": "paintpalette"],
        ["key": "objectsandtools", "icon": "folder"], ["key": "weather", "icon": "cloud.sun"],
        ["key": "indices", "icon": "textformat.123"], ["key": "nature", "icon": "leaf"],
    ]
    private let symbols: [String: [String]] = [
        "umbrella.fill": ["weather", "objectsandtools"],
        "umbrella": ["weather"],                         // has a .fill sibling → hidden
        "umbrella.ar": ["weather"],                      // localised
        "umbrella.fill.rtl": ["weather"],                // localised
        "leaf.fill": ["nature", "multicolor"],
        "doc.richtext": ["objectsandtools"],         // detail token
        "person.crop.circle.badge.plus": ["objectsandtools"], // too many parts
        "person.crop.circle.badge.plus.fill": ["objectsandtools"],
        "1.circle": ["indices"],                     // pseudo only
        "lasso": ["objectsandtools"],                // no fill sibling → kept
        "ghost.symbol": ["nature"],                  // does not resolve
        "pin.fill": ["multicolor"],                  // pseudo only
    ]
    private let search: [String: [String]] = ["umbrella.fill": ["Lightning", "power"], "lasso": ["select"]]

    private func parse(resolves: @escaping (String) -> Bool = { $0 != "ghost.symbol" }) -> SymbolCatalog? {
        SymbolCatalog.parse(categories: categories, symbolCategories: symbols, search: search, resolves: resolves)
    }

    private func catalogNames(_ catalog: SymbolCatalog) -> Set<String> { Set(catalog.names()) }

    @Test("Parsing a fixture keeps real categories, drops pseudo ones and unusable names")
    func parsesFixture() throws {
        let catalog = try #require(parse(resolves: { $0 != "ghost.symbol" && !Self.shortcutsOnly.contains($0) }))
        #expect(catalogNames(catalog) == ["umbrella.fill", "leaf.fill", "lasso"])
        #expect(catalog.categories.map(\.id) == ["objectsandtools", "weather", "nature"])
        #expect(catalog.categories.first?.title == "Objects & Tools")
        #expect(catalog.categories.first?.icon == "folder")
        #expect(catalog.names(in: "weather") == ["umbrella.fill"])
        #expect(catalog.names(in: "nature") == ["leaf.fill"])
    }

    private static let shortcutsOnly = Set(SymbolCatalog.shortcutsStyle)

    @Test("Localised variants are filtered by script suffix")
    func localisedVariants() {
        for name in ["umbrella.ar", "star.hi", "x.he", "x.ja", "x.ko", "x.th", "x.zh", "umbrella.fill.rtl", "globe.zh.fill"] {
            #expect(SymbolCatalog.isLocalisedVariant(name), "\(name)")
        }
        for name in ["umbrella.fill", "arrow.right", "ar", "star", "person.2.fill", "circle.hexagongrid"] {
            #expect(!SymbolCatalog.isLocalisedVariant(name), "\(name)")
        }
    }

    @Test("Illegible at 7 pt: too many parts, detail tokens, outline with a fill sibling")
    func illegibleFilter() {
        func hidden(_ name: String, sibling: Bool = false) -> Bool {
            SymbolCatalog.isIllegibleAt7pt(name, hasFillSibling: sibling)
        }
        #expect(!hidden("umbrella.fill") && !hidden("star.circle.fill") && !hidden("lasso") && !hidden("arrow.up.right"))
        #expect(hidden("person.crop.circle.badge.plus") && hidden("person.crop.circle.badge.plus.fill"))
        for name in ["doc.richtext", "textformat", "character.bubble", "signature", "chart.bar", "keyboard.fill", "text.alignleft"] {
            #expect(hidden(name), "\(name)")
        }
        #expect(hidden("heart", sibling: true))
        #expect(!hidden("heart.fill", sibling: false))
    }

    @Test("Shortcuts-style is first, curated, and exempt from the legibility rule")
    func shortcutsStyle() throws {
        let catalog = try #require(parse(resolves: { _ in true }))
        #expect(catalog.categories.first?.id == SymbolCatalog.shortcutsID)
        let curated = catalog.names(in: SymbolCatalog.shortcutsID)
        #expect(curated.contains("wand.and.stars") && curated.contains("text.bubble.fill") == false)
        #expect(Set(curated) == Set(SymbolCatalog.shortcutsStyle))
        #expect((30...60).contains(SymbolCatalog.shortcutsStyle.count))
        // Names that do not resolve on this macOS are skipped.
        let limited = try #require(parse(resolves: { ["bolt.fill", "gearshape.fill", "lasso"].contains($0) }))
        #expect(Set(limited.names(in: SymbolCatalog.shortcutsID)) == ["gearshape.fill", "bolt.fill"])
    }

    @Test("Search needs every word in the name or a keyword")
    func searchMatching() throws {
        let catalog = try #require(parse(resolves: { $0 != "ghost.symbol" && !Self.shortcutsOnly.contains($0) }))
        #expect(catalog.names(matching: "UMBRELLA") == ["umbrella.fill"])
        #expect(catalog.names(matching: "lightning") == ["umbrella.fill"])
        #expect(catalog.names(matching: "light pow") == ["umbrella.fill"])
        #expect(catalog.names(matching: "lightning leaf").isEmpty)
        #expect(catalog.names(matching: "  ") == catalog.names())
        #expect(catalog.names(in: "nature", matching: "umbrella").isEmpty)
        #expect(catalog.names(matching: "sele") == ["lasso"])
    }

    @Test("Malformed structure parses to nil")
    func malformed() {
        #expect(SymbolCatalog.parse(categories: nil, symbolCategories: symbols, search: nil) == nil)
        #expect(SymbolCatalog.parse(categories: categories, symbolCategories: ["a"], search: nil) == nil)
        #expect(SymbolCatalog.parse(categories: "x", symbolCategories: symbols, search: nil) == nil)
        #expect(SymbolCatalog.parse(categories: [["key": "all"]], symbolCategories: symbols, search: nil) == nil)
        #expect(SymbolCatalog.parse(categories: categories, symbolCategories: ["umbrella.fill": "weather"], search: nil) == nil)
        // A bad search file only costs keywords.
        #expect(SymbolCatalog.parse(categories: categories, symbolCategories: symbols, search: 7, resolves: { $0 == "lasso" }) != nil)
    }

    private func writePlists(_ directory: URL, categories: Any, symbols: Any, search: Any) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (file, value) in [("categories.plist", categories), ("symbol_categories.plist", symbols), ("symbol_search.plist", search)] {
            let data = try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
            try data.write(to: directory.appendingPathComponent(file))
        }
    }

    @Test("Loading reads plist files; a missing or broken directory falls back to the curated list")
    func loadAndFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("symbol-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let good = root.appendingPathComponent("good"), broken = root.appendingPathComponent("broken")
        let missing = root.appendingPathComponent("missing")
        try writePlists(good, categories: categories, symbols: symbols, search: search)
        try writePlists(broken, categories: ["unexpected": 1], symbols: [1, 2], search: "x")
        let resolves: (String) -> Bool = { $0 != "ghost.symbol" && !Self.shortcutsOnly.contains($0) }

        let loaded = SymbolCatalog.load(directories: [missing, broken, good], resolves: resolves)
        #expect(catalogNames(loaded) == ["umbrella.fill", "leaf.fill", "lasso"])

        let fallback = SymbolCatalog.load(directories: [missing, broken], resolves: { _ in true })
        let curated = SymbolCatalog.fallback(resolves: { _ in true })
        #expect(catalogNames(fallback) == catalogNames(curated))
        #expect(curated.count >= 130 && curated.categories.first?.id == SymbolCatalog.shortcutsID)
        #expect(curated.names(in: "weather").contains("sun.max.fill"))
        #expect(SymbolCatalog.fallback(resolves: { _ in false }).isEmpty)
    }

    @Test("The curated fallback only lists names this macOS resolves")
    func fallbackResolves() {
        let unresolved = SymbolCatalog.fallbackSymbols.values.flatMap { $0 }.filter { !SymbolCatalog.resolves($0) }
        #expect(unresolved.isEmpty, "\(unresolved)")
        let quick = MenuBarAccountBadge.symbols.filter { !SymbolCatalog.resolves($0) }
        #expect(quick.isEmpty)
    }

    @Test("The real system metadata, when present, parses into a sizeable catalog")
    func systemMetadata() {
        let present = SymbolCatalog.systemDirectories.contains {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("symbol_categories.plist").path)
        }
        guard present else { return }
        let catalog = SymbolCatalog.load()
        #expect(catalog.count > 500)
        #expect(catalog.names().allSatisfy { SymbolCatalog.resolves($0) })
        #expect(catalog.names().allSatisfy { !SymbolCatalog.isLocalisedVariant($0) })
    }

    @Test("Names are validated by character set and by what this macOS resolves")
    func validation() {
        #expect(SymbolCatalog.isValidName("trash") && SymbolCatalog.isValidName("star.fill"))
        for name in ["", "Trash", "no.such.symbol", "star fill", "star/fill", String(repeating: "a", count: 81)] {
            #expect(!SymbolCatalog.isValidName(name), "\(name)")
        }
        #expect(MenuBarAccountBadge.isValidSymbol("star.fill") && MenuBarAccountBadge.isValidSymbol("trash"))
        #expect(!MenuBarAccountBadge.isValidSymbol("no.such.symbol"))
    }

    @Test("Storage stays symbol:<name> and round-trips any resolvable symbol")
    func storage() {
        let badge = MenuBarAccountBadge.symbol("trash")
        #expect(badge.storageValue == "symbol:trash")
        #expect(MenuBarAccountBadge(storageValue: "symbol:trash") == badge)
        #expect(MenuBarAccountBadge(storageValue: "symbol:no.such.symbol") == .default)
        #expect(MenuBarAccountBadge.load(["claude": "symbol:trash", "codex": "symbol:nope.nope"]) == [.claude: badge])
    }
}
