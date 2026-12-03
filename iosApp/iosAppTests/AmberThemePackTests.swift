import Foundation
import SwiftUI
import XCTest
@testable import iosApp

@MainActor
final class AmberThemePackTests: XCTestCase {
    private var runtime: AmberThemeRuntime { .shared }
    private var savedPaper: AmberThemeRuntime.Paper!
    private var savedAccent: UInt32 = 0
    private var savedInk: UInt32 = 0
    private var savedDarkAccent: UInt32?
    private var savedDarkInk: UInt32?
    private var savedCanvas: AmberCanvasStyle = .flat
    private var savedBrand: AmberBrandMarkStyle = .systemWordmark
    private var savedShortcut: AmberShortcutIconStyle = .phosphorFill
    private var savedChrome: AmberChromeTypeface = .system
    private var savedCanvasScope: AmberCanvasScope = .homeOnly
    private var savedBubble: AmberBubbleChrome = .standard
    private var savedGlass: AmberGlassChrome = .standard
    private var savedEmpty: AmberEmptyArtStyle = .none
    private var savedSettingsChrome = false
    private var savedLaunch: AmberLaunchBrandStyle = .none
    private var savedAsset: AmberThemeAssetMode = .builtinOnly
    private var savedImmersive: AmberImmersivePolicy = .hidden
    private var savedDesign: AmberThemeDesign?
    private var savedThemeID: String?
    private var savedThemeName: String?

    override func setUp() async throws {
        try await super.setUp()
        savedPaper = runtime.paper
        savedAccent = runtime.accentHex
        savedInk = runtime.accentInkHex
        savedDarkAccent = runtime.darkAccentHex
        savedDarkInk = runtime.darkAccentInkHex
        savedCanvas = runtime.canvasStyle
        savedBrand = runtime.brandMarkStyle
        savedShortcut = runtime.shortcutIconStyle
        savedChrome = runtime.chromeTypeface
        savedCanvasScope = runtime.canvasScope
        savedBubble = runtime.bubbleChrome
        savedGlass = runtime.glassChrome
        savedEmpty = runtime.emptyArt
        savedSettingsChrome = runtime.settingsChrome
        savedLaunch = runtime.launchBrand
        savedAsset = runtime.assetMode
        savedImmersive = runtime.immersivePolicy
        savedDesign = runtime.design
        savedThemeID = runtime.selectedThemeID
        savedThemeName = runtime.selectedThemeName
    }

    override func tearDown() async throws {
        runtime.discardTryOn()
        runtime.paper = savedPaper
        runtime.accentHex = savedAccent
        runtime.accentInkHex = savedInk
        runtime.darkAccentHex = savedDarkAccent
        runtime.darkAccentInkHex = savedDarkInk
        runtime.canvasStyle = savedCanvas
        runtime.brandMarkStyle = savedBrand
        runtime.shortcutIconStyle = savedShortcut
        runtime.chromeTypeface = savedChrome
        runtime.canvasScope = savedCanvasScope
        runtime.bubbleChrome = savedBubble
        runtime.glassChrome = savedGlass
        runtime.emptyArt = savedEmpty
        runtime.settingsChrome = savedSettingsChrome
        runtime.launchBrand = savedLaunch
        runtime.assetMode = savedAsset
        runtime.immersivePolicy = savedImmersive
        runtime.design = savedDesign
        runtime.rememberThemeIdentity(id: savedThemeID, displayName: savedThemeName)
        try await super.tearDown()
    }

    func testBuiltinsUniqueIdsAndPaperAccentPairs() {
        XCTAssertEqual(AmberThemePack.builtins.count, 3)
        XCTAssertEqual(
            Set(AmberThemePack.builtins.map(\.id)),
            Set(["sit-terracotta", "pi-steel", "notion-blue"])
        )
        var ids = Set<String>()
        var pairs = Set<String>()
        for pack in AmberThemePack.builtins {
            XCTAssertFalse(pack.paper.isImmersive, pack.id)
            XCTAssertTrue(ids.insert(pack.id).inserted, "duplicate id \(pack.id)")
            let pair = [
                pack.paper.rawValue,
                String(pack.accent.accentHex),
                pack.canvasStyle.rawValue,
                pack.brandMark.rawValue,
                pack.shortcutIconStyle.rawValue,
                pack.chromeTypeface.rawValue,
            ].joined(separator: "|")
            XCTAssertTrue(pairs.insert(pair).inserted, "duplicate full slot recipe \(pair)")
        }
    }

    func testBuiltinsAreCharacterPacksOnly() {
        for pack in AmberThemePack.builtins {
            // Classic paper×accent grids are custom; builtins must carry a distinctive recipe.
            XCTAssertTrue(
                pack.hasCharacterStyles
                    || pack.glassChrome != .standard
                    || pack.paper == .notion
                    || pack.paper == .pi,
                "\(pack.id) should remain a character / branded recipe"
            )
        }
    }

    func testSitTerracottaCharacterPackSlots() throws {
        let sit = try XCTUnwrap(AmberThemePack.builtins.first { $0.id == "sit-terracotta" })
        XCTAssertEqual(sit.displayName, "点阵 · 陶土")
        XCTAssertEqual(sit.paper, .paper)
        XCTAssertEqual(sit.accent, .terracotta)
        XCTAssertEqual(sit.canvasStyle, .dotGrid)
        XCTAssertEqual(sit.brandMark, .paintAMBER)
        XCTAssertEqual(sit.shortcutIconStyle, .pixelSit)
        XCTAssertEqual(sit.chromeTypeface, .rounded)
        XCTAssertEqual(sit.canvasScope, .shell)
        XCTAssertEqual(sit.bubbleChrome, .soft)
        XCTAssertEqual(sit.glassChrome, .quieter)
        XCTAssertEqual(sit.emptyArt, .character)
        XCTAssertFalse(sit.settingsChrome)
        XCTAssertEqual(sit.launchBrand, .none)
        XCTAssertTrue(sit.hasCharacterStyles)
    }

    func testPiSteelDotgridPackFromOpenDesign() throws {
        let pi = try XCTUnwrap(AmberThemePack.builtins.first { $0.id == "pi-steel" })
        XCTAssertEqual(pi.displayName, "点阵 · Pi")
        XCTAssertEqual(pi.paper, .pi)
        XCTAssertEqual(pi.accent, .steelBlue)
        XCTAssertEqual(pi.accent.accentHex, 0x6B8CAD)
        XCTAssertEqual(pi.accent.inkHex, 0xFAF9F7)
        XCTAssertEqual(pi.canvasStyle, .lineGrid)
        XCTAssertTrue(pi.canvasStyle.hasTexture)
        XCTAssertEqual(pi.brandMark, .serifWordmark)
        XCTAssertEqual(pi.shortcutIconStyle, .phosphorFill)
        XCTAssertEqual(pi.chromeTypeface, .monospace)
        XCTAssertEqual(pi.canvasScope, .shell)
        XCTAssertEqual(pi.glassChrome, .quieter)
        XCTAssertEqual(pi.emptyArt, .character)
        XCTAssertEqual(pi.bubbleChrome, .standard)
        // P2: mono chrome also drives Appearance section labels.
        XCTAssertTrue(pi.settingsChrome)
        XCTAssertEqual(AmberTheme.piLight.background, 0xF3F0EB)
        XCTAssertEqual(AmberTheme.piLight.surface, 0xFAF9F7)
        runtime.apply(pi)
        XCTAssertEqual(runtime.matchingPack?.id, "pi-steel")
        XCTAssertEqual(runtime.canvasStyle, .lineGrid)
        XCTAssertEqual(runtime.chromeTypeface, .monospace)
        XCTAssertTrue(runtime.settingsChrome)
        XCTAssertTrue(runtime.showsCanvasTexture(on: .home))
        XCTAssertTrue(runtime.showsCanvasTexture(on: .shell))
        XCTAssertFalse(runtime.showsCanvasTexture(on: .app), "Pi chat 只留纸色，方格不进 app 面")
        XCTAssertFalse(runtime.paper.isImmersive)
    }

    func testApplyMatchAndInkForAllBuiltins() {
        for pack in AmberThemePack.builtins {
            runtime.apply(pack)
            XCTAssertEqual(runtime.paper, pack.paper, pack.id)
            XCTAssertEqual(runtime.accentHex, pack.accent.accentHex, pack.id)
            XCTAssertEqual(runtime.accentInkHex, pack.accent.inkHex, pack.id)
            XCTAssertEqual(runtime.canvasStyle, pack.canvasStyle, pack.id)
            XCTAssertEqual(runtime.brandMarkStyle, pack.brandMark, pack.id)
            XCTAssertEqual(runtime.shortcutIconStyle, pack.shortcutIconStyle, pack.id)
            XCTAssertEqual(runtime.chromeTypeface, pack.chromeTypeface, pack.id)
            XCTAssertEqual(runtime.canvasScope, pack.canvasScope, pack.id)
            XCTAssertEqual(runtime.bubbleChrome, pack.bubbleChrome, pack.id)
            XCTAssertEqual(runtime.glassChrome, pack.glassChrome, pack.id)
            XCTAssertEqual(runtime.emptyArt, pack.emptyArt, pack.id)
            XCTAssertEqual(runtime.settingsChrome, pack.settingsChrome, pack.id)
            XCTAssertEqual(runtime.launchBrand, pack.launchBrand, pack.id)
            XCTAssertEqual(runtime.matchingPack?.id, pack.id, pack.id)
            XCTAssertFalse(runtime.isCustomCombination, pack.id)
        }
    }

    func testCanvasScopeSurfaces() {
        runtime.canvasScope = .homeOnly
        XCTAssertTrue(runtime.showsCanvasTexture(on: .home))
        XCTAssertFalse(runtime.showsCanvasTexture(on: .shell))
        XCTAssertFalse(runtime.showsCanvasTexture(on: .app))
        runtime.canvasScope = .shell
        XCTAssertTrue(runtime.showsCanvasTexture(on: .shell))
        XCTAssertFalse(runtime.showsCanvasTexture(on: .app))
        runtime.canvasScope = .appWide
        XCTAssertTrue(runtime.showsCanvasTexture(on: .app))
    }

    /// Re-applying builtin Pi collapses legacy chat-wide grid to shell (paper color only on `.app`).
    func testPiBuiltinClearsAppWideChatTexture() {
        runtime.paper = .pi
        runtime.canvasStyle = .lineGrid
        runtime.canvasScope = .appWide
        XCTAssertTrue(runtime.showsCanvasTexture(on: .app))
        runtime.apply(AmberThemePack.builtins.first { $0.id == "pi-steel" }!)
        XCTAssertEqual(runtime.canvasScope, .shell)
        XCTAssertFalse(runtime.showsCanvasTexture(on: .app))
        XCTAssertTrue(runtime.showsCanvasTexture(on: .home))
        XCTAssertEqual(runtime.matchingPack?.id, "pi-steel")
    }

    func testCustomWhenAccentDiverges() {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        XCTAssertEqual(runtime.matchingPack?.id, "notion-blue")
        runtime.apply(.mistBlue)
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)
    }

    func testCustomWhenPaperDiverges() {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        runtime.paper = .white
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)
    }

    func testCustomWhenStyleSlotDiverges() {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        XCTAssertEqual(runtime.matchingPack?.id, "notion-blue")
        runtime.canvasStyle = .dotGrid
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)

        runtime.canvasStyle = .flat
        runtime.brandMarkStyle = .paintAMBER
        XCTAssertNil(runtime.matchingPack)

        runtime.brandMarkStyle = .systemWordmark
        runtime.shortcutIconStyle = .pixelSit
        XCTAssertNil(runtime.matchingPack)

        runtime.shortcutIconStyle = .phosphorFill
        runtime.chromeTypeface = .rounded
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)
    }

    func testCustomWhenChromeTypefaceDivergesFromSit() {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        XCTAssertEqual(runtime.matchingPack?.id, "sit-terracotta")
        runtime.chromeTypeface = .system
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)
    }

    func testSitPackColorOnlyIsCustom() {
        runtime.paper = .paper
        runtime.apply(.terracotta)
        runtime.canvasStyle = .flat
        runtime.brandMarkStyle = .systemWordmark
        runtime.shortcutIconStyle = .phosphorFill
        runtime.chromeTypeface = .system
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)

        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        XCTAssertEqual(runtime.matchingPack?.id, "sit-terracotta")
    }

    func testRematchAfterCustomReturnsToBuiltin() {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        runtime.apply(.rose)
        XCTAssertTrue(runtime.isCustomCombination)
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        XCTAssertEqual(runtime.matchingPack?.id, "notion-blue")
    }

    func testApplyStylePackWritesAllSlotsIncludingChrome() {
        let sit = AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!
        runtime.apply(sit)
        XCTAssertEqual(runtime.paper, .paper)
        XCTAssertEqual(runtime.accentHex, AmberAccentOption.terracotta.accentHex)
        XCTAssertEqual(runtime.canvasStyle, .dotGrid)
        XCTAssertEqual(runtime.brandMarkStyle, .paintAMBER)
        XCTAssertEqual(runtime.shortcutIconStyle, .pixelSit)
        XCTAssertEqual(runtime.chromeTypeface, .rounded)
        XCTAssertEqual(runtime.canvasScope, .shell)
        XCTAssertEqual(runtime.matchingPack?.id, "sit-terracotta")
    }

    func testNotionBlueBlankWorkspacePack() throws {
        let pack = try XCTUnwrap(AmberThemePack.builtins.first { $0.id == "notion-blue" })
        XCTAssertEqual(pack.displayName, "Notion · 暖白")
        XCTAssertEqual(pack.paper, .notion)
        XCTAssertEqual(pack.accent, .notionBlue)
        XCTAssertEqual(pack.accent.accentHex, 0x0075DE)
        XCTAssertEqual(pack.accent.inkHex, 0xFFFFFF)
        XCTAssertEqual(pack.canvasStyle, .flat)
        XCTAssertEqual(pack.brandMark, .systemWordmark)
        XCTAssertEqual(pack.shortcutIconStyle, .phosphorFill)
        XCTAssertEqual(pack.canvasScope, .homeOnly)
        XCTAssertEqual(pack.glassChrome, .quieter)
        // quieter glass is surface polish, not sit/pixel character — still flat + system mark.
        XCTAssertEqual(pack.canvasStyle, .flat)
        XCTAssertEqual(pack.brandMark, .systemWordmark)
        XCTAssertEqual(AmberTheme.notionLight.background, 0xF6F5F4)
        XCTAssertEqual(AmberTheme.notionLight.surface, 0xFFFFFF)
        XCTAssertEqual(AmberTheme.notionLight.surface2, 0xEFEEEC)
        XCTAssertEqual(AmberTheme.notionLight.foreground, 0x1A1918)
        XCTAssertEqual(AmberTheme.notionLight.muted, 0x615D59)
        XCTAssertEqual(AmberTheme.notionLight.muted2, 0xA39E98)
        XCTAssertFalse(pack.paper.isImmersive)

        runtime.apply(pack)
        XCTAssertEqual(runtime.matchingPack?.id, "notion-blue")
        XCTAssertEqual(runtime.glassChrome, .quieter)
        XCTAssertEqual(runtime.paper, .notion)

        let data = try AmberThemePackTransfer.encode(AmberThemePackTransfer.document(from: runtime))
        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        try runtime.apply(AmberThemePackTransfer.decode(data))
        XCTAssertEqual(runtime.matchingPack?.id, "notion-blue")
        XCTAssertEqual(runtime.paper, .notion)
        XCTAssertEqual(runtime.accentHex, 0x0075DE)
        XCTAssertEqual(runtime.accentInkHex, 0xFFFFFF)
    }

    func testExportImportRoundTripPiSteel() throws {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "pi-steel" }!)
        let data = try AmberThemePackTransfer.encode(AmberThemePackTransfer.document(from: runtime))
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        XCTAssertEqual(runtime.matchingPack?.id, "notion-blue")

        let doc = try AmberThemePackTransfer.decode(data)
        try runtime.apply(doc)
        XCTAssertEqual(runtime.matchingPack?.id, "pi-steel")
        XCTAssertEqual(runtime.paper, .pi)
        XCTAssertEqual(runtime.brandMarkStyle, .serifWordmark)
        XCTAssertEqual(runtime.accentHex, 0x6B8CAD)
        XCTAssertEqual(runtime.accentInkHex, 0xFAF9F7)
        XCTAssertEqual(runtime.canvasStyle, .lineGrid)
        XCTAssertEqual(runtime.canvasScope, .shell)
        XCTAssertEqual(runtime.chromeTypeface, .monospace)
        XCTAssertTrue(runtime.settingsChrome)
        XCTAssertEqual(runtime.glassChrome, .quieter)
        XCTAssertEqual(runtime.emptyArt, .character)
    }

    func testCrossPlatformV1RecipeRoundTripsAndPatchesWithoutDroppingSlots() throws {
        // Kept in field/value parity with android/test-fixtures/themes/cross-platform-v1.json.
        let sharedRecipe = """
        {
          "format": "amber.theme.pack",
          "version": 1,
          "id": "cross-platform-v1-garden",
          "displayName": "山雨入林 · 双端配方",
          "paper": "paper",
          "accentHex": "#315B42",
          "inkHex": "#FFFFFF",
          "canvasStyle": "paperGrain",
          "brandMark": "serifWordmark",
          "shortcutIconStyle": "phosphorFill",
          "chromeTypeface": "rounded",
          "canvasScope": "appWide",
          "bubbleChrome": "soft",
          "glassChrome": "quieter",
          "emptyArt": "character",
          "settingsChrome": true,
          "launchBrand": "matchBrand",
          "assetMode": "builtinOnly",
          "immersivePolicy": "hidden",
          "design": {
            "light": {
              "background": "#F5F7F4",
              "surface": "#FFFFFF",
              "foreground": "#17211A",
              "mutedForeground": "#46584B",
              "border": "#D3DDD4"
            },
            "dark": {
              "background": "#121915",
              "surface": "#1C2620",
              "foreground": "#EAF2EB",
              "mutedForeground": "#B4C5B7",
              "border": "#39473D"
            },
            "gradient": {
              "colors": ["#F7F9F5", "#DDEAD9"],
              "darkColors": ["#17211A", "#243A2D"],
              "angle": 38.123456789
            },
            "patterns": [
              {
                "kind": "dots",
                "color": "#54725D",
                "opacity": 0.123456789,
                "spacing": 28.123456789,
                "size": 1.5
              },
              {
                "kind": "diagonal",
                "color": "#6B8A72",
                "opacity": 0.08,
                "spacing": 36.0,
                "size": 2.0
              }
            ],
            "components": {
              "cardRadius": 18.0,
              "bubbleRadius": 16.0,
              "controlRadius": 12.0,
              "borderWidth": 1.0,
              "shadowOpacity": 0.123456789,
              "shadowRadius": 8.123456789,
              "brandText": "林间琥珀",
              "brandSize": 28.0,
              "brandTracking": 1.123456789
            }
          }
        }
        """
        let original = try AmberThemePackTransfer.decode(Data(sharedRecipe.utf8))
        XCTAssertEqual(original.displayName, "山雨入林 · 双端配方")
        XCTAssertEqual(original.design?.gradient?.angle ?? 0, 38.123456789, accuracy: 1e-12)
        XCTAssertEqual(try AmberThemePackTransfer.decode(AmberThemePackTransfer.encode(original)), original)

        let libraryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmberThemePackCrossPlatform-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: libraryURL) }
        let library = AmberThemePackLibrary(fileURL: libraryURL)
        try library.upsert(original)
        let service = IOSThemePackToolService(runtime: runtime, library: library)
        defer { service.discardPreparedImport() }

        let patched = try service.prepareImport(argumentsJSON: toolJSON([
            "base_id": original.id,
            "design": [
                "patterns": [[
                    "kind": "rings",
                    "color": "#54725D",
                    "opacity": 0.1,
                    "spacing": 40.0,
                    "size": 3.0,
                ]],
            ],
        ]))

        XCTAssertEqual(patched.id, original.id)
        XCTAssertEqual(patched.canvasScope, "appWide")
        XCTAssertEqual(patched.bubbleChrome, "soft")
        XCTAssertEqual(patched.glassChrome, "quieter")
        XCTAssertEqual(patched.emptyArt, "character")
        XCTAssertEqual(patched.settingsChrome, true)
        XCTAssertEqual(patched.launchBrand, "matchBrand")
        XCTAssertEqual(patched.assetMode, "builtinOnly")
        XCTAssertEqual(patched.immersivePolicy, "hidden")
        XCTAssertEqual(patched.design?.light, original.design?.light)
        XCTAssertEqual(patched.design?.dark, original.design?.dark)
        XCTAssertEqual(patched.design?.gradient, original.design?.gradient)
        XCTAssertEqual(patched.design?.components, original.design?.components)
        XCTAssertEqual(patched.design?.patterns.map(\.kind), ["rings"], "patch arrays replace the old list")
        XCTAssertEqual(try AmberThemePackTransfer.decode(AmberThemePackTransfer.encode(patched)), patched)
        XCTAssertThrowsError(try service.prepareImport(argumentsJSON: toolJSON([
            "base_id": original.id,
            "settings_chrome": NSNull(),
        ])), "iOS tool patches reject null for settings_chrome")
    }

    func testExportIncludesOptionalSlotsAndLegacyImportDefaults() throws {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        let data = try AmberThemePackTransfer.encode(AmberThemePackTransfer.document(from: runtime))
        let doc = try AmberThemePackTransfer.decode(data)
        XCTAssertEqual(doc.canvasScope, "shell")
        XCTAssertEqual(doc.bubbleChrome, "soft")

        // Legacy classic paper×accent document: still imports as custom (no longer a builtin).
        let legacy = """
        {
          "format": "amber.theme.pack",
          "version": 1,
          "id": "warm-amber",
          "displayName": "暖灰 · 琥珀",
          "paper": "neutral",
          "accentHex": "0xB9863A",
          "inkHex": "0x231602",
          "canvasStyle": "flat",
          "brandMark": "systemWordmark",
          "shortcutIconStyle": "phosphorFill",
          "chromeTypeface": "system"
        }
        """
        let legacyDoc = try AmberThemePackTransfer.decode(Data(legacy.utf8))
        try runtime.apply(legacyDoc)
        XCTAssertEqual(runtime.canvasScope, .homeOnly)
        XCTAssertEqual(runtime.bubbleChrome, .standard)
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)
        XCTAssertEqual(runtime.paper, .neutral)
        XCTAssertEqual(runtime.accentHex, 0xB9863A)
    }

    func testChromeTypefaceDesigns() {
        XCTAssertEqual(AmberChromeTypeface.system.design, Font.Design.default)
        XCTAssertEqual(AmberChromeTypeface.rounded.design, Font.Design.rounded)
        XCTAssertEqual(AmberChromeTypeface.serif.design, Font.Design.serif)
        XCTAssertEqual(AmberChromeTypeface.monospace.design, Font.Design.monospaced)
        // Smoke: factory returns a Font without trapping.
        _ = AmberChromeTypeface.rounded.font(size: 12, weight: .semibold)
        _ = AmberChromeTypeface.monospace.font(size: 11, weight: .semibold)
        _ = AmberChromeFont.system(size: 11, weight: .semibold)
    }

    // MARK: - P2 reserved slots

    func testEveryCanvasStyleHasVisibleTextureOrIsFlat() throws {
        for style in AmberCanvasStyle.allCases {
            switch style {
            case .flat:
                XCTAssertFalse(style.hasTexture)
            case .dotGrid, .lineGrid, .paperGrain:
                XCTAssertTrue(style.hasTexture, "\(style.rawValue) must paint a texture")
            }
        }
        let packSource = try source("iosApp/AmberThemePack.swift")
        XCTAssertTrue(packSource.contains("AmberPaperGrainOverlay()"))
        XCTAssertFalse(
            packSource.contains("case .paperGrain:\n            EmptyView()"),
            "paperGrain must not be an empty canvas overlay"
        )
    }

    func testPaperGrainInkAlphaStaysQuiet() {
        // Below dot-grid dark 0.08 / light 0.055 so grain never dirties session titles.
        XCTAssertLessThan(AmberPaperGrainOverlay.lightAlpha, AmberDotGridOverlay.lightAlpha)
        XCTAssertLessThan(AmberPaperGrainOverlay.darkAlpha, AmberDotGridOverlay.darkAlpha)
        XCTAssertGreaterThan(AmberPaperGrainOverlay.lightAlpha, 0.02)
        XCTAssertGreaterThan(AmberPaperGrainOverlay.darkAlpha, 0.03)
    }

    /// Session / control card in-card lattice must stay quieter than page gutters (Pi “框透太多”).
    func testHomeCardCanvasTextureStaysQuiet() throws {
        XCTAssertLessThanOrEqual(HomeCardCanvasTexture.lineGridOpacity, 0.28)
        XCTAssertLessThanOrEqual(HomeCardCanvasTexture.dotGridOpacity, 0.35)
        XCTAssertLessThanOrEqual(HomeCardCanvasTexture.paperGrainOpacity, 0.40)
        let home = try source("iosApp/Home/ConversationsView.swift")
        XCTAssertTrue(
            home.contains("themeRuntime.canvasStyle.hasTexture ? .hard : .soft")
                || home.contains("AmberThemeRuntime.shared.canvasStyle.hasTexture ? .hard : .soft"),
            "textured home must use hard bottom scroll edge so session shell stays opaque"
        )
    }

    func testSettingsChromeGateFollowsRuntimeFlag() {
        runtime.chromeTypeface = .monospace
        runtime.settingsChrome = false
        XCTAssertNil(AmberChromeFont.settingsPackDesign)
        runtime.settingsChrome = true
        XCTAssertEqual(AmberChromeFont.settingsPackDesign, .monospaced)
        runtime.chromeTypeface = .rounded
        XCTAssertEqual(AmberChromeFont.settingsPackDesign, .rounded)
    }

    func testAppearanceMiniPreviewPinsLightColorSchemeForCanvasInk() throws {
        func render(_ scheme: ColorScheme) throws -> Data {
            let preview = AmberThemePackMiniPreview(
                palette: AmberTheme.paperLight,
                accent: Color(hex: 0xB56A4A),
                canvasStyle: .dotGrid
            )
            .frame(width: 180, height: 120)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: preview)
            return try XCTUnwrap(renderer.uiImage?.pngData())
        }
        XCTAssertEqual(try render(.light), try render(.dark), "Legacy previews retain their light recipe in either appearance")
    }

    func testAssetModeRemainsBuiltinOnly() {
        XCTAssertEqual(AmberThemeAssetMode.allCases.map(\.rawValue), ["builtinOnly"])
    }

    func testImmersivePolicyRemainsHiddenOnly() {
        XCTAssertEqual(AmberImmersivePolicy.allCases.map(\.rawValue), ["hidden"])
    }

    func testLaunchBrandMatchIsWiredOnAccount() throws {
        let account = try source("iosApp/AccountView.swift")
        XCTAssertTrue(account.contains("launchBrand == .matchBrand"))
        XCTAssertTrue(account.contains("AmberBrandMarkView()"))
        // Packs keep none (dual-brand risk); import of matchBrand still works.
        for pack in AmberThemePack.builtins {
            XCTAssertEqual(pack.launchBrand, .none, pack.id)
        }
    }

    func testImportPaperGrainAppliesCanvasAndScope() throws {
        let json = """
        {"format":"amber.theme.pack","version":1,"id":"grain","displayName":"grain","paper":"paper",
         "accentHex":"0xB9863A","inkHex":"0x231602","canvasStyle":"paperGrain","canvasScope":"shell",
         "brandMark":"systemWordmark","shortcutIconStyle":"phosphorFill","chromeTypeface":"system"}
        """
        try runtime.apply(try AmberThemePackTransfer.decode(Data(json.utf8)))
        XCTAssertEqual(runtime.canvasStyle, .paperGrain)
        XCTAssertTrue(runtime.canvasStyle.hasTexture)
        XCTAssertEqual(runtime.canvasScope, .shell)
        XCTAssertTrue(runtime.showsCanvasTexture(on: .home))
        XCTAssertTrue(runtime.showsCanvasTexture(on: .shell))
        XCTAssertFalse(runtime.showsCanvasTexture(on: .app))
    }

    func testImportSettingsChromeMonospaceWithoutBuiltinPack() throws {
        let json = """
        {"format":"amber.theme.pack","version":1,"id":"custom-mono","displayName":"custom","paper":"neutral",
         "accentHex":"0xB9863A","inkHex":"0x231602","canvasStyle":"flat",
         "brandMark":"systemWordmark","shortcutIconStyle":"phosphorFill","chromeTypeface":"monospace",
         "settingsChrome":true}
        """
        try runtime.apply(try AmberThemePackTransfer.decode(Data(json.utf8)))
        XCTAssertTrue(runtime.settingsChrome)
        XCTAssertEqual(runtime.chromeTypeface, .monospace)
        XCTAssertEqual(AmberChromeFont.settingsPackDesign, .monospaced)
        XCTAssertNil(runtime.matchingPack)
    }

    func testImportLaunchBrandMatchBrand() throws {
        let json = """
        {"format":"amber.theme.pack","version":1,"id":"branded","displayName":"branded","paper":"paper",
         "accentHex":"0xB8623A","inkHex":"0xFFFFFF","canvasStyle":"dotGrid",
         "brandMark":"paintAMBER","shortcutIconStyle":"phosphorFill","chromeTypeface":"rounded",
         "launchBrand":"matchBrand"}
        """
        try runtime.apply(try AmberThemePackTransfer.decode(Data(json.utf8)))
        XCTAssertEqual(runtime.launchBrand, .matchBrand)
        XCTAssertEqual(runtime.brandMarkStyle, .paintAMBER)
    }

    func testImportRejectsUnknownAssetMode() {
        let json = """
        {"format":"amber.theme.pack","version":1,"id":"x","displayName":"x","paper":"neutral",
         "accentHex":"0xB9863A","inkHex":"0x231602","canvasStyle":"flat",
         "brandMark":"systemWordmark","shortcutIconStyle":"phosphorFill","chromeTypeface":"system",
         "assetMode":"zipPack"}
        """
        XCTAssertThrowsError(try AmberThemePackTransfer.decode(Data(json.utf8))) { error in
            XCTAssertEqual(
                error as? AmberThemePackTransferError,
                .unknownOptionalSlot("assetMode=zipPack")
            )
        }
    }

    func testApplyThemeDoesNotTouchChatBodyFontKeys() {
        let d = UserDefaults.standard
        let scaleKey = IOSDisplayPreferenceKeys.fontScale
        let fontKey = IOSDisplayPreferenceKeys.chatFont
        let prevScale = d.object(forKey: scaleKey)
        let prevFont = d.object(forKey: fontKey)
        defer {
            if let prevScale { d.set(prevScale, forKey: scaleKey) } else { d.removeObject(forKey: scaleKey) }
            if let prevFont { d.set(prevFont, forKey: fontKey) } else { d.removeObject(forKey: fontKey) }
        }

        d.set(1.18, forKey: scaleKey)
        d.set(IOSChatFont.serif.rawValue, forKey: fontKey)

        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)

        XCTAssertEqual(d.double(forKey: scaleKey), 1.18, accuracy: 0.0001)
        XCTAssertEqual(d.string(forKey: fontKey), IOSChatFont.serif.rawValue)
    }

    func testHomeShortcutEntriesCoverFourRoutes() {
        XCTAssertEqual(HomeShortcutEntry.allCases.count, 4)
        let phosphors = Set(HomeShortcutEntry.allCases.map(\.phosphor))
        XCTAssertEqual(phosphors.count, 4, "four distinct phosphor glyphs")
        // 首页入口顺序即从左到右：任务、模型议会、小应用、WebMount。
        XCTAssertEqual(HomeShortcutEntry.allCases, [.tasks, .council, .miniApps, .webMount])
        XCTAssertEqual(HomeShortcutEntry.tasks.title, "任务")
        XCTAssertEqual(HomeShortcutEntry.tasks.phosphor, .listChecks)
    }

    func testPixelSitGlyphsNonEmptyAndDistinct() {
        var signatures = Set<String>()
        for entry in HomeShortcutEntry.allCases {
            let bits = HomePixelSitGlyph.bits(for: entry)
            XCTAssertEqual(bits.count, 16, entry.rawValue)
            let on = bits.reduce(0) { $0 + $1.nonzeroBitCount }
            XCTAssertGreaterThan(on, 8, "\(entry) glyph too sparse")
            let sig = bits.map { String($0, radix: 16) }.joined(separator: ",")
            XCTAssertTrue(signatures.insert(sig).inserted, "duplicate pixel glyph for \(entry)")
        }
    }

    func testPixelWordmarkAMBERNonEmpty() {
        let bits = AmberPixelWordmark.amber
        XCTAssertEqual(bits.count, AmberPixelWordmark.letterRows)
        let on = bits.reduce(0) { $0 + $1.nonzeroBitCount }
        // 5 letters × ~12–20 pixels each → well above empty.
        XCTAssertGreaterThan(on, 40)
        XCTAssertGreaterThan(AmberPixelWordmark.displayWidth, 80)
        XCTAssertGreaterThan(AmberPixelWordmark.displayHeight, 20)
    }

    func testUnknownPersistedStyleFallsBackToDefault() {
        XCTAssertEqual(AmberCanvasStyle(rawValue: "not-a-style") ?? .flat, .flat)
        XCTAssertEqual(AmberBrandMarkStyle(rawValue: "nope") ?? .systemWordmark, .systemWordmark)
        XCTAssertEqual(AmberShortcutIconStyle(rawValue: "nope") ?? .phosphorFill, .phosphorFill)
        XCTAssertEqual(AmberChromeTypeface(rawValue: "nope") ?? .system, .system)
    }

    // MARK: - Import / export

    func testExportImportRoundTripSitPack() throws {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        let data = try AmberThemePackTransfer.encode(AmberThemePackTransfer.document(from: runtime))
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        XCTAssertEqual(runtime.matchingPack?.id, "notion-blue")

        let doc = try AmberThemePackTransfer.decode(data)
        try runtime.apply(doc)
        XCTAssertEqual(runtime.matchingPack?.id, "sit-terracotta")
        XCTAssertEqual(runtime.canvasStyle, .dotGrid)
        XCTAssertEqual(runtime.brandMarkStyle, .paintAMBER)
        XCTAssertEqual(runtime.shortcutIconStyle, .pixelSit)
        XCTAssertEqual(runtime.chromeTypeface, .rounded)
        XCTAssertEqual(runtime.accentHex, AmberAccentOption.terracotta.accentHex)
    }

    func testExportImportRoundTripCustomHexAccent() throws {
        runtime.paper = .white
        runtime.accentHex = 0x334455
        runtime.accentInkHex = 0xFFFFFF
        runtime.darkAccentHex = nil
        runtime.darkAccentInkHex = nil
        runtime.canvasStyle = .flat
        runtime.brandMarkStyle = .systemWordmark
        runtime.shortcutIconStyle = .phosphorFill
        runtime.chromeTypeface = .system

        let data = try AmberThemePackTransfer.encode(AmberThemePackTransfer.document(from: runtime))
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)

        let doc = try AmberThemePackTransfer.decode(data)
        try runtime.apply(doc)
        XCTAssertEqual(runtime.paper, .white)
        XCTAssertEqual(runtime.accentHex, 0x334455)
        XCTAssertEqual(runtime.accentInkHex, 0xFFFFFF)
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)
    }

    func testMatchingPackIncludesAccentInkColor() {
        let pack = AmberThemePack.builtins[0]
        runtime.apply(pack)
        runtime.accentInkHex ^= 0x000001

        XCTAssertFalse(pack.matches(runtime: runtime))
    }

    func testImportAcceptsHashAndBareHex() throws {
        let json = """
        {
          "format": "amber.theme.pack",
          "version": 1,
          "id": "hex-variants",
          "displayName": "Hex",
          "paper": "neutral",
          "accentHex": "#B9863A",
          "inkHex": "231602",
          "canvasStyle": "flat",
          "brandMark": "systemWordmark",
          "shortcutIconStyle": "phosphorFill",
          "chromeTypeface": "system"
        }
        """
        let doc = try AmberThemePackTransfer.decode(Data(json.utf8))
        try runtime.apply(doc)
        XCTAssertEqual(runtime.accentHex, 0xB9863A)
        XCTAssertEqual(runtime.accentInkHex, 0x231602)
        XCTAssertNil(runtime.matchingPack)
        XCTAssertTrue(runtime.isCustomCombination)
    }

    func testImportRejectsBadFormatImmersiveAndUnknownSlots() {
        let badFormat = """
        {"format":"other","version":1,"id":"x","displayName":"x","paper":"neutral",
         "accentHex":"0x111111","inkHex":"0xFFFFFF","canvasStyle":"flat",
         "brandMark":"systemWordmark","shortcutIconStyle":"phosphorFill","chromeTypeface":"system"}
        """
        XCTAssertThrowsError(try AmberThemePackTransfer.decode(Data(badFormat.utf8))) { error in
            XCTAssertEqual(error as? AmberThemePackTransferError, .invalidFormat("other"))
        }

        let immersive = """
        {"format":"amber.theme.pack","version":1,"id":"x","displayName":"x","paper":"garnet",
         "accentHex":"0x111111","inkHex":"0xFFFFFF","canvasStyle":"flat",
         "brandMark":"systemWordmark","shortcutIconStyle":"phosphorFill","chromeTypeface":"system"}
        """
        XCTAssertThrowsError(try AmberThemePackTransfer.decode(Data(immersive.utf8))) { error in
            XCTAssertEqual(error as? AmberThemePackTransferError, .immersivePaper("garnet"))
        }

        let badStyle = """
        {"format":"amber.theme.pack","version":1,"id":"x","displayName":"x","paper":"neutral",
         "accentHex":"0x111111","inkHex":"0xFFFFFF","canvasStyle":"neonGrid",
         "brandMark":"systemWordmark","shortcutIconStyle":"phosphorFill","chromeTypeface":"system"}
        """
        XCTAssertThrowsError(try AmberThemePackTransfer.decode(Data(badStyle.utf8))) { error in
            XCTAssertEqual(error as? AmberThemePackTransferError, .unknownCanvasStyle("neonGrid"))
        }
    }

    func testWriteExportFileRoundTrip() throws {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        let url = try AmberThemePackTransfer.writeExportFile(from: runtime)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(url.lastPathComponent.contains("sit-terracotta"))
        let data = try Data(contentsOf: url)
        let doc = try AmberThemePackTransfer.decode(data)
        XCTAssertEqual(doc.id, "sit-terracotta")
        runtime.apply(AmberThemePack.builtins.first { $0.id == "pi-steel" }!)
        try runtime.apply(doc)
        XCTAssertEqual(runtime.matchingPack?.id, "sit-terracotta")
    }

    // MARK: - P1 dark palettes + import contrast

    func testNonImmersivePapersHaveDistinctDarkBackgrounds() {
        let papers: [AmberThemeRuntime.Paper] = [.paper, .neutral, .white, .pi, .notion]
        var backgrounds = Set<UInt32>()
        for paper in papers {
            let dark = paper.darkPalette
            XCTAssertNotEqual(dark.background, dark.surface, "\(paper.rawValue) dark bg≠surface")
            XCTAssertNotEqual(dark.surface, dark.surface2, "\(paper.rawValue) dark surface≠surface2")
            XCTAssertNotEqual(dark.background, dark.surface2, "\(paper.rawValue) dark bg≠surface2")
            XCTAssertGreaterThan(
                AmberColorContrast.contrastRatio(dark.foreground, dark.background),
                4.5,
                "\(paper.rawValue) dark text AA"
            )
            XCTAssertTrue(backgrounds.insert(dark.background).inserted, "duplicate dark bg \(paper.rawValue)")
        }
        // E-edition canonical dark remains the warm-gray / neutral workbench.
        XCTAssertEqual(AmberThemeRuntime.Paper.neutral.darkPalette.background, AmberTheme.darkPalette.background)
        XCTAssertEqual(AmberTheme.darkPalette.background, 0x0E0D10)
    }

    func testDarkHomeChromeTracksNonNeutralPaperSurfaces() {
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        runtime.design = nil

        runtime.paper = .neutral
        XCTAssertEqual(resolvedHex(AmberTheme.avatarIdle, traits: dark), 0x2B2930)
        XCTAssertEqual(resolvedHex(AmberTheme.hoverCard, traits: dark), 0x29262D)

        runtime.paper = .notion
        XCTAssertEqual(resolvedHex(AmberTheme.avatarIdle, traits: dark), AmberTheme.notionDark.surface2)
        XCTAssertEqual(resolvedHex(AmberTheme.hoverCard, traits: dark), AmberTheme.notionDark.surface2)
        XCTAssertEqual(resolvedHex(AmberTheme.section, traits: dark), AmberTheme.notionDark.foreground2)
        XCTAssertEqual(resolvedHex(AmberTheme.avatarIdleInk, traits: dark), AmberTheme.notionDark.muted)

        runtime.paper = .pi
        XCTAssertEqual(resolvedHex(AmberTheme.avatarIdle, traits: dark), AmberTheme.piDark.surface2)
        XCTAssertEqual(resolvedHex(AmberTheme.hoverCard, traits: dark), AmberTheme.piDark.surface2)

        runtime.paper = .paper
        XCTAssertEqual(resolvedHex(AmberTheme.avatarIdle, traits: dark), AmberTheme.paperDark.surface2)

        runtime.paper = .white
        XCTAssertEqual(resolvedHex(AmberTheme.avatarIdle, traits: dark), AmberTheme.whiteDark.surface2)
    }

    func testBuiltinPacksSurviveExportImportContrastGate() throws {
        for pack in AmberThemePack.builtins {
            let data = try AmberThemePackTransfer.encode(AmberThemePackTransfer.document(from: pack))
            let doc = try AmberThemePackTransfer.decode(data)
            XCTAssertEqual(doc.id, pack.id, pack.id)
            try runtime.apply(doc)
            XCTAssertEqual(runtime.matchingPack?.id, pack.id, pack.id)
        }
    }

    func testMiniAppThemeBridgeReadsPaletteHexNotNeutralFallback() throws {
        let text = try source("iosApp/MiniAppRunnerView.swift")
        XCTAssertTrue(text.contains("IOSMiniAppThemeBridge.payload(runtime: .shared, dark: colorScheme == .dark)"))
        XCTAssertFalse(
            text.contains("return colorScheme == .dark ? \"#0E0D10\""),
            "MiniApp theme bridge must not fall back to neutral-only hex"
        )
    }

    func testImportRejectsLowAccentInkContrast() {
        let ok = """
        {"format":"amber.theme.pack","version":1,"id":"ok","displayName":"ok","paper":"neutral",
         "accentHex":"0xB9863A","inkHex":"0x231602","canvasStyle":"flat",
         "brandMark":"systemWordmark","shortcutIconStyle":"phosphorFill","chromeTypeface":"system"}
        """
        XCTAssertNoThrow(try AmberThemePackTransfer.decode(Data(ok.utf8)))

        let bad = """
        {"format":"amber.theme.pack","version":1,"id":"bad","displayName":"bad","paper":"neutral",
         "accentHex":"0x808080","inkHex":"0x909090","canvasStyle":"flat",
         "brandMark":"systemWordmark","shortcutIconStyle":"phosphorFill","chromeTypeface":"system"}
        """
        XCTAssertThrowsError(try AmberThemePackTransfer.decode(Data(bad.utf8))) { error in
            guard let err = error as? AmberThemePackTransferError,
                  case .insufficientContrast(let ratio) = err else {
                return XCTFail("expected insufficientContrast, got \(error)")
            }
            XCTAssertLessThan(ratio, AmberColorContrast.minimumAccentInkRatio)
        }
    }

    func testBuiltinAccentInkPairsMeetImportContrastGate() {
        for option in AmberAccentOption.allCases {
            XCTAssertGreaterThanOrEqual(
                AmberColorContrast.contrastRatio(option.accentHex, option.inkHex),
                AmberColorContrast.minimumAccentInkRatio,
                "\(option.rawValue) accent/ink must remain importable"
            )
        }
    }

    // MARK: - P0 consistency (theme advancement)

    /// Status amber is a fixed semantic ink; brand accent follows the active pack.
    func testStatusAmberStaysFixedWhileBrandAccentFollowsRuntime() {
        runtime.paper = .neutral
        runtime.apply(.amberGold)
        XCTAssertEqual(runtime.accentHex, AmberAccentOption.amberGold.accentHex)
        XCTAssertNil(runtime.matchingPack)

        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        XCTAssertEqual(runtime.accentHex, AmberAccentOption.terracotta.accentHex)
        // Fixed semantic status amber `#D98324` must not track pack accent.
        XCTAssertEqual(AmberTheme.statusAmberHex, 0xD98324)
        XCTAssertNotEqual(runtime.accentHex, AmberTheme.statusAmberHex)
    }

    /// Home-entry work surfaces keep `AmberThemePageBackground(surface: .app)` so a future /
    /// imported `appWide` pack can still paint; builtins (sit / Pi) stay shell-quiet on `.app`.
    func testAppWideWorkSurfacesUsePageBackground() throws {
        let surfaces: [(path: String, needle: String)] = [
            ("iosApp/CouncilView.swift", "AmberThemePageBackground(surface: .app)"),
            ("iosApp/CouncilChatRuntimeView.swift", "AmberThemePageBackground(surface: .app)"),
            ("iosApp/WebMount/Presentation/WebMountView.swift", "AmberThemePageBackground(surface: .app)"),
            ("iosApp/MiniAppListView.swift", "AmberThemePageBackground(surface: .app)"),
            ("iosApp/MiniAppRunnerView.swift", "AmberThemePageBackground(surface: .app)"),
        ]
        for surface in surfaces {
            let text = try source(surface.path)
            XCTAssertTrue(
                text.contains(surface.needle),
                "\(surface.path) must use \(surface.needle) for optional appWide canvas texture"
            )
        }

        // Builtin character packs: texture on home/shell only — chat stays flat paper color.
        runtime.apply(AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        XCTAssertFalse(runtime.showsCanvasTexture(on: .app))
        runtime.apply(AmberThemePack.builtins.first { $0.id == "pi-steel" }!)
        XCTAssertFalse(runtime.showsCanvasTexture(on: .app))
        XCTAssertTrue(runtime.showsCanvasTexture(on: .home))
    }

    /// Settings / provider primary chrome that is not a warning/running status uses runtime accent.
    func testBrandInteractiveSettingsUseRuntimeAccentNotFixedAmber() throws {
        let miniAppSettings = try source("iosApp/MiniAppSettingsView.swift")
        XCTAssertFalse(
            miniAppSettings.contains("tint: AmberTheme.accentAmber"),
            "MiniApp settings toggles should follow runtime accent"
        )
        XCTAssertTrue(miniAppSettings.contains("tint: AmberTheme.accent"))

        let provider = try source("iosApp/ProviderDetailView.swift")
        XCTAssertTrue(
            provider.contains("ProviderActionRow(systemImage: \"plus.circle\", title: \"手动添加\", tint: AmberTheme.accent)"),
            "手动添加 is a primary action — brand accent, not status amber"
        )
        // Keep attention/testing semantics on fixed status amber.
        XCTAssertTrue(provider.contains("tint: AmberTheme.accentAmber") || provider.contains("AmberTheme.statusAmber"))

        let webMount = try source("iosApp/WebMount/Presentation/WebMountView.swift")
        XCTAssertTrue(
            webMount.contains("title: \"需要登录\"") && webMount.contains("tint: AmberTheme.accent"),
            "WebMount add-site login toggle row icon follows runtime accent"
        )
        // Narrow: the login-toggle row must not still pin status amber.
        if let toggleRange = webMount.range(of: "title: \"需要登录\"") {
            let window = webMount[toggleRange.lowerBound...].prefix(280)
            XCTAssertFalse(
                window.contains("tint: AmberTheme.accentAmber"),
                "需要登录 row tint must not be fixed status amber"
            )
        } else {
            XCTFail("missing 需要登录 toggle")
        }
    }

    // MARK: - Installed theme library

    func testThemeLibraryUpsertRemoveAndBuiltinSkip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-theme-lib-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = AmberThemePackLibrary(
            fileURL: dir.appendingPathComponent("library.json")
        )

        let custom = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "fixture-rose",
            displayName: "暖纸 · 玫红",
            paper: .paper,
            accent: .rose
        ))
        XCTAssertEqual(try library.upsert(custom), .installed)
        XCTAssertEqual(library.installed.map(\.id), ["fixture-rose"])

        var renamed = custom
        renamed.displayName = "玫红改名"
        XCTAssertEqual(try library.upsert(renamed), .installed)
        XCTAssertEqual(library.installed.count, 1)
        XCTAssertEqual(library.installed[0].displayName, "玫红改名")

        let builtinDoc = AmberThemePackTransfer.document(from: AmberThemePack.builtins[0])
        XCTAssertEqual(try library.upsert(builtinDoc), .builtinIdentity)
        XCTAssertFalse(library.contains(id: builtinDoc.id))

        XCTAssertEqual(try library.remove(ids: ["fixture-rose", "sit-terracotta"]), 1)
        XCTAssertTrue(library.installed.isEmpty)

        // Reload from disk after empty persist (file removed).
        let reloaded = AmberThemePackLibrary(fileURL: dir.appendingPathComponent("library.json"))
        XCTAssertTrue(reloaded.installed.isEmpty)
    }

    func testThemeLibraryPersistsAcrossInstances() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-theme-lib-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("library.json")

        let writer = AmberThemePackLibrary(fileURL: url)
        let doc = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "fixture-mist",
            displayName: "雾蓝",
            paper: .white,
            accent: .mistBlue
        ))
        try writer.upsert(doc)

        let reader = AmberThemePackLibrary(fileURL: url)
        XCTAssertEqual(reader.installed.map(\.id), ["fixture-mist"])
    }

    func testBuiltinMetadataEditKeepsCustomIdentityForSubsequentPatch() throws {
        let builtin = AmberThemePack.builtins[0]
        let original = AmberThemePackTransfer.document(from: builtin)
        runtime.apply(builtin)

        let shared = AmberThemePackLibrary.shared
        let previous = shared.installed
        defer {
            _ = try? shared.remove(ids: Set(shared.installed.map(\.id)))
            for pack in previous {
                _ = try? shared.upsert(pack)
            }
        }
        _ = try? shared.remove(ids: Set(shared.installed.map(\.id)))

        let service = IOSThemePackToolService(runtime: runtime, library: shared)
        let renamed = "\(builtin.displayName) · 改名"
        let first = try service.prepareImport(argumentsJSON: toolJSON([
            "base_id": "current",
            "display_name": renamed,
        ]))

        XCTAssertFalse(AmberThemePackLibrary.isBuiltinId(first.id))
        var expected = original
        expected.id = first.id
        expected.displayName = renamed
        XCTAssertEqual(first, expected, "内置主题只改名称时，视觉槽位必须完整保留")
        _ = try service.commitPreparedImport()

        XCTAssertEqual(shared.installed.count, 1)
        XCTAssertEqual(runtime.matchingThemeId, first.id)
        let firstSnapshot = AmberThemePackTransfer.document(from: runtime)
        XCTAssertEqual(firstSnapshot.id, first.id)
        XCTAssertEqual(firstSnapshot.displayName, renamed)

        // This is the id the Appearance editor snapshots for its next edit.
        let uiBaseID = firstSnapshot.id
        let secondName = "\(builtin.displayName) · 二次改名"
        let second = try service.prepareImport(argumentsJSON: toolJSON([
            "base_id": uiBaseID,
            "display_name": secondName,
        ]))
        XCTAssertEqual(second.id, first.id, "已保存自定义主题的 patch 不得派生新 id")
        _ = try service.commitPreparedImport()

        XCTAssertEqual(shared.installed.count, 1)
        XCTAssertEqual(shared.installed.first?.id, first.id)
        XCTAssertEqual(shared.installed.first?.displayName, secondName)
        XCTAssertEqual(runtime.matchingThemeId, first.id)
        XCTAssertEqual(AmberThemePackTransfer.document(from: runtime).id, first.id)
    }

    func testApplyingSecondIdenticalInstalledThemeKeepsExplicitIdentity() throws {
        let shared = AmberThemePackLibrary.shared
        let previous = shared.installed
        defer {
            runtime.apply(.neutral)
            _ = try? shared.remove(ids: Set(shared.installed.map(\.id)))
            for pack in previous {
                _ = try? shared.upsert(pack)
            }
        }
        _ = try? shared.remove(ids: Set(shared.installed.map(\.id)))

        let first = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "identical-style-first",
            displayName: "同样式甲",
            paper: .paper,
            accent: .rose,
            canvasStyle: .dotGrid,
            brandMark: .serifWordmark,
            shortcutIconStyle: .phosphorFill,
            chromeTypeface: .rounded,
            canvasScope: .shell,
            bubbleChrome: .soft,
            glassChrome: .quieter,
            emptyArt: .character
        ))
        var second = first
        second.id = "identical-style-second"
        second.displayName = "同样式乙"
        XCTAssertEqual(first.paper, second.paper)
        XCTAssertEqual(first.canvasStyle, second.canvasStyle)
        XCTAssertEqual(first.brandMark, second.brandMark)
        XCTAssertEqual(first.chromeTypeface, second.chromeTypeface)

        XCTAssertEqual(try shared.upsert(first), .installed)
        XCTAssertEqual(try shared.upsert(second), .installed)
        try runtime.apply(second)

        XCTAssertEqual(runtime.matchingThemeId, second.id)
        let snapshot = AmberThemePackTransfer.document(from: runtime)
        XCTAssertEqual(snapshot.id, second.id)
        XCTAssertEqual(snapshot.displayName, second.displayName)
        XCTAssertNotEqual(snapshot.id, first.id)
        XCTAssertNotEqual(runtime.matchingThemeId, first.id)
    }

    func testThemeIdentityPersistsAndManualPaperOrAccentSelectionClearsIt() throws {
        let defaults = UserDefaults.standard
        let identityIDKey = "app.amber.ios.theme.selectedThemeID"
        let identityNameKey = "app.amber.ios.theme.selectedThemeName"
        let identityDocument = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "identity-persistence",
            displayName: "身份持久化",
            paper: .white,
            accent: .mistBlue
        ))
        defer { runtime.apply(.neutral) }

        try runtime.apply(identityDocument)
        XCTAssertEqual(runtime.selectedThemeID, identityDocument.id)
        XCTAssertEqual(runtime.selectedThemeName, identityDocument.displayName)
        XCTAssertEqual(AmberThemePackTransfer.document(from: runtime).id, identityDocument.id)
        XCTAssertEqual(defaults.string(forKey: identityIDKey), identityDocument.id)
        XCTAssertEqual(defaults.string(forKey: identityNameKey), identityDocument.displayName)

        // Re-selecting the same accent is a no-op and must keep the identity.
        runtime.apply(.mistBlue)
        XCTAssertEqual(runtime.selectedThemeID, identityDocument.id)
        XCTAssertEqual(runtime.selectedThemeName, identityDocument.displayName)

        try runtime.apply(identityDocument)
        runtime.apply(.rose)
        XCTAssertNil(runtime.selectedThemeID, "手动选择不同强调色必须清除主题身份")
        XCTAssertNil(runtime.selectedThemeName)
        XCTAssertNil(defaults.string(forKey: identityIDKey))
        XCTAssertNil(defaults.string(forKey: identityNameKey))

        try runtime.apply(identityDocument)
        // Re-selecting the same paper is a no-op and must keep the identity.
        runtime.apply(.white)
        XCTAssertEqual(runtime.selectedThemeID, identityDocument.id)
        XCTAssertEqual(runtime.selectedThemeName, identityDocument.displayName)

        runtime.apply(.pi)
        XCTAssertNil(runtime.selectedThemeID, "手动选择不同 paper 必须清除主题身份")
        XCTAssertNil(runtime.selectedThemeName)
        XCTAssertNil(defaults.string(forKey: identityIDKey))
        XCTAssertNil(defaults.string(forKey: identityNameKey))
    }

    func testMatchingThemeIdIncludesInstalledLibraryPack() throws {
        let shared = AmberThemePackLibrary.shared
        let previous = shared.installed
        defer {
            // Restore shared library so other tests / device state stay isolated.
            _ = try? shared.remove(ids: Set(shared.installed.map(\.id)))
            for pack in previous {
                _ = try? shared.upsert(pack)
            }
        }
        _ = try? shared.remove(ids: Set(shared.installed.map(\.id)))

        let doc = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "fixture-ink",
            displayName: "中性白 · 墨",
            paper: .white,
            accent: .ink
        ))
        XCTAssertEqual(try shared.upsert(doc), .installed)
        try runtime.apply(doc)
        XCTAssertEqual(runtime.matchingThemeId, "fixture-ink")
        XCTAssertNil(runtime.matchingPack)
        XCTAssertFalse(runtime.isCustomCombination)

        let exported = AmberThemePackTransfer.document(from: runtime)
        XCTAssertEqual(exported.id, "fixture-ink")
        XCTAssertEqual(exported.displayName, "中性白 · 墨")

        XCTAssertEqual(try shared.remove(ids: ["fixture-ink"]), 1)
        XCTAssertNil(runtime.matchingThemeId)
        XCTAssertTrue(runtime.isCustomCombination)
        let afterRemove = AmberThemePackTransfer.document(from: runtime)
        XCTAssertEqual(afterRemove.id, "custom")
    }

    func testDeletingTryOnBaselineDoesNotRestoreDeletedIdentityOnDiscard() throws {
        let library = AmberThemePackLibrary.shared
        let previous = library.installed
        defer {
            runtime.discardTryOn()
            _ = try? library.remove(ids: Set(library.installed.map(\.id)))
            for document in previous { try? library.upsert(document) }
        }
        _ = try library.remove(ids: Set(library.installed.map(\.id)))
        let document = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "deleted-preview-base", displayName: "删除前", paper: .white, accent: .ink
        ))
        try library.upsert(document)
        try runtime.apply(document)
        let service = IOSThemePackToolService(runtime: runtime, library: library)
        _ = try service.prepareImport(argumentsJSON: toolJSON([
            "base_id": document.id, "display_name": "预览中",
        ]))
        let sessionID = runtime.tryOnSession?.id
        _ = try library.remove(ids: [document.id])
        XCTAssertEqual(runtime.tryOnSession?.id, sessionID, "删除不能替换正在等待确认的试穿会话")
        service.discardPreparedImport()
        XCTAssertEqual(AmberThemePackTransfer.document(from: runtime).id, "custom")
        XCTAssertNil(UserDefaults.standard.string(forKey: "app.amber.ios.theme.selectedThemeID"))
        XCTAssertTrue(library.installed.isEmpty)
        XCTAssertTrue(document.matches(runtime: runtime), "还原外观但不恢复已经删除的主题身份")
    }

    func testThemeLibraryUpsertRollsBackWhenPersistFails() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-theme-lib-missing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // Place a regular file where persist expects a directory parent.
        let blocker = root.appendingPathComponent("no-such-dir")
        try Data("not-a-dir".utf8).write(to: blocker)
        let libraryURL = blocker.appendingPathComponent("library.json")

        let library = AmberThemePackLibrary(fileURL: libraryURL)
        let doc = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "fixture-fail",
            displayName: "失败",
            paper: .white,
            accent: .rose
        ))
        XCTAssertThrowsError(try library.upsert(doc))
        XCTAssertTrue(library.installed.isEmpty, "persist failure must not leave dirty memory")
    }

    func testTryOnDoesNotPersistUntilCommit() throws {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        let paperKey = "app.amber.ios.theme.paper"
        let accentKey = "app.amber.ios.theme.accentHex"
        let persistedPaper = UserDefaults.standard.string(forKey: paperKey)
        let persistedAccent = UserDefaults.standard.object(forKey: accentKey) as? Int

        let candidate = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "rain-bookstore",
            displayName: "雨天书店",
            paper: .paper,
            accent: .terracotta,
            canvasStyle: .dotGrid,
            brandMark: .serifWordmark,
            canvasScope: .shell
        ))
        try runtime.beginTryOn(candidate)

        XCTAssertTrue(runtime.isTryOnActive)
        XCTAssertEqual(runtime.tryOnDisplayName, "雨天书店")
        XCTAssertEqual(runtime.paper, .paper)
        XCTAssertEqual(runtime.accentHex, AmberAccentOption.terracotta.accentHex)
        XCTAssertEqual(runtime.canvasStyle, .dotGrid)
        XCTAssertEqual(UserDefaults.standard.string(forKey: paperKey), persistedPaper)
        XCTAssertEqual(UserDefaults.standard.object(forKey: accentKey) as? Int, persistedAccent)

        runtime.discardTryOn()
        XCTAssertFalse(runtime.isTryOnActive)
        XCTAssertEqual(runtime.paper, .notion)
        XCTAssertEqual(runtime.accentHex, AmberAccentOption.notionBlue.accentHex)
        XCTAssertEqual(UserDefaults.standard.string(forKey: paperKey), persistedPaper)
        XCTAssertEqual(UserDefaults.standard.object(forKey: accentKey) as? Int, persistedAccent)
    }

    func testTryOnCommitPersistsAndSecondTryOnKeepsOriginalBaseline() throws {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        let sit = AmberThemePackTransfer.document(from: AmberThemePack.builtins.first { $0.id == "sit-terracotta" }!)
        var first = sit
        first.id = "try-on-first"
        first.displayName = "第一套"
        var second = sit
        second.id = "try-on-second"
        second.displayName = "第二套"
        second.accentHex = AmberThemePackTransfer.hexString(AmberAccentOption.mistBlue.accentHex)
        second.inkHex = AmberThemePackTransfer.hexString(AmberAccentOption.mistBlue.inkHex)

        try runtime.beginTryOn(first)
        try runtime.beginTryOn(second)
        XCTAssertEqual(runtime.tryOnDisplayName, "第二套")
        XCTAssertEqual(runtime.accentHex, AmberAccentOption.mistBlue.accentHex)

        try runtime.commitTryOn()
        XCTAssertFalse(runtime.isTryOnActive)
        XCTAssertEqual(runtime.paper, .paper)
        XCTAssertEqual(runtime.accentHex, AmberAccentOption.mistBlue.accentHex)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "app.amber.ios.theme.paper"), "paper")
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: "app.amber.ios.theme.accentHex") as? Int,
            Int(AmberAccentOption.mistBlue.accentHex)
        )
    }

    func testTryOnRejectsBuiltinIdAndImmersivePaper() throws {
        let builtin = AmberThemePackTransfer.document(from: AmberThemePack.builtins[0])
        XCTAssertThrowsError(try runtime.beginTryOn(builtin)) { error in
            XCTAssertEqual(error as? AmberThemeTryOnError, .reservedBuiltinId("sit-terracotta"))
        }
        XCTAssertFalse(runtime.isTryOnActive)

        var immersive = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "try-garnet",
            displayName: "绛红",
            paper: .neutral,
            accent: .rose
        ))
        immersive.paper = "garnet"
        XCTAssertThrowsError(try runtime.beginTryOn(immersive))
        XCTAssertFalse(runtime.isTryOnActive)
    }

    func testEndingTryOnWithoutRestoreThenApplyPersistsVisibleTheme() throws {
        runtime.apply(AmberThemePack.builtins.first { $0.id == "notion-blue" }!)
        let paperKey = "app.amber.ios.theme.paper"
        let candidate = AmberThemePackTransfer.document(from: AmberThemePack(
            id: "rain-bookstore",
            displayName: "雨天书店",
            paper: .paper,
            accent: .terracotta,
            canvasStyle: .dotGrid,
            brandMark: .serifWordmark,
            canvasScope: .shell
        ))
        try runtime.beginTryOn(candidate)
        XCTAssertEqual(UserDefaults.standard.string(forKey: paperKey), "notion")

        let visible = AmberThemePackTransfer.document(from: runtime)
        runtime.endTryOnWithoutRestore()
        try runtime.apply(visible)
        XCTAssertFalse(runtime.isTryOnActive)
        XCTAssertEqual(UserDefaults.standard.string(forKey: paperKey), "paper")
        XCTAssertEqual(runtime.paper, .paper)
    }

    // MARK: - Starbucks Forest Oat & optional dark accent slots

    func testStarbucksForestPresetValuesAndDarkAccentResolution() throws {
        let preset = try XCTUnwrap(
            AmberArquielThemePresets.all.first { $0.id == "arquiel-starbucks-forest" }
        )
        XCTAssertEqual(preset.displayName, "星巴克 · 森林燕麦")
        XCTAssertEqual(preset.paper, AmberThemeRuntime.Paper.paper.rawValue)
        XCTAssertEqual(preset.accentHex, "#006241")
        XCTAssertEqual(preset.inkHex, "#F2F0EB")
        XCTAssertEqual(preset.darkAccentHex, "#CBA258")
        XCTAssertEqual(preset.darkInkHex, "#1E3932")
        XCTAssertEqual(preset.canvasStyle, AmberCanvasStyle.flat.rawValue)
        XCTAssertEqual(preset.brandMark, AmberBrandMarkStyle.serifWordmark.rawValue)
        XCTAssertEqual(preset.shortcutIconStyle, AmberShortcutIconStyle.phosphorFill.rawValue)
        XCTAssertEqual(preset.chromeTypeface, AmberChromeTypeface.system.rawValue)
        XCTAssertEqual(preset.design?.light?.background, "#F2F0EB")
        XCTAssertEqual(preset.design?.light?.surface, "#E9E5DC")
        XCTAssertEqual(preset.design?.light?.foreground, "#1E3932")
        XCTAssertEqual(preset.design?.light?.mutedForeground, "#556B63")
        XCTAssertEqual(preset.design?.light?.border, "#D6D0C4")
        XCTAssertEqual(preset.design?.dark?.background, "#11211D")
        XCTAssertEqual(preset.design?.dark?.surface, "#1E3932")
        XCTAssertEqual(preset.design?.dark?.foreground, "#F2F0EB")
        XCTAssertEqual(preset.design?.dark?.mutedForeground, "#B0BEB7")
        XCTAssertEqual(preset.design?.dark?.border, "#335248")
        XCTAssertNil(preset.design?.gradient)
        XCTAssertEqual(preset.design?.patterns, [])
        XCTAssertEqual(preset.resolvedAccentHex(dark: false), 0x006241)
        XCTAssertEqual(preset.resolvedAccentHex(dark: true), 0xCBA258)
        XCTAssertEqual(preset.resolvedInkHex(dark: false), 0xF2F0EB)
        XCTAssertEqual(preset.resolvedInkHex(dark: true), 0x1E3932)

        try AmberThemePackTransfer.validate(preset)
        try runtime.apply(preset)
        XCTAssertTrue(preset.matches(runtime: runtime))
        XCTAssertEqual(runtime.darkAccentHex, 0xCBA258)
        XCTAssertEqual(runtime.darkAccentInkHex, 0x1E3932)

        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        XCTAssertEqual(resolvedHex(AmberTheme.accent, traits: light), 0x006241)
        XCTAssertEqual(resolvedHex(AmberTheme.accentInk, traits: light), 0xF2F0EB)
        XCTAssertEqual(resolvedHex(AmberTheme.accentTint, traits: light), 0x006241)
        XCTAssertEqual(resolvedHex(AmberTheme.focusRing, traits: light), 0x006241)
        XCTAssertEqual(resolvedHex(AmberTheme.activeCard, traits: light), 0x006241)
        XCTAssertEqual(resolvedHex(AmberTheme.avatarActive, traits: light), 0x006241)
        XCTAssertEqual(resolvedHex(AmberTheme.avatarActiveInk, traits: light), 0x006241)
        XCTAssertEqual(resolvedHex(AmberTheme.activeAvatarGlow, traits: light), 0x006241)

        XCTAssertEqual(resolvedHex(AmberTheme.accent, traits: dark), 0xCBA258)
        XCTAssertEqual(resolvedHex(AmberTheme.accentInk, traits: dark), 0x1E3932)
        XCTAssertEqual(resolvedHex(AmberTheme.accentTint, traits: dark), 0xCBA258)
        XCTAssertEqual(resolvedHex(AmberTheme.focusRing, traits: dark), 0xCBA258)
        XCTAssertEqual(resolvedHex(AmberTheme.activeCard, traits: dark), 0xCBA258)
        XCTAssertEqual(resolvedHex(AmberTheme.avatarActive, traits: dark), 0xCBA258)
        XCTAssertEqual(resolvedHex(AmberTheme.avatarActiveInk, traits: dark), 0xCBA258)
        XCTAssertEqual(resolvedHex(AmberTheme.activeAvatarGlow, traits: dark), 0xCBA258)

        let tool = ChatActivityIslandState.activity(kind: .tool, title: "Tool", systemImage: "wrench", tint: .accent)
        XCTAssertEqual(ChatActivityIslandMapping.glowSpec(for: tool, terminalHold: false, dark: false), .hue(hex: 0x006241))
        XCTAssertEqual(ChatActivityIslandMapping.glowSpec(for: tool, terminalHold: false, dark: true), .hue(hex: 0xCBA258))

        let lightMiniApp = IOSMiniAppThemeBridge.payload(runtime: runtime, dark: false)
        XCTAssertEqual(lightMiniApp.background, "#F2F0EB")
        XCTAssertEqual(lightMiniApp.primary, "#006241")
        XCTAssertEqual(lightMiniApp.primaryInk, "#F2F0EB")
        let darkMiniApp = IOSMiniAppThemeBridge.payload(runtime: runtime, dark: true)
        XCTAssertEqual(darkMiniApp.background, "#11211D")
        XCTAssertEqual(darkMiniApp.primary, "#CBA258")
        XCTAssertEqual(darkMiniApp.primaryInk, "#1E3932")
    }

    func testDarkAccentFallbackAndNoBleedOnThemeOrAccentSwitch() throws {
        let starbucks = try XCTUnwrap(
            AmberArquielThemePresets.all.first { $0.id == "arquiel-starbucks-forest" }
        )
        let warmEditorial = try XCTUnwrap(
            AmberArquielThemePresets.all.first { $0.id == "arquiel-warm-editorial" }
        )
        let darkAccentKey = "app.amber.ios.theme.darkAccentHex"
        let darkInkKey = "app.amber.ios.theme.darkAccentInkHex"
        let dark = UITraitCollection(userInterfaceStyle: .dark)

        try runtime.apply(starbucks)
        XCTAssertEqual(UserDefaults.standard.object(forKey: darkAccentKey) as? Int, 0xCBA258)
        XCTAssertEqual(UserDefaults.standard.object(forKey: darkInkKey) as? Int, 0x1E3932)

        // Switching to a preset without dark accent clears dark slots and falls back to accentHex/inkHex.
        try runtime.apply(warmEditorial)
        XCTAssertNil(runtime.darkAccentHex)
        XCTAssertNil(runtime.darkAccentInkHex)
        XCTAssertNil(UserDefaults.standard.object(forKey: darkAccentKey))
        XCTAssertNil(UserDefaults.standard.object(forKey: darkInkKey))
        XCTAssertTrue(warmEditorial.matches(runtime: runtime))
        XCTAssertEqual(resolvedHex(AmberTheme.accent, traits: dark), 0xC96442)
        XCTAssertEqual(resolvedHex(AmberTheme.accentInk, traits: dark), 0xFFFFFF)

        // Switching to a builtin pack clears dark slots.
        try runtime.apply(starbucks)
        runtime.apply(AmberThemePack.builtins[0])
        XCTAssertNil(runtime.darkAccentHex)
        XCTAssertNil(runtime.darkAccentInkHex)
        XCTAssertEqual(runtime.matchingPack?.id, AmberThemePack.builtins[0].id)

        // Manually changing accent option clears dark slots and theme identity.
        try runtime.apply(starbucks)
        runtime.apply(.mistBlue)
        XCTAssertNil(runtime.darkAccentHex)
        XCTAssertNil(runtime.darkAccentInkHex)
        XCTAssertNil(runtime.selectedThemeID)
        XCTAssertEqual(resolvedHex(AmberTheme.accent, traits: dark), AmberAccentOption.mistBlue.accentHex)
        XCTAssertEqual(resolvedHex(AmberTheme.accentInk, traits: dark), AmberAccentOption.mistBlue.inkHex)
    }

    func testDarkAccentImportExportCompatibilityAndValidation() throws {
        let starbucks = try XCTUnwrap(
            AmberArquielThemePresets.all.first { $0.id == "arquiel-starbucks-forest" }
        )
        try runtime.apply(starbucks)

        let exportedData = try AmberThemePackTransfer.encode(AmberThemePackTransfer.document(from: runtime))
        let decoded = try AmberThemePackTransfer.decode(exportedData)
        XCTAssertEqual(decoded.darkAccentHex, "0xCBA258")
        XCTAssertEqual(decoded.darkInkHex, "0x1E3932")

        // Round-trip via apply matches the preset.
        runtime.apply(AmberThemePack.builtins[0])
        try runtime.apply(decoded)
        XCTAssertTrue(starbucks.matches(runtime: runtime))

        // Legacy v1 JSON without darkAccentHex/darkInkHex decodes cleanly as nil.
        let legacyJSON = """
        {
          "format": "amber.theme.pack",
          "version": 1,
          "id": "legacy-no-dark-accent",
          "displayName": "旧版配方",
          "paper": "paper",
          "accentHex": "#006241",
          "inkHex": "#F2F0EB",
          "canvasStyle": "flat",
          "brandMark": "systemWordmark",
          "shortcutIconStyle": "phosphorFill",
          "chromeTypeface": "system"
        }
        """
        let legacyDoc = try AmberThemePackTransfer.decode(Data(legacyJSON.utf8))
        XCTAssertNil(legacyDoc.darkAccentHex)
        XCTAssertNil(legacyDoc.darkInkHex)
        try runtime.apply(legacyDoc)
        XCTAssertNil(runtime.darkAccentHex)
        XCTAssertNil(runtime.darkAccentInkHex)

        // Invalid hex rejected.
        var badHex = starbucks
        badHex.darkAccentHex = "#ZZZZZZ"
        XCTAssertThrowsError(try AmberThemePackTransfer.validate(badHex)) { error in
            XCTAssertEqual(error as? AmberThemePackTransferError, .invalidHex("#ZZZZZZ"))
        }

        // Low contrast dark accent/ink pair rejected.
        var lowContrast = starbucks
        lowContrast.darkAccentHex = "#808080"
        lowContrast.darkInkHex = "#909090"
        XCTAssertThrowsError(try AmberThemePackTransfer.validate(lowContrast)) { error in
            guard case .insufficientContrast = error as? AmberThemePackTransferError else {
                return XCTFail("expected insufficientContrast, got \(error)")
            }
        }
    }

    private func source(_ relativePath: String) throws -> String {
        let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return try String(
            contentsOf: testsDirectory.deletingLastPathComponent().appendingPathComponent(relativePath),
            encoding: .utf8
        )
    }

    private func toolJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            XCTFail("无法编码主题工具参数")
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func resolvedHex(_ color: Color, traits: UITraitCollection) -> UInt32 {
        let resolved = UIColor(color).resolvedColor(with: traits)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        XCTAssertTrue(resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
        let r = UInt32((red * 255).rounded())
        let g = UInt32((green * 255).rounded())
        let b = UInt32((blue * 255).rounded())
        return (r << 16) | (g << 8) | b
    }
}
