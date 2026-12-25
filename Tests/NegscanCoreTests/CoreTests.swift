import ImageIO
import XCTest
@testable import NegscanCore

/// Synthetic holder at the scale the pipeline uses for frame finding: 3200 ppi shrunk 16×.
struct FakeHolder {
    static let factor = 16
    static let ppi = 3200.0
    static let pxPerMM = ppi / 25.4 / Double(factor)   // 7.87
    static let frame = Int((36 * pxPerMM).rounded())   // 283
    static let gap = Int((2 * pxPerMM).rounded())      // 16
    static let base: Float = 0.2
    static let image: Float = 0.05

    var img = FloatImage(width: 540, height: 1908, fill: 0)
    static let stripA = 60..<250
    static let stripB = 300..<490
    static let window = 40..<1870

    /// A real holder: black plastic with two full-length windows that pass open light where no film lies.
    init() {
        fill(Self.stripA, Self.window, 1.0)
        fill(Self.stripB, Self.window, 1.0)
    }

    /// A flat value fills the area; `image` paints uneven picture content, darker than base.
    mutating func fill(_ strip: Range<Int>, _ rows: Range<Int>, _ value: Float) {
        for y in rows {
            for x in strip {
                img[x, y] = value == Self.image ? 0.03 + 0.07 * Float((x * 7 + y * 3) % 10) / 10 : value
            }
        }
    }

    func find() -> [FoundFrame] {
        FrameFinder.find(in: img, factor: Self.factor, ppi: Self.ppi, format: .bw135)
    }
}

final class RasterTests: XCTestCase {
    func testSquare120FramesTurnHalfAndOthersLikeNarrowFilm() {
        XCTAssertEqual(FilmFormat.bw120.turn(frameLengthMM: 56.5), .half)
        XCTAssertEqual(FilmFormat.bw120.turn(frameLengthMM: 43), .counterClockwise)
        XCTAssertEqual(FilmFormat.bw120.turn(frameLengthMM: 69), .counterClockwise)
        XCTAssertEqual(FilmFormat.bw135.turn(frameLengthMM: 36), .counterClockwise)
    }

    func testRotateHalf() {
        let r = Rotate.half([1, 2, 3, 4, 5, 6], width: 3, height: 2)
        XCTAssertEqual(r.width, 3)
        XCTAssertEqual(r.pixels, [6, 5, 4, 3, 2, 1])
    }

    func testTIFFRoundTripKeepsPixelsAndResolution() throws {
        let pixels: [UInt16] = [0, 1, 255, 256, 32768, 65535]
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tif")
        defer { try? FileManager.default.removeItem(at: url) }
        try TIFFIO.writeGray16(pixels, width: 3, height: 2, ppi: 3200, to: url)
        let back = try TIFFIO.readGray16(url)
        XCTAssertEqual(back.pixels, pixels)
        XCTAssertEqual(back.width, 3)
        XCTAssertEqual(back.height, 2)
        XCTAssertEqual(back.ppi, 3200, accuracy: 0.5)
    }

    func testLinearizationEndpoints() {
        let raw = Raw16(width: 3, height: 1, pixels: [0, 65535, 32768], ppi: 3200)
        let lin = Tone.linear(raw, rect: Rect(x: 0, y: 0, width: 3, height: 1))
        XCTAssertEqual(lin.pixels[0], 0)
        XCTAssertEqual(lin.pixels[1], 1, accuracy: 1e-6)
        XCTAssertEqual(lin.pixels[2], 0.2176, accuracy: 1e-3)
    }

    func testRotateCounterClockwise() {
        // 1 2 3      3 6
        // 4 5 6  ->  2 5
        //            1 4
        let r = Rotate.counterClockwise([1, 2, 3, 4, 5, 6], width: 3, height: 2)
        XCTAssertEqual(r.width, 2)
        XCTAssertEqual(r.height, 3)
        XCTAssertEqual(r.pixels, [3, 6, 2, 5, 1, 4])
    }
}

final class FrameFinderTests: XCTestCase {
    /// The start of a roll is often fogged: a band of film a little darker than base, with no gap
    /// between it and the first picture. The other frames show how long a frame really is.
    func testFoggedLeaderIsCutOffTheFirstFrame() {
        let mm = FakeHolder.pxPerMM
        let base: Float = 0.15
        var img = FloatImage(width: 540, height: 1908, fill: 0)
        func paint(_ rows: Range<Int>, _ value: (Int, Int) -> Float) {
            for y in rows { for x in 22..<472 { img[x, y] = value(x, y) } }
        }
        let frame = Int((56 * mm).rounded()), gap = Int(6 * mm), fog = Int(9.5 * mm)
        let starts = [200 + fog, 200 + fog + frame + gap, 200 + fog + 2 * (frame + gap)]
        paint(160..<1890) { _, _ in 0.98 }
        paint(198..<(starts[2] + frame + gap)) { _, _ in base }
        paint(198..<200) { _, _ in 0.05 }               // the cut end of the film
        paint(200..<starts[0]) { _, _ in base * 0.88 }  // fog
        for s in starts {
            paint(s..<(s + frame)) { x, y in 0.01 + 0.06 * Float((x * 7 + y * 3) % 10) / 10 }
        }
        let frames = FrameFinder.find(in: img, factor: 16, ppi: 3200, format: .bw120)
        XCTAssertEqual(frames.count, 3)
        for (f, s) in zip(frames, starts) {
            XCTAssertEqual(Double(f.rect.y), Double(s * 16), accuracy: 48)
            XCTAssertEqual(Double(f.rect.height), Double(frame * 16), accuracy: 96)
        }
    }

    /// Clear-base 120 film in the single wide window: three 6×6 frames with uneven gaps, a bare
    /// film edge along one side and a short tail of base before the open end of the window.
    func testFindsThreeSixBySixFramesOnClearBaseAndTrimsTheFilmEdge() {
        let mm = FakeHolder.pxPerMM
        let base: Float = 0.78
        var img = FloatImage(width: 540, height: 1908, fill: 0)
        let window = 22..<472
        func paint(_ rows: Range<Int>, _ value: (Int, Int) -> Float) {
            for y in rows { for x in window { img[x, y] = value(x, y) } }
        }
        let frame = Int((56.5 * mm).rounded())
        let starts = [258, 258 + frame + Int(5.5 * mm), 258 + 2 * frame + Int(9 * mm)]
        let filmEnd = starts[2] + frame + 8
        paint(160..<1890) { _, _ in 0.98 }
        paint(200..<filmEnd) { _, _ in base }
        // The tail of base after the last frame (8 rows) is shorter than a gap between frames.
        for s in starts {
            // The first 1 mm of the window shows the film edge, a little under base.
            paint(s..<(s + frame)) { x, y in x < 30 ? 0.74 : 0.05 + 0.2 * Float((x * 7 + y * 3) % 10) / 10 }
        }
        
        let frames = FrameFinder.find(in: img, factor: 16, ppi: 3200, format: .bw120)
        XCTAssertEqual(frames.count, 3)
        for (f, s) in zip(frames, starts) {
            XCTAssertEqual(Double(f.rect.y), Double(s * 16), accuracy: 48)
            XCTAssertEqual(Double(f.rect.height), Double(frame * 16), accuracy: 96)
            XCTAssertGreaterThanOrEqual(f.rect.x, 30 * 16)
            XCTAssertEqual(f.baseT, base, accuracy: 0.02)
            XCTAssertFalse(f.partial)
        }
    }

    /// Underexposed frames: one end of a frame is as clear as bare film and merges with the gap,
    /// and the side of a frame is nearly as clear as the film edge. The full frame between them
    /// shows the real length.
    func testThinFramesKeepTheirFullLengthAndWidth() {
        let mm = FakeHolder.pxPerMM
        let base: Float = 0.65
        var img = FloatImage(width: 540, height: 1908, fill: 0)
        func paint(_ rows: Range<Int>, _ cols: Range<Int> = 22..<472, _ value: (Int, Int) -> Float) {
            for y in rows { for x in cols { img[x, y] = value(x, y) } }
        }
        let frame = Int((57 * mm).rounded()), gap = Int(4 * mm), lost = Int(18 * mm)
        let starts = [210, 210 + frame + gap, 210 + 2 * (frame + gap)]
        paint(160..<1890) { _, _ in 0.98 }
        paint(200..<(starts[2] + frame + gap)) { _, _ in base }
        let picture: (Int, Int) -> Float = { x, y in 0.1 + 0.3 * Float((x * 7 + y * 3) % 10) / 10 }
        // Thin frames: 0.9 of base over most of each row, darker only in a part of the length.
        let thin: (Int, Int) -> Float = { x, y in base * (y % 9 == 0 ? 0.7 : 0.9) }
        paint((starts[0] + lost)..<(starts[0] + frame), 22..<472, picture)   // its first 18 mm are clear
        paint(starts[1]..<(starts[1] + frame), 22..<472, picture)
        paint(starts[2]..<(starts[2] + frame - lost), 22..<472, picture)     // its last 18 mm are clear
        for s in [starts[0] + lost, starts[1], starts[2]] {
            paint(s..<(s + frame - lost), 30..<60, thin)           // a thin side next to a 1 mm film edge
        }
        for s in starts { paint(s..<(s + frame), 22..<30) { _, _ in base * 0.96 } }
        let frames = FrameFinder.find(in: img, factor: 16, ppi: 3200, format: .bw120)
        XCTAssertEqual(frames.count, 3)
        for (f, s) in zip(frames, starts) {
            XCTAssertEqual(Double(f.rect.y), Double(s * 16), accuracy: 64)
            XCTAssertEqual(Double(f.rect.height), Double(frame * 16), accuracy: 96)
            XCTAssertEqual(Double(f.rect.x), 30 * 16 + 0.4 * mm * 16, accuracy: 20)
        }
    }

    func testFindsSixPlusOneFramesInShootingOrder() {
        var h = FakeHolder()
        // Strip A: six frames separated by base-level gaps.
        var y = 100
        h.fill(FakeHolder.stripA, y..<(y + 6 * FakeHolder.frame + 5 * FakeHolder.gap), FakeHolder.base)
        var starts: [Int] = []
        for _ in 0..<6 {
            h.fill(FakeHolder.stripA, y..<(y + FakeHolder.frame), FakeHolder.image)
            starts.append(y)
            y += FakeHolder.frame + FakeHolder.gap
        }
        // Strip B: open light, then blank film, then one frame.
        h.fill(FakeHolder.stripB, 100..<1400, 1.0)
        h.fill(FakeHolder.stripB, 1400..<1500, FakeHolder.base)
        h.fill(FakeHolder.stripB, 1500..<(1500 + FakeHolder.frame), FakeHolder.image)

        let frames = h.find()
        XCTAssertEqual(frames.count, 7)
        XCTAssertEqual(frames.map(\.strip), [0, 0, 0, 0, 0, 0, 1])
        // Within a strip the order runs along y.
        let ys = frames.prefix(6).map(\.rect.y)
        XCTAssertEqual(ys, ys.sorted())
        XCTAssertFalse(frames.contains { $0.partial })
        for (f, start) in zip(frames.prefix(6), starts) {
            XCTAssertEqual(Double(f.rect.y), Double(start * 16), accuracy: 48)
            XCTAssertEqual(Double(f.rect.height), 36 / 25.4 * 3200, accuracy: 96)
            XCTAssertEqual(f.baseT, FakeHolder.base, accuracy: 0.01)
        }
        // Sides are trimmed inside the window.
        XCTAssertGreaterThan(frames[0].rect.x, FakeHolder.stripA.lowerBound * 16)
        XCTAssertLessThan(frames[0].rect.x + frames[0].rect.width, FakeHolder.stripA.upperBound * 16)
    }

    func testGlowBesideOpenLightDoesNotWidenTheFrame() {
        var h = FakeHolder()
        // Film in strip B is narrower than what looks lit: a faint glow spills 12 px onto the holder.
        let glow = (FakeHolder.stripB.lowerBound - 12)..<(FakeHolder.stripB.upperBound + 12)
        h.fill(glow, 100..<1400, 0.01)
        h.fill(FakeHolder.stripB, 100..<1400, 1.0)
        h.fill(FakeHolder.stripB, 1500..<(1500 + FakeHolder.frame), FakeHolder.image)
        let frames = h.find()
        XCTAssertEqual(frames.count, 1)
        XCTAssertGreaterThanOrEqual(frames[0].rect.x, FakeHolder.stripB.lowerBound * 16)
        XCTAssertLessThanOrEqual(frames[0].rect.x + frames[0].rect.width, FakeHolder.stripB.upperBound * 16)
    }

    func testEmptyHolderGivesNoFrames() {
        XCTAssertTrue(FakeHolder().find().isEmpty)
        var lidOpen = FakeHolder()
        lidOpen.img = FloatImage(width: 540, height: 1908, fill: 0)
        XCTAssertTrue(lidOpen.find().isEmpty)
    }

    func testDarkBandInsideFrameDoesNotSplitIt() {
        var h = FakeHolder()
        h.fill(FakeHolder.stripA, 300..<400, FakeHolder.base)
        h.fill(FakeHolder.stripA, 400..<(400 + FakeHolder.frame), FakeHolder.image)
        h.fill(FakeHolder.stripA, 520..<530, FakeHolder.base)   // looks like a gap, is not one
        h.fill(FakeHolder.stripA, (400 + FakeHolder.frame)..<800, FakeHolder.base)
        let frames = h.find()
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(Double(frames[0].rect.height), 36 / 25.4 * 3200, accuracy: 96)
    }

    func testThinNightFrameWithShadowsNearBaseStaysWhole() {
        var h = FakeHolder()
        let start = 400, half = FakeHolder.frame / 2
        h.fill(FakeHolder.stripA, 300..<start, FakeHolder.base)
        // Half the frame is featureless shadow only 0.045 D above base, as on an underexposed negative.
        h.fill(FakeHolder.stripA, start..<(start + half), FakeHolder.base * 0.9)
        h.fill(FakeHolder.stripA, (start + half)..<(start + FakeHolder.frame), FakeHolder.image)
        h.fill(FakeHolder.stripA, (start + FakeHolder.frame)..<800, FakeHolder.base)
        let frames = h.find()
        XCTAssertEqual(frames.count, 1)
        XCTAssertFalse(frames[0].partial)
        XCTAssertEqual(Double(frames[0].rect.y), Double(start * 16), accuracy: 48)
        XCTAssertEqual(Double(frames[0].rect.height), 36 / 25.4 * 3200, accuracy: 96)
    }

    func testFramesWithoutVisibleGapAreSplitByPitch() {
        var h = FakeHolder()
        h.fill(FakeHolder.stripA, 300..<(300 + 2 * FakeHolder.frame + FakeHolder.gap), FakeHolder.image)
        let frames = h.find()
        XCTAssertEqual(frames.count, 2)
        for f in frames { XCTAssertEqual(Double(f.rect.height), 36 / 25.4 * 3200, accuracy: 96) }
    }

    func testPartialFrameKeptAndSliverDropped() {
        var h = FakeHolder()
        h.fill(FakeHolder.stripA, 300..<450, FakeHolder.image)   // 19 mm: kept as partial
        h.fill(FakeHolder.stripB, 300..<360, FakeHolder.image)   // 7.6 mm: dropped
        let frames = h.find()
        XCTAssertEqual(frames.count, 1)
        XCTAssertTrue(frames[0].partial)
        XCTAssertEqual(frames[0].strip, 0)
    }
}

final class SharpenTests: XCTestCase {
    func edge() -> FloatImage {
        var img = FloatImage(width: 64, height: 16, fill: 0.1)
        for y in 0..<16 { for x in 32..<64 { img[x, y] = 0.5 } }
        return img
    }

    func maxStep(_ img: FloatImage) -> Float {
        (1..<img.width).map { abs(img[$0, 8] - img[$0 - 1, 8]) }.max()!
    }

    func testBlurPreservesMeanAndSoftensEdge() {
        let sharp = edge()
        let blurred = Sharpen.gaussianBlur(sharp, sigma: 1.8)
        let m0 = sharp.pixels.reduce(0, +), m1 = blurred.pixels.reduce(0, +)
        XCTAssertEqual(m0, m1, accuracy: m0 * 1e-3)
        XCTAssertLessThan(maxStep(blurred), maxStep(sharp) * 0.5)
    }

    func testDeconvolutionSteepensBlurredEdgeAndStaysPositive() {
        let blurred = Sharpen.gaussianBlur(edge(), sigma: 1.8)
        let restored = Sharpen.richardsonLucy(blurred, sigma: 1.8, iterations: 10)
        XCTAssertGreaterThan(maxStep(restored), maxStep(blurred) * 1.3)
        XCTAssertGreaterThanOrEqual(restored.pixels.min()!, 0)
    }

    func testFlatImageIsUnchanged() {
        let flat = FloatImage(width: 32, height: 32, fill: 0.25)
        let out = Sharpen.richardsonLucy(flat, sigma: 1.6, iterations: 10)
        for v in out.pixels { XCTAssertEqual(v, 0.25, accuracy: 1e-4) }
    }

    func testLevels() {
        XCTAssertNil(SharpenLevel.off.parameters(ppi: 3200))
        let m = SharpenLevel.medium.parameters(ppi: 3200)!
        XCTAssertEqual(m.sigma, 1.6, accuracy: 1e-6)
        XCTAssertEqual(m.iterations, 10)
        XCTAssertEqual(SharpenLevel.medium.parameters(ppi: 1600)!.sigma, 0.8, accuracy: 1e-6)
    }
}

final class InvertTests: XCTestCase {
    func testDensityIsZeroAtBaseAndOneAtTenthOfBase() {
        let t = FloatImage(width: 2, height: 1, pixels: [0.2, 0.02])
        let d = Invert.density(t, baseT: 0.2)
        XCTAssertEqual(d.pixels[0], 0, accuracy: 1e-5)
        XCTAssertEqual(d.pixels[1], 1, accuracy: 1e-5)
    }

    func testDenserNegativeIsBrighterAndNothingRealIsClipped() {
        // A smooth ramp of densities 0.1…1.1.
        let w = 400, h = 300
        var d = FloatImage(width: w, height: h, fill: 0)
        for y in 0..<h { for x in 0..<w { d[x, y] = 0.1 + Float(x) / Float(w - 1) } }
        let (black, white) = Invert.points(d)
        XCTAssertLessThan(black, 0.1)
        XCTAssertGreaterThan(white, 1.1)
        XCTAssertEqual(black, 0.1, accuracy: 0.05)
        XCTAssertEqual(white, 1.1, accuracy: 0.05)
        let p = Invert.positive(d, black: black, white: white)
        XCTAssertLessThan(p.pixels[0], p.pixels[w - 1])
        XCTAssertLessThanOrEqual(p.clippedLowPct, 0.01)
        XCTAssertLessThanOrEqual(p.clippedHighPct, 0.01)
    }

    func testNormalToneIsBlackAtBaseContrastyAndNeverHardClipsShadows() {
        // Densities from 0.1 below base (grain scatter) up to 1.2.
        let w = 1301
        var d = FloatImage(width: w, height: 1, fill: 0)
        for x in 0..<w { d[x, 0] = -0.1 + Float(x) / 1000 }
        let (black, white) = Invert.points(d, tone: .normal)
        XCTAssertEqual(black, 0)
        let normal = Invert.positive(d, black: black, white: white, tone: .normal)
        let flat = Invert.positive(d, black: black, white: white, tone: .flat)
        // Monotonic, and bare base (x = 100) is close to black.
        XCTAssertEqual(normal.pixels, normal.pixels.sorted())
        XCTAssertLessThan(normal.pixels[100], 1000)
        // Below base nothing sticks to zero abruptly: distinct values survive.
        XCTAssertGreaterThan(Set(normal.pixels[0..<100]).count, 5)
        XCTAssertEqual(normal.clippedLowPct, 0)
        // Midtones are steeper than in the flat rendering.
        let mid = w / 2
        let slopeNormal = Int(normal.pixels[mid + 50]) - Int(normal.pixels[mid - 50])
        let slopeFlat = Int(flat.pixels[mid + 50]) - Int(flat.pixels[mid - 50])
        XCTAssertGreaterThan(Double(slopeNormal), Double(slopeFlat) * 1.3)
    }

    func testOpenLightThroughSprocketHolesDoesNotSetTheBlackPoint() {
        let w = 400, h = 300
        var d = FloatImage(width: w, height: h, fill: 0)
        for y in 0..<h { for x in 0..<w { d[x, y] = 0.1 + Float(x) / Float(w - 1) } }
        for y in 0..<6 { for x in 0..<w { d[x, y] = -0.7 } }   // a row of holes: 2 % of the frame
        let (black, white) = Invert.points(d)
        XCTAssertEqual(black, 0.1, accuracy: 0.05)
        let p = Invert.positive(d, black: black, white: white)
        XCTAssertLessThanOrEqual(p.clippedLowPct, 0.01)
    }

    func testDustSpeckDoesNotSetTheWhitePoint() {
        let w = 400, h = 300
        var d = FloatImage(width: w, height: h, fill: 0)
        for y in 0..<h { for x in 0..<w { d[x, y] = 0.1 + Float(x) / Float(w - 1) } }
        for y in 100..<103 { for x in 100..<103 { d[x, y] = 4.0 } }   // 9 px of opaque dust
        XCTAssertLessThan(Invert.points(d).white, 1.3)
    }
}

final class MetadataTests: XCTestCase {
    func testDateForms() {
        XCTAssertEqual(FrameMetadata.normalizeDate("2026:12:07 17:00:00"), "2026:12:07 17:00:00")
        XCTAssertEqual(FrameMetadata.normalizeDate("2026-12-07 17:05"), "2026:12:07 17:05:00")
        XCTAssertEqual(FrameMetadata.normalizeDate("2025-03-29"), "2025:03:29 00:00:00")
        XCTAssertNil(FrameMetadata.normalizeDate("2026:13:07 17:00:00"))
        XCTAssertNil(FrameMetadata.normalizeDate("yesterday"))
    }

    func testExposureForms() {
        XCTAssertEqual(FrameMetadata.parseExposure("1/125")!, 0.008, accuracy: 1e-9)
        XCTAssertEqual(FrameMetadata.parseExposure("0.008")!, 0.008, accuracy: 1e-9)
        XCTAssertNil(FrameMetadata.parseExposure("fast"))
        XCTAssertNil(FrameMetadata.parseExposure("1/0"))
    }

    func testNewFieldsWinAndOldOnesAreKept() {
        let old = FrameMetadata(iso: 400, model: "Seagull 4A", focalLength: 75)
        let merged = FrameMetadata(iso: 320).merged(over: old)
        XCTAssertEqual(merged, FrameMetadata(iso: 320, model: "Seagull 4A", focalLength: 75))
        XCTAssertTrue(FrameMetadata().isEmpty)
    }

    func testMetadataLandsInTheTIFF() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".tif")
        defer { try? FileManager.default.removeItem(at: url) }
        let meta = FrameMetadata(dateTimeOriginal: "2025:03:29 13:29:00", iso: 100, make: "Shanghai",
                                 model: "Seagull 4A", lens: "28-105mm", focalLength: 75, fNumber: 5.6,
                                 exposureTime: 0.008)
        try TIFFIO.writeGray16([0, 65535, 100, 200], width: 2, height: 2, ppi: 3200, metadata: meta, to: url)
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as! [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as! [CFString: Any]
        XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal] as? String, "2025:03:29 13:29:00")
        XCTAssertEqual(exif[kCGImagePropertyExifISOSpeedRatings] as? [Int], [100])
        XCTAssertEqual(exif[kCGImagePropertyExifFocalLength] as! Double, 75, accuracy: 0.01)
        XCTAssertEqual(exif[kCGImagePropertyExifFNumber] as! Double, 5.6, accuracy: 0.01)
        XCTAssertEqual(exif[kCGImagePropertyExifExposureTime] as! Double, 0.008, accuracy: 1e-4)
        XCTAssertEqual(exif[kCGImagePropertyExifLensModel] as? String, "28-105mm")
        XCTAssertEqual(tiff[kCGImagePropertyTIFFMake] as? String, "Shanghai")
        XCTAssertEqual(tiff[kCGImagePropertyTIFFModel] as? String, "Seagull 4A")
        XCTAssertEqual(try TIFFIO.readGray16(url).pixels, [0, 65535, 100, 200])
    }
}

final class CameraProfileTests: XCTestCase {
    func testProfilesSurviveSaveAndLoadAndMissingFileIsEmpty() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("negscan-" + UUID().uuidString).appendingPathComponent("cameras.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertEqual(try CameraProfiles.load(from: url), [:])
        let profiles = ["dynax7": FrameMetadata(model: "Minolta Dynax 7", focalLength: 50),
                        "seagull": FrameMetadata(make: "Shanghai", model: "Seagull 4A", focalLength: 75)]
        try CameraProfiles.save(profiles, to: url)
        XCTAssertEqual(try CameraProfiles.load(from: url), profiles)
        // What the command line gives overrides the profile.
        let used = FrameMetadata(iso: 320, focalLength: 28).merged(over: profiles["dynax7"])
        XCTAssertEqual(used, FrameMetadata(iso: 320, model: "Minolta Dynax 7", focalLength: 28))
    }
}

final class ManifestTests: XCTestCase {
    func testNumberingCountsJPEGFramesToo() {
        XCTAssertEqual(Numbering.nextNumber(existingFiles: ["r_01.tif", "r_02.jpg", "thumbs"], roll: "r"), 3)
        XCTAssertEqual(Numbering.fileName(roll: "r", number: 4, ext: "jpg"), "r_04.jpg")
    }

    func testNextNumberContinuesTheRoll() {
        let files = ["roll_01.tif", "roll_07.tif", "roll_x.tif", "other_30.tif", "roll_03.jpg", "thumbs"]
        XCTAssertEqual(Numbering.nextNumber(existingFiles: files, roll: "roll"), 8)
        XCTAssertEqual(Numbering.nextNumber(existingFiles: [], roll: "roll"), 1)
        XCTAssertEqual(Numbering.fileName(roll: "roll", number: 8), "roll_08.tif")
    }

    func testFirstNumberPrecedence() {
        let old = HolderManifest(raw: "holder-01.tiff", film: "bw135", ppi: 3200, sharpen: "medium",
                                 firstNumber: 5, frames: [])
        let files = ["roll_05.tif", "roll_11.tif"]
        XCTAssertEqual(Numbering.firstNumber(start: 17, previous: old, existingFiles: files, roll: "roll"), 17)
        XCTAssertEqual(Numbering.firstNumber(start: nil, previous: old, existingFiles: files, roll: "roll"), 5)
        XCTAssertEqual(Numbering.firstNumber(start: nil, previous: nil, existingFiles: files, roll: "roll"), 12)
    }
}

/// Runs the whole conversion on the real scan saved during the driver check, when it is present.
final class RealScanTests: XCTestCase {
    static let rawURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("spike/out/full3200.tiff")

    func testSavedHolderScanGivesSevenCleanFrames() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: Self.rawURL.path), "saved scan not present")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("negscan-" + UUID().uuidString)
        let rawCopy = dir.appendingPathComponent("raw/holder-01.tiff")
        try FileManager.default.createDirectory(at: rawCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: rawCopy, withDestinationURL: Self.rawURL)
        defer { try? FileManager.default.removeItem(at: dir) }

        var opts = ConvertOptions(rawURL: rawCopy, rollDir: dir, roll: "roll")
        let first = try Pipeline.convert(opts)
        XCTAssertEqual(first.frames.count, 7)
        XCTAssertEqual(first.frames.map(\.number), Array(1...7))
        for f in first.frames {
            XCTAssertEqual(Double(f.rect.height), 36 / 25.4 * 3200, accuracy: 200, "frame \(f.number) length")
            XCTAssertLessThanOrEqual(f.clippedLowPct, 0.01, "frame \(f.number) shadows")
            XCTAssertLessThanOrEqual(f.clippedHighPct, 0.01, "frame \(f.number) highlights")
            XCTAssertGreaterThan(f.white - f.black, 0.4, "frame \(f.number) density range")
            XCTAssertLessThan(f.white - f.black, 2.5, "frame \(f.number) density range")
        }
        let out = try TIFFIO.readGray16(dir.appendingPathComponent("roll_01.tif"))
        XCTAssertGreaterThan(out.width, out.height)
        XCTAssertEqual(out.ppi, 3200, accuracy: 0.5)
        XCTAssertGreaterThan(Set(out.pixels).count, 20000)

        // Converting the same raw again reuses the numbers instead of adding duplicates.
        opts.sharpen = .off
        let second = try Pipeline.convert(opts)
        XCTAssertEqual(second.frames.map(\.number), Array(1...7))
        let tifs = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tif") }
        XCTAssertEqual(tifs.count, 7)

        // --frames: only the chosen frames are rewritten, the rest keep their files and records.
        opts.frames = [2, 5]
        opts.format = .jpeg
        let third = try Pipeline.convert(opts)
        XCTAssertEqual(third.frames.map(\.number), Array(1...7))
        XCTAssertEqual(third.frames.map(\.file).filter { $0.hasSuffix(".jpg") }, ["roll_02.jpg", "roll_05.jpg"])
        XCTAssertEqual(third.frames[0], second.frames[0])
        let jpgs = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".jpg") }
        XCTAssertEqual(jpgs.sorted(), ["roll_02.jpg", "roll_05.jpg"])
        let sheet = try String(contentsOf: dir.appendingPathComponent("contact-holder-01.html"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("thumbs/roll_01.jpg") && sheet.contains("roll_05.jpg"))

        opts.frames = [3, 9]
        XCTAssertThrowsError(try Pipeline.convert(opts)) {
            guard case PipelineError.noSuchFrames(let asked, _) = $0 else { return XCTFail("\($0)") }
            XCTAssertEqual(asked, [9])
        }
    }

    func testJPEGFrameIsEightBitAndKeepsShootingData() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("negscan-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        var m = FrameMetadata()
        m.model = "Rolleicord Vb"
        m.iso = 100
        let pixels = (0..<(64 * 64)).map { UInt16($0 * 16) }
        try TIFFIO.writeJPEG(from: pixels, width: 64, height: 64, ppi: 3200, metadata: m, to: url)
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(src) as String?, "public.jpeg")
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyDepth] as? Int, 8)
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 64)
        let tiff = try XCTUnwrap(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        XCTAssertEqual(tiff[kCGImagePropertyTIFFModel] as? String, "Rolleicord Vb")
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary] as? [CFString: Any])
        XCTAssertEqual((exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first, 100)
    }

    func testUnsupportedFilmIsRefused() {
        let opts = ConvertOptions(rawURL: Self.rawURL, rollDir: FileManager.default.temporaryDirectory,
                                  roll: "roll", film: "slide135")
        XCTAssertThrowsError(try Pipeline.convert(opts))
    }
}

final class ColorNegativeTests: XCTestCase {
    static let bases: [Float] = [0.57, 0.15, 0.08]
    /// The dye layers differ in contrast: the same exposure gives a different density in each channel.
    static let gammas: [Float] = [0.7, 0.75, 1.0]
    static let frames = [Rect(x: 20 * 16, y: 100 * 16, width: 260 * 16, height: 250 * 16),
                         Rect(x: 20 * 16, y: 370 * 16, width: 260 * 16, height: 250 * 16)]

    /// One strip at finder scale: orange base with two frames of a neutral grey ramp, exposure 0.05…1 across.
    static func planes() -> [FloatImage] {
        (0..<3).map { c in
            var img = FloatImage(width: 300, height: 700, fill: 0)
            for y in 60..<660 {
                for x in 20..<280 {
                    let inFrame = (100..<350).contains(y) || (370..<620).contains(y)
                    let exposure = 0.05 + 0.95 * Float(x - 20) / 259
                    img[x, y] = inFrame ? bases[c] * pow(10, -gammas[c] * exposure) : bases[c]
                }
            }
            return img
        }
    }

    func testBaseAndWhiteAreMeasuredPerChannel() {
        let planes = Self.planes()
        for c in 0..<3 {
            let base = ColorNegative.base(planes[c], frames: Self.frames, factor: 16, pxPerMM: FakeHolder.pxPerMM)
            XCTAssertEqual(try XCTUnwrap(base), Self.bases[c], accuracy: Self.bases[c] * 0.02)
            let white = ColorNegative.white(planes[c], frames: Self.frames.map { ($0, Self.bases[c]) }, factor: 16)
            XCTAssertEqual(white, Self.gammas[c], accuracy: 0.02)
        }
    }

    func testNeutralGreyOnOrangeFilmComesOutNeutral() {
        let planes = Self.planes()
        // A mid-grey patch: after dividing by the channel whites all three channels must agree.
        let scaled = (0..<3).map { c -> Float in
            let white = ColorNegative.white(planes[c], frames: Self.frames.map { ($0, Self.bases[c]) }, factor: 16)
            return log10(Self.bases[c] / planes[c][150, 200]) / white
        }
        XCTAssertEqual(scaled[0], scaled[1], accuracy: 0.01)
        XCTAssertEqual(scaled[1], scaled[2], accuracy: 0.01)
        XCTAssertEqual(scaled[1], 0.5, accuracy: 0.05)
    }

    /// A deep blue sky is the densest thing on the film, in the blue channel only. It must not
    /// decide the colour balance of everything else.
    func testBlueSkyDoesNotShiftTheBalance() {
        var planes = Self.planes()
        let sky: [Float] = [0.3, 0.6, 2.2]
        for c in 0..<3 {
            for y in 100..<180 { for x in 20..<280 { planes[c][x, y] = Self.bases[c] * pow(10, -sky[c]) } }
        }
        let whites = ColorNegative.whites(planes, frames: Self.frames.map { ($0, Self.bases) }, factor: 16)
        XCTAssertEqual(whites[0] / whites[1], Self.gammas[0] / Self.gammas[1], accuracy: 0.03)
        XCTAssertEqual(whites[2] / whites[1], Self.gammas[2] / Self.gammas[1], accuracy: 0.03)
    }

    func testNormalBrightnessIsNotSetByOneSaturatedChannel() {
        let grey = FloatImage(width: 4, height: 4, pixels: (0..<16).map { 0.1 + Float($0) * 0.03 })
        let blue = FloatImage(width: 4, height: 4, pixels: (0..<16).map { 0.1 + Float($0) * 0.09 })
        let normal = ColorNegative.points([grey, grey, blue], tone: .normal)
        XCTAssertEqual(normal.white, 0.85, accuracy: 0.05)   // mean of the peaks 0.55, 0.55 and 1.45
        XCTAssertGreaterThanOrEqual(ColorNegative.points([grey, grey, blue], tone: .flat).white, 1.45)
    }

    func testOnePairOfPointsServesAllChannels() {
        let a = FloatImage(width: 4, height: 4, pixels: (0..<16).map { 0.1 + Float($0) * 0.02 })
        let b = FloatImage(width: 4, height: 4, pixels: (0..<16).map { 0.3 + Float($0) * 0.04 })
        let flat = ColorNegative.points([a, b, a], tone: .flat)
        XCTAssertLessThanOrEqual(flat.black, 0.1)
        XCTAssertGreaterThanOrEqual(flat.white, 0.9)
        let normal = ColorNegative.points([a, b, a], tone: .normal)
        XCTAssertEqual(normal.black, 0)
    }

    func testRGBTIFFRoundTripKeepsChannelsApart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("negscan-\(UUID().uuidString).tif")
        defer { try? FileManager.default.removeItem(at: url) }
        let planes: [[UInt16]] = [(0..<12).map { UInt16($0 * 1000) }, (0..<12).map { UInt16(20000 + $0) },
                                  (0..<12).map { UInt16(65535 - $0 * 3) }]
        try TIFFIO.write16(planes, width: 4, height: 3, ppi: 3200, to: url)
        let back = try TIFFIO.readPlanes16(url)
        XCTAssertEqual(back.count, 3)
        XCTAssertEqual(back.map(\.pixels), planes)
        XCTAssertEqual(back[0].ppi, 3200, accuracy: 0.5)
        XCTAssertThrowsError(try TIFFIO.readGray16(url))
    }

    func testFilmMustMatchTheScan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("negscan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = dir.appendingPathComponent("holder-01.tiff")
        try TIFFIO.write16([[0, 0, 0, 0]], width: 2, height: 2, ppi: 3200, to: raw)
        XCTAssertThrowsError(try Pipeline.convert(ConvertOptions(rawURL: raw, rollDir: dir, roll: "r", film: "color135")))
    }
}

final class DustTests: XCTestCase {
    static let size = 400
    static let specks = [(60, 70), (130, 300), (210, 150), (300, 90), (340, 330), (90, 220), (250, 260), (180, 40)]

    /// A smooth picture with dust on it, and the infrared pass of the same area: even film with the
    /// same dust, displaced by (dx, dy) and embedded in a larger scan at `origin`.
    static func scene(dx: Int, dy: Int, origin: Int = 40) -> (planes: [FloatImage], clean: [FloatImage], infrared: Raw16, rect: Rect) {
        let n = size
        var clean = FloatImage(width: n, height: n, fill: 0)
        for y in 0..<n { for x in 0..<n { clean[x, y] = 0.2 + 0.3 * Float(x) / Float(n) + 0.1 * Float(y) / Float(n) } }
        var dusty = clean
        let full = n + 2 * origin
        var ir = [UInt16](repeating: 58000, count: full * full)
        for (sx, sy) in specks {
            for y in (sy - 2)...(sy + 2) {
                for x in (sx - 3)...(sx + 3) {
                    dusty[x, y] = 0.01
                    ir[(origin + y + dy) * full + origin + x + dx] = 9000
                }
            }
        }
        let scale: [Float] = [1, 0.5, 0.3]
        func channels(_ img: FloatImage) -> [FloatImage] {
            scale.map { k in FloatImage(width: n, height: n, pixels: img.pixels.map { $0 * k }) }
        }
        return (channels(dusty), channels(clean), Raw16(width: full, height: full, pixels: ir, ppi: 3200),
                Rect(x: origin, y: origin, width: n, height: n))
    }

    func testDustIsFoundThroughTheOffsetBetweenPassesAndFilledIn() throws {
        var s = Self.scene(dx: 6, dy: -4)
        let r = try Dust.clean(&s.planes, infrared: s.infrared, rect: s.rect).get()
        XCTAssertEqual(r.dx, 6, accuracy: 0.6)
        XCTAssertEqual(r.dy, -4, accuracy: 0.6)
        XCTAssertGreaterThan(r.fraction, 0.001)
        XCTAssertLessThan(r.fraction, 0.01)
        for c in 0..<3 {
            for (x, y) in Self.specks {
                XCTAssertEqual(s.planes[c][x, y], s.clean[c][x, y], accuracy: 0.02)
            }
            // Away from the dust nothing is touched.
            XCTAssertEqual(s.planes[c][200, 200], s.clean[c][200, 200])
        }
    }

    func testFrameWithNothingToAlignByIsLeftAlone() {
        var s = Self.scene(dx: 0, dy: 0)
        let before = s.planes
        let blank = Raw16(width: s.infrared.width, height: s.infrared.height,
                          pixels: [UInt16](repeating: 58000, count: s.infrared.pixels.count), ppi: 3200)
        XCTAssertEqual(Dust.clean(&s.planes, infrared: blank, rect: s.rect), .failure(.noMatch))
        XCTAssertEqual(s.planes[0].pixels, before[0].pixels)
    }

    /// Silver film is opaque to infrared: the whole picture shows up in the pass, not the dust.
    func testInfraredThatShowsThePictureIsRefused() {
        var s = Self.scene(dx: 0, dy: 0)
        var ir = s.infrared
        let full = ir.width
        for y in 0..<full { for x in 0..<full where (x / 40 + y / 40) % 2 == 0 { ir.pixels[y * full + x] = 20000 } }
        for c in 0..<3 {
            for y in 0..<Self.size {
                for x in 0..<Self.size where ((x + s.rect.x) / 40 + (y + s.rect.y) / 40) % 2 == 0 { s.planes[c][x, y] *= 0.4 }
            }
        }
        let before = s.planes
        guard case .failure(.tooMuch(let f)) = Dust.clean(&s.planes, infrared: ir, rect: s.rect) else {
            return XCTFail("expected a refusal")
        }
        XCTAssertGreaterThan(f, 0.2)
        XCTAssertEqual(s.planes[0].pixels, before[0].pixels)
    }

    func testFillWorksInwardsFromCleanNeighbours() {
        var img = FloatImage(width: 9, height: 9, fill: 0.5)
        var mask = [Bool](repeating: false, count: 81)
        for y in 2...6 { for x in 2...6 { img[x, y] = 0; mask[y * 9 + x] = true } }
        var planes = [img]
        Dust.fill(&planes, mask: mask)
        XCTAssertEqual(planes[0][4, 4], 0.5, accuracy: 1e-4)
    }

    func testInfraredNeedsColourFilm() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = dir.appendingPathComponent("holder-01.tiff"), ir = dir.appendingPathComponent("holder-01-ir.tiff")
        let pixels = [UInt16](repeating: 30000, count: 64 * 64)
        try TIFFIO.writeGray16(pixels, width: 64, height: 64, ppi: 3200, to: raw)
        try TIFFIO.writeGray16(pixels, width: 64, height: 64, ppi: 3200, to: ir)
        XCTAssertThrowsError(try Pipeline.convert(ConvertOptions(rawURL: raw, rollDir: dir, roll: "t", film: "bw135",
                                                                 infraredURL: ir))) {
            guard case PipelineError.infraredNeedsColour = $0 else { return XCTFail("\($0)") }
        }
    }
}
