import CoreGraphics
import Foundation
import XCTest
@testable import AmberMac

final class DesktopSearchImageCuratorTests: XCTestCase {
    func testImageDedupeKeyStripsCDNAndTrackingParamsAndUnwrapsProxiesWithoutAffectingWebURLKey() {
        let a = "https://www.ign.com/uploads/2026/12/tga-goty-winner.jpg?w=1200&h=675&fit=crop&auto=webp&q=80&utm_source=exa"
        let b = "http://ign.com/uploads/2026/12/tga-goty-winner.jpg?width=640&quality=60&dpr=2&impolicy=resize"
        XCTAssertEqual(
            DesktopSearchURLIdentity.imageDedupeKey(for: a),
            DesktopSearchURLIdentity.imageDedupeKey(for: b)
        )
        // General webpage dedupeKey keeps query parameters intact.
        XCTAssertNotEqual(
            DesktopSearchURLIdentity.dedupeKey(for: a),
            DesktopSearchURLIdentity.dedupeKey(for: b)
        )

        let proxied = "https://www.theverge.com/_next/image?url=https%3A%2F%2Fcdn.theverge.com%2Ftga%2Ftrophy.jpg%3Fw%3D900&w=640&q=75"
        let direct = "https://cdn.theverge.com/tga/trophy.jpg?width=1600&format=avif"
        XCTAssertEqual(
            DesktopSearchURLIdentity.imageDedupeKey(for: proxied),
            DesktopSearchURLIdentity.imageDedupeKey(for: direct)
        )

        let cloudflare = "https://gamespot.com/cdn-cgi/image/width=800,quality=80,format=auto/assets/tga-stage-2026.jpg"
        let origin = "https://www.gamespot.com/assets/tga-stage-2026.jpg"
        XCTAssertEqual(
            DesktopSearchURLIdentity.imageDedupeKey(for: cloudflare),
            DesktopSearchURLIdentity.imageDedupeKey(for: origin)
        )
    }

    func testImageFilenameDedupeKeyCollapsesResolutionAndExtensionVariants() {
        let large = "https://cdn.polygon.com/2026/12/tga-awards-trophy-1200x675.jpg"
        let small = "https://cdn.polygon.com/2026/12/tga-awards-trophy-640x360.webp"
        let retina = "https://cdn.polygon.com/2026/12/tga-awards-trophy@2x.png"
        let keyLarge = DesktopSearchURLIdentity.imageFilenameDedupeKey(for: large)
        XCTAssertNotNil(keyLarge)
        XCTAssertEqual(keyLarge, DesktopSearchURLIdentity.imageFilenameDedupeKey(for: small))
        XCTAssertEqual(keyLarge, DesktopSearchURLIdentity.imageFilenameDedupeKey(for: retina))

        // Generic stems like image.png / cover.jpg do not falsely collide.
        XCTAssertNil(DesktopSearchURLIdentity.imageFilenameDedupeKey(for: "https://example.com/a/cover.jpg"))
        XCTAssertNil(DesktopSearchURLIdentity.imageFilenameDedupeKey(for: "https://example.com/a/image.png"))
    }

    func testLowQualityURLFilteringRejectsNoiseAndKeepsEditorialMedia() {
        let noisyURLs = [
            "https://example.com/favicon.ico",
            "https://example.com/assets/site-logo.png",
            "https://example.com/images/brand/logo.webp",
            "https://example.com/users/avatar/42.jpg",
            "https://example.com/static/icons/share.png",
            "https://example.com/media/vector-graphic.svg",
            "https://example.com/img/placeholder-card.jpg",
            "https://example.com/track/1x1.gif",
            "https://example.com/img/photo.jpg?w=64&h=64",
            "https://example.com/thumbs/48x48/game.png",
            "https://example.com/ui/spritesheet.png",
            "https://example.com/badges/verified.png"
        ]
        for url in noisyURLs {
            XCTAssertTrue(DesktopSearchImageCurator.isLowQualityImageURL(url), "Should reject noisy URL: \(url)")
        }

        let validURLs = [
            "https://exa.ai/og.png",
            "https://cdn.ign.com/2026/12/tga-2026-winners-hero.jpg?w=1200",
            "https://assets.gamespot.com/a/uploads/scale_super/tga-trophy.webp"
        ]
        for url in validURLs {
            XCTAssertFalse(DesktopSearchImageCurator.isLowQualityImageURL(url), "Should allow editorial URL: \(url)")
        }
    }

    func testCurateTurnImagesDeduplicatesRanksAndCapsPerHostAndTotal() {
        let candidates: [DesktopMessageImage] = [
            // Low-quality noise
            DesktopMessageImage(url: "https://ign.com/favicon.ico", title: "TGA 2026"),
            DesktopMessageImage(url: "https://ign.com/assets/logo.svg", title: "TGA 2026"),
            // Duplicate across search steps (CDN param variation)
            DesktopMessageImage(
                url: "https://cdn.ign.com/tga-2026-goty.jpg?w=1200&q=85",
                name: "The Game Awards 2026 Winners",
                title: "The Game Awards 2026 Winners",
                sourceURL: "https://www.ign.com/articles/tga-2026-winners"
            ),
            DesktopMessageImage(
                url: "https://cdn.ign.com/tga-2026-goty.jpg?w=640&auto=webp",
                name: "The Game Awards 2026 Winners",
                title: "The Game Awards 2026 Winners",
                sourceURL: "https://ign.com/articles/tga-2026-winners/"
            ),
            // Same source + same article title duplicate (different hash URL from same article)
            DesktopMessageImage(
                url: "https://cdn.ign.com/media/hash-99887766.jpg",
                name: "The Game Awards 2026 Winners",
                title: "The Game Awards 2026 Winners",
                sourceURL: "https://ign.com/articles/tga-2026-winners"
            ),
            // Unrelated low-relevance image
            DesktopMessageImage(
                url: "https://randomblog.example.com/2024/pasta-recipe.jpg",
                title: "Homemade Pasta Recipe",
                sourceURL: "https://randomblog.example.com/pasta"
            ),
            // Multiple relevant images from diverse hosts
            DesktopMessageImage(
                url: "https://cdn.gamespot.com/tga-2026-best-rpg.jpg",
                title: "TGA 2026 Best RPG Winner",
                sourceURL: "https://www.gamespot.com/tga-2026"
            ),
            DesktopMessageImage(
                url: "https://cdn.gamespot.com/tga-2026-best-action.jpg",
                title: "TGA 2026 Best Action Winner",
                sourceURL: "https://www.gamespot.com/tga-2026-action"
            ),
            DesktopMessageImage(
                url: "https://cdn.gamespot.com/tga-2026-best-music.jpg",
                title: "TGA 2026 Best Score Winner",
                sourceURL: "https://www.gamespot.com/tga-2026-music"
            ),
            DesktopMessageImage(
                url: "https://media.polygon.com/tga-2026-indie.jpg",
                title: "TGA 2026 Best Indie Game",
                sourceURL: "https://www.polygon.com/tga-2026-indie"
            ),
            DesktopMessageImage(
                url: "https://static.eurogamer.net/tga-2026-narrative.jpg",
                title: "TGA 2026 Best Narrative",
                sourceURL: "https://www.eurogamer.net/tga-2026"
            ),
            DesktopMessageImage(
                url: "https://images.kotaku.com/tga-2026-stage.jpg",
                title: "TGA 2026 Ceremony Highlights",
                sourceURL: "https://kotaku.com/tga-2026"
            ),
            DesktopMessageImage(
                url: "https://img.gcores.com/tga-2026-summary.jpg",
                title: "TGA 2026 年度奖项完整名单",
                sourceURL: "https://www.gcores.com/articles/tga-2026"
            ),
            DesktopMessageImage(
                url: "https://img.gamersky.com/tga-2026-list.jpg",
                title: "2026 TGA 获奖名单汇总",
                sourceURL: "https://www.gamersky.com/news/tga-2026"
            ),
            DesktopMessageImage(
                url: "https://img.3dmgame.com/tga-2026-winners.jpg",
                title: "TGA 2026 获奖作品一览",
                sourceURL: "https://www.3dmgame.com/tga-2026"
            )
        ]

        let curated = DesktopSearchImageCurator.curateTurnImages(
            from: candidates,
            queryContext: "看看今天 TGA 2026 都出了哪些奖项了 Winners",
            maxPerHost: 2,
            maxCount: 8
        )

        XCTAssertLessThanOrEqual(curated.count, 8, "Curated turn images must be capped at 8")
        // Verify IGN duplicates collapsed to 1
        let ignCount = curated.filter { ($0.sourceURL ?? $0.url).contains("ign.com") }.count
        XCTAssertEqual(ignCount, 1)
        // Verify per-host cap (gamespot had 3 distinct articles, must be <= 2)
        let gamespotCount = curated.filter { ($0.sourceURL ?? $0.url).contains("gamespot.com") }.count
        XCTAssertLessThanOrEqual(gamespotCount, 2)
        // Verify unrelated pasta image did not beat relevant TGA images into top 8
        XCTAssertFalse(curated.contains { $0.url.contains("pasta-recipe") })
    }

    func testImageQualityEvaluatorRejectsTinyExtremeBlankWhiteAndSolidTiles() throws {
        let tiny = try makeTestImage(width: 80, height: 60) { x, y in
            (UInt8((x * 3) % 255), UInt8((y * 4) % 255), 120, 255)
        }
        XCTAssertFalse(DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(tiny))

        let extremeBanner = try makeTestImage(width: 600, height: 100) { x, y in
            (UInt8((x * 2) % 255), UInt8((y * 2) % 255), 140, 255)
        }
        XCTAssertFalse(DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(extremeBanner))

        let pureWhite = try makeTestImage(width: 320, height: 200) { _, _ in (255, 255, 255, 255) }
        XCTAssertFalse(DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(pureWhite))

        let pureTransparent = try makeTestImage(width: 320, height: 200) { _, _ in (0, 0, 0, 0) }
        XCTAssertFalse(DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(pureTransparent))

        let solidGray = try makeTestImage(width: 320, height: 200) { _, _ in (210, 210, 210, 255) }
        XCTAssertFalse(DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(solidGray))

        let realContent = try makeTestImage(width: 320, height: 200) { x, y in
            let r = UInt8((x * 255) / 320)
            let g = UInt8((y * 255) / 200)
            let b = UInt8(((x + y) * 127) / 520)
            return (r, g, b, 255)
        }
        XCTAssertTrue(DesktopSearchImageQualityEvaluator.isAcceptableSearchImage(realContent))
    }

    private func makeTestImage(
        width: Int,
        height: Int,
        pixel: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b, a) = pixel(x, y)
                let offset = (y * width + x) * 4
                data[offset] = r
                data[offset + 1] = g
                data[offset + 2] = b
                data[offset + 3] = a
            }
        }
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: &data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(ctx.makeImage())
    }
}
