import Foundation

public struct FilmFormat {
    public enum Turn { case counterClockwise, half }

    /// Frame size along the strip; nil when the camera decides it (120: 6×4.5, 6×6, 6×7…),
    /// in which case frames are whatever lies between two gaps.
    public let frameLengthMM: Double?
    /// Distance from one frame's start to the next.
    public let pitchMM: Double
    /// Shortest run of bare film that counts as a gap between frames.
    public let minGapMM: Double
    /// Shortest piece of image that is kept as a frame.
    public let minFrameMM: Double
    /// Cut the bare film edge off the sides; without perforation there is nothing else to go by.
    public let trimSidesToImage: Bool
    /// How to turn a frame so it comes out the right way up.
    public let turn: Turn
    /// A different turn for square frames (50–62 mm along the strip), if they need one.
    public let squareTurn: Turn?

    /// On 120 the film runs sideways through a 6×4.5 folder, so its frames lie like 135 ones,
    /// while a twin-lens 6×6 moves the film upwards and its frames lie upside down.
    public func turn(frameLengthMM: Double) -> Turn {
        if let squareTurn, (50...62).contains(frameLengthMM) { return squareTurn }
        return turn
    }

    public static let bw135 = FilmFormat(frameLengthMM: 36, pitchMM: 38, minGapMM: 0.4, minFrameMM: 12,
                                         trimSidesToImage: false, turn: .counterClockwise, squareTurn: nil)
    public static let bw120 = FilmFormat(frameLengthMM: nil, pitchMM: 0, minGapMM: 1.5, minFrameMM: 30,
                                         trimSidesToImage: true, turn: .counterClockwise, squareTurn: .half)

    public static func named(_ name: String) -> FilmFormat? {
        switch name {
        case "bw135", "color135": return .bw135
        case "bw120", "color120": return .bw120
        default: return nil
        }
    }
}

public struct FoundFrame: Equatable {
    /// Frame area in full-resolution raw coordinates.
    public let rect: Rect
    /// Index of the strip it lies in, counted across the holder.
    public let strip: Int
    /// Linear transmittance of bare film base in this strip.
    public let baseT: Float
    /// True when the frame is shorter than a full one (cut at a strip end).
    public let partial: Bool
}

/// Finds film strips and frames in a downsampled, linear-light scan of the whole holder.
///
/// In the raw scan the strips run along y. The holder is black (T ≈ 0), a window with no film
/// is open light (T ≈ 1), bare film base sits in between, and the image is darker than base.
public enum FrameFinder {
    static let holderT: Float = 0.003
    /// Clear-base 120 film passes 0.78 of the light, an empty window 0.98.
    static let openT: Float = 0.9
    static let minStripMM = 15.0
    /// A row counts as bare film only if even its darkest part is this close to base level.
    static let gapFloor: Float = 0.94
    static let maxSideTrimMM = 3.0
    /// The film edge reads a little under base (0.92–0.97 of it) all the way along. An underexposed frame
    /// comes just as close for most of its side, but not for all of it, so the darkest part decides.
    static let sideFloor: Float = 0.92
    /// A frame this much shorter than the longest one on the holder lost a thin end to the gap beside it.
    static let shortFrameShare = 0.55
    static let defaultGapMM = 3.0
    static let maxGapMM = 8.0
    static let lengthToleranceMM = 1.5
    /// Fogged film at the roll's start reads 0.88 of base: too dark for a gap, too even and thin for a picture.
    static let fogFloor: Float = 0.8
    static let fogSlackMM = 2.0
        static let sideTrimMM = 0.4
    static let endTrimMM = 0.15

    private enum Row { case holder, open, gap, image }

    public static func find(in small: FloatImage, factor: Int, ppi: Double, format: FilmFormat) -> [FoundFrame] {
        let pxPerMM = ppi / 25.4 / Double(factor)
        var frames: [FoundFrame] = []
        for (index, strip) in strips(in: small, pxPerMM: pxPerMM).enumerated() {
            frames += framesInStrip(small, x0: strip.lowerBound, x1: strip.upperBound, strip: index,
                                    pxPerMM: pxPerMM, factor: factor, format: format)
        }
        return frames
    }

    /// Column ranges that are mostly not holder: the film windows.
    static func strips(in img: FloatImage, pxPerMM: Double) -> [Range<Int>] {
        var lit = [Bool](repeating: false, count: img.width)
        for x in 0..<img.width {
            var n = 0
            for y in 0..<img.height where img[x, y] > holderT { n += 1 }
            lit[x] = n * 2 > img.height
        }
        return runs(of: lit).filter { Double($0.count) >= minStripMM * pxPerMM }
    }

    static func framesInStrip(_ img: FloatImage, x0: Int, x1: Int, strip: Int, pxPerMM: Double,
                              factor: Int, format: FilmFormat) -> [FoundFrame] {
        // Judge each row by the middle of the strip so the window edges do not interfere.
        let inset = max(1, Int(Double(x1 - x0) * 0.08))
        let a = x0 + inset, b = x1 - inset
        guard b - a >= 4 else { return [] }
        var lo = [Float](repeating: 0, count: img.height)
        var med = lo, hi = lo
        var scratch = [Float](repeating: 0, count: b - a)
        for y in 0..<img.height {
            for x in a..<b { scratch[x - a] = img[x, y] }
            scratch.sort()
            lo[y] = scratch[scratch.count / 10]
            med[y] = scratch[scratch.count / 2]
            hi[y] = scratch[scratch.count * 9 / 10]
        }
        let isFilm = (0..<img.height).map { med[$0] >= holderT && med[$0] <= openT }
        // Bare base is the brightest film there is; the darkest part of a gap row still sits at base.
        let filmLo = (0..<img.height).filter { isFilm[$0] }.map { lo[$0] }.sorted()
        guard !filmLo.isEmpty else { return [] }
        let base = filmLo[min(filmLo.count - 1, filmLo.count * 99 / 100)]

        var rows = [Row](repeating: .holder, count: img.height)
        for y in 0..<img.height {
            if med[y] < holderT { rows[y] = .holder }
            else if med[y] > openT { rows[y] = .open }
            // Real gaps measure 0.96–1.07 of base; the deep shadows of a thin night frame reach 0.92.
            else if lo[y] > gapFloor * base && hi[y] < 1.3 * base && hi[y] < 1.35 * lo[y] { rows[y] = .gap }
            else { rows[y] = .image }
        }
        // A "gap" thinner than a real one is image content that happens to be dark and even.
        let minGap = max(2, Int((format.minGapMM * pxPerMM).rounded()))
        // Only between two real pieces of image, though: at the end of the film any bare base is real,
        // and the film's cut edge leaves a row or two of "image" before the open window.
        let minImage = Int((1.0 * pxPerMM).rounded())
        let imageRuns = runs(of: rows.map { $0 == .image })
        func realImage(at y: Int) -> Bool {
            guard y >= 0, y < rows.count, let run = imageRuns.first(where: { $0.contains(y) }) else { return false }
            return run.count >= minImage
        }
        for r in runs(of: rows.map { $0 == .gap }) where r.count < minGap {
            guard realImage(at: r.lowerBound - 1), realImage(at: r.upperBound) else { continue }
            for y in r { rows[y] = .image }
        }

        var result: [FoundFrame] = []
        guard let frameMM = format.frameLengthMM else {
            // No fixed frame length: every long enough run of image between gaps is a frame.
            let segments = runs(of: rows.map { $0 == .image }).filter { Double($0.count) >= format.minFrameMM * pxPerMM }
            // One camera makes frames of one length. A frame that is longer than the others by a band
            // of nearly bare film at its end took in fogged film (the start or end of the roll).
            let typical = segments.map(\.count).sorted()[max(0, (segments.count - 1) / 2)]
            let slack = Int((fogSlackMM * pxPerMM).rounded())
            var kept: [Range<Int>] = []
            for var seg in segments {
                let excess = seg.count - typical
                if segments.count > 1, excess > slack {
                    // The cut end of the film puts a row or two of shadow before the fog.
                    func fog(_ ys: [Int]) -> Int {
                        guard let first = ys.prefix(slack).firstIndex(where: { lo[$0] > fogFloor * base }) else { return 0 }
                        return first + ys[first...].prefix { lo[$0] > fogFloor * base }.count
                    }
                    let head = fog(Array(seg)), tail = fog(seg.reversed())
                    if head >= excess - slack { seg = (seg.lowerBound + min(head, excess + slack))..<seg.upperBound }
                    else if tail >= excess - slack { seg = seg.lowerBound..<(seg.upperBound - min(tail, excess + slack)) }
                }
                kept.append(seg)
            }
            let film = runs(of: rows.map { $0 == .image || $0 == .gap })
            for seg in restoreThinEnds(kept, film: film, minGap: minGap, slack: slack, pxPerMM: pxPerMM) {
                result.append(frame(y0: Double(seg.lowerBound), y1: Double(seg.upperBound), x0: x0, x1: x1,
                                    strip: strip, base: base, partial: false, pxPerMM: pxPerMM, factor: factor,
                                    img: img, format: format))
            }
            // The film lies straight in the holder, so its edge sits at one place for every frame;
            // the middle answer overrules a frame whose own side was too thin or too dark to tell.
            if result.count >= 3 {
                let lefts = result.map(\.rect.x).sorted(), rights = result.map { $0.rect.x + $0.rect.width }.sorted()
                let left = lefts[lefts.count / 2], right = rights[(rights.count - 1) / 2]
                result = result.map {
                    FoundFrame(rect: Rect(x: left, y: $0.rect.y, width: right - left, height: $0.rect.height),
                               strip: $0.strip, baseT: $0.baseT, partial: $0.partial)
                }
            }
            return result
        }
        let frameLen = frameMM * pxPerMM
        let tol = lengthToleranceMM * pxPerMM
        let gapLen = (format.pitchMM - frameMM) * pxPerMM

        // Work through each uninterrupted piece of film (image and gap rows).
        for piece in runs(of: rows.map { $0 == .image || $0 == .gap }) {
            var segments = runs(of: rows[piece].map { $0 == .image }).map {
                ($0.lowerBound + piece.lowerBound)..<($0.upperBound + piece.lowerBound)
            }
            // A dark, even band across a frame looks like a gap; rejoin pieces that add up to one frame.
            var merged: [Range<Int>] = []
            var i = 0
            while i < segments.count {
                var j = i
                while j + 1 < segments.count,
                      Double(segments[j + 1].upperBound - segments[i].lowerBound) <= frameLen + tol {
                    j += 1
                }
                merged.append(segments[i].lowerBound..<segments[j].upperBound)
                i = j + 1
            }
            segments = merged

            for seg in segments {
                let len = Double(seg.count)
                if len > frameLen + tol {
                    // Frames with no visible gap between them: split by the nominal pitch.
                    let n = max(1, Int(((len + gapLen) / (frameLen + gapLen)).rounded()))
                    let each = (len - Double(n - 1) * gapLen) / Double(n)
                    for k in 0..<n {
                        let start = Double(seg.lowerBound) + Double(k) * (each + gapLen)
                        result.append(frame(y0: start, y1: start + each, x0: x0, x1: x1, strip: strip, base: base,
                                            partial: false, pxPerMM: pxPerMM, factor: factor, img: img,
                                            format: format))
                    }
                } else if len >= format.minFrameMM * pxPerMM {
                    result.append(frame(y0: Double(seg.lowerBound), y1: Double(seg.upperBound), x0: x0, x1: x1,
                                        strip: strip, base: base, partial: len < frameLen - tol,
                                        pxPerMM: pxPerMM, factor: factor, img: img, format: format))
                }
            }
        }
        // Shooting order on this holder runs along the scan direction.
        return result.sorted { $0.rect.y < $1.rect.y }
    }

    /// The thin end of an underexposed frame is as clear as bare film and gets counted into the gap.
    /// One camera makes frames of one length at a steady spacing, so a frame that came out short is
    /// stretched back to the full length, starting from the full frame next to it.
    static func restoreThinEnds(_ found: [Range<Int>], film: [Range<Int>], minGap: Int, slack: Int,
                                pxPerMM: Double) -> [Range<Int>] {
        guard found.count > 1, let full = found.map(\.count).max() else { return found }
        var segs = found
        var settled = segs.map { $0.count >= full - slack }
        func short(_ i: Int) -> Bool { !settled[i] && Double(segs[i].count) >= shortFrameShare * Double(full) }
        guard segs.indices.contains(where: short) else { return found }
        let gaps = zip(segs, segs.dropFirst()).map { $1.lowerBound - $0.upperBound }
        let gap = gaps.filter { Double($0) <= maxGapMM * pxPerMM }.min() ?? Int((defaultGapMM * pxPerMM).rounded())
        // A frame may grow over its own piece of film only, and not into its neighbours.
        func limits(_ i: Int) -> Range<Int> {
            let piece = film.first { $0.contains(segs[i].lowerBound) } ?? segs[i]
            let lower = i > 0 ? max(piece.lowerBound, segs[i - 1].upperBound + minGap) : piece.lowerBound
            let upper = i + 1 < segs.count ? min(piece.upperBound, segs[i + 1].lowerBound - minGap) : piece.upperBound
            return min(lower, segs[i].lowerBound)..<max(upper, segs[i].upperBound)
        }
        for i in segs.indices.dropFirst() where short(i) && settled[i - 1] {
            let room = limits(i)
            let start = max(room.lowerBound, min(segs[i].lowerBound, max(segs[i].upperBound - full, segs[i - 1].upperBound + gap)))
            segs[i] = start..<min(room.upperBound, max(segs[i].upperBound, start + full))
            settled[i] = true
        }
        for i in segs.indices.dropLast().reversed() where short(i) && settled[i + 1] {
            let room = limits(i)
            let end = min(room.upperBound, max(segs[i].upperBound, min(segs[i].lowerBound + full, segs[i + 1].lowerBound - gap)))
            segs[i] = max(room.lowerBound, min(segs[i].lowerBound, end - full))..<end
            settled[i] = true
        }
        return segs
    }

    private static func frame(y0: Double, y1: Double, x0: Int, x1: Int, strip: Int, base: Float, partial: Bool,
                              pxPerMM: Double, factor: Int, img: FloatImage, format: FilmFormat) -> FoundFrame {
        let side = sideTrimMM * pxPerMM, end = endTrimMM * pxPerMM
        let f = Double(factor)
        // Next to open light the window edge glows and the strip looks wider than the film is,
        // so the sides are measured again from this frame's own rows.
        let rows = max(0, Int(y0))..<min(img.height, max(Int(y0) + 1, Int(y1)))
        var column = [Float](repeating: 0, count: rows.count)
        var darkest = [Float](repeating: 0, count: x1 - x0)
        let medians = (x0..<x1).map { x -> Float in
            for (i, y) in rows.enumerated() { column[i] = img[x, y] }
            column.sort()
            darkest[x - x0] = column[column.count / 20]
            return column[column.count / 2]
        }
        let widest = runs(of: medians.map { $0 > holderT }).max { $0.count < $1.count } ?? 0..<(x1 - x0)
        var (left, right) = (widest.lowerBound, widest.upperBound)
        if format.trimSidesToImage {
            // The film edge beside the picture is bare base (or open light past it) all the way along.
            let limit = Int(maxSideTrimMM * pxPerMM)
            let (l, r) = (left, right)
            // The window edge shades the first columns; after them the bare edge is one unbroken band.
            var seen = false
            for i in 0..<limit where l + i < r - 2 {
                if darkest[l + i] > sideFloor * base { left = l + i + 1; seen = true } else if seen { break }
            }
            seen = false
            for i in 0..<limit where r - 1 - i > left + 2 {
                if darkest[r - 1 - i] > sideFloor * base { right = r - 1 - i; seen = true } else if seen { break }
            }
        }
        let (x0, x1) = (x0 + left, x0 + right)
        let fx0 = Int(((Double(x0) + side) * f).rounded()), fx1 = Int(((Double(x1) - side) * f).rounded())
        let fy0 = Int(((y0 + end) * f).rounded()), fy1 = Int(((y1 - end) * f).rounded())
        let fullW = img.width * factor, fullH = img.height * factor
        let cx0 = max(0, fx0), cy0 = max(0, fy0)
        let rect = Rect(x: cx0, y: cy0, width: min(fullW, fx1) - cx0, height: min(fullH, fy1) - cy0)
        return FoundFrame(rect: rect, strip: strip, baseT: base, partial: partial)
    }

    /// Index ranges of consecutive `true` values.
    static func runs<C: Collection>(of flags: C) -> [Range<Int>] where C.Element == Bool {
        var out: [Range<Int>] = []
        var start: Int? = nil
        var i = 0
        for flag in flags {
            if flag, start == nil { start = i }
            if !flag, let s = start { out.append(s..<i); start = nil }
            i += 1
        }
        if let s = start { out.append(s..<i) }
        return out
    }
}
