import Accelerate
import Foundation

/// Dust and scratch removal from a second, infrared pass of the same holder.
///
/// Colour dyes are nearly transparent to infrared while dust, hairs and scratches are not, so the
/// infrared picture is a map of the defects. The two passes never line up exactly: the offset is a
/// few pixels and drifts along the holder, so it is measured for every frame.
public enum Dust {
    /// Largest offset between the passes that is searched for, in pixels.
    static let search = 16
    static let tile = 256
    /// Detail is compared after removing everything coarser than this.
    static let highPass = 15
    /// A tile takes part in the fit when its best match is at least this good (1 = identical).
    static let minMatch: Float = 0.08
    /// Clean film passes all the infrared (noise is 0.3 %); less than this is a defect.
    static let threshold: Float = 0.94
    /// The mask is widened to cover the soft rim of a speck and a pixel of misalignment.
    static let grow = 2
    static let backgroundStep = 8
    static let backgroundRadius = 6
    /// More "dust" than this means the infrared pass does not show dust at all (silver film, wrong file).
    static let maxFraction = 0.2

    public struct Result: Equatable {
        /// Share of the frame's pixels that were replaced.
        public let fraction: Double
        /// Offset of the infrared pass at the frame's centre (x, y), in pixels.
        public let dx: Double
        public let dy: Double
    }

    public enum Failure: Error, Equatable {
        /// Nothing in the frame to line the passes up by.
        case noMatch
        case tooMuch(Double)
    }

    /// Repairs the defects in `planes` (linear transmittance of the area `rect` of the visible scan).
    public static func clean(_ planes: inout [FloatImage], infrared: Raw16, rect: Rect) -> Swift.Result<Result, Failure> {
        guard let first = planes.first else { return .failure(.noMatch) }
        guard let fit = align(first, infrared: infrared, rect: rect) else { return .failure(.noMatch) }
        let aligned = resample(infrared, rect: rect, fit: fit)
        let mask = defects(aligned)
        let count = mask.reduce(0) { $0 + ($1 ? 1 : 0) }
        let fraction = Double(count) / Double(max(1, mask.count))
        guard fraction <= maxFraction else { return .failure(.tooMuch(fraction)) }
        fill(&planes, mask: mask)
        let (cx, cy) = (Double(rect.width) / 2, Double(rect.height) / 2)
        return .success(Result(fraction: fraction, dx: fit.dx0 + fit.dx1 * cx, dy: fit.dy0 + fit.dy1 * cy))
    }

    /// Offset of the infrared pass: a visible pixel (x, y) of the frame lies at
    /// (x + dx0 + dx1·x, y + dy0 + dy1·y) in the infrared one. The optics focus infrared a little
    /// differently and the carriage does not repeat exactly, hence the slopes.
    struct Fit: Equatable { var dx0, dx1, dy0, dy1: Double }

    static func align(_ visible: FloatImage, infrared: Raw16, rect: Rect) -> Fit? {
        let n = min(tile, visible.width, visible.height)
        guard n >= 64 else { return nil }
        func positions(_ length: Int) -> [Int] {
            let count = max(1, min(4, length / n))
            guard count > 1 else { return [(length - n) / 2] }
            return (0..<count).map { $0 * (length - n) / (count - 1) }
        }
        var found: [(x: Double, y: Double, dx: Double, dy: Double)] = []
        for ty in positions(visible.height) {
            for tx in positions(visible.width) {
                guard let s = shift(visible, infrared: infrared, rect: rect, x: tx, y: ty, size: n) else { continue }
                found.append((Double(tx + n / 2), Double(ty + n / 2), Double(s.dx), Double(s.dy)))
            }
        }
        guard !found.isEmpty else { return nil }
        func line(_ pts: [(Double, Double)]) -> (Double, Double) {
            let values = pts.map(\.1).sorted()
            let median = values[values.count / 2]
            // Throw out tiles that latched onto something else, then fit a line through the rest.
            let kept = pts.filter { abs($0.1 - median) <= 2 }
            let mx = kept.map(\.0).reduce(0, +) / Double(kept.count), my = kept.map(\.1).reduce(0, +) / Double(kept.count)
            let sxx = kept.reduce(0) { $0 + ($1.0 - mx) * ($1.0 - mx) }
            let sxy = kept.reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) }
            guard kept.count >= 3, sxx > 0 else { return (median, 0) }
            // The real slope is under 0.1 %; anything steeper is noise.
            let slope = max(-0.002, min(0.002, sxy / sxx))
            return (my - slope * mx, slope)
        }
        let (dx0, dx1) = line(found.map { ($0.x, $0.dx) })
        let (dy0, dy1) = line(found.map { ($0.y, $0.dy) })
        return Fit(dx0: dx0, dx1: dx1, dy0: dy0, dy1: dy1)
    }

    /// Best offset of one tile, or nil when nothing in it matches.
    static func shift(_ visible: FloatImage, infrared: Raw16, rect: Rect, x: Int, y: Int, size n: Int) -> (dx: Int, dy: Int)? {
        var a = [Float](repeating: 0, count: n * n)
        for row in 0..<n {
            let src = (y + row) * visible.width + x
            a.replaceSubrange(row * n..<(row + 1) * n, with: visible.pixels[src..<src + n])
        }
        a = detail(a, width: n, height: n)
        let m = n + 2 * search
        var b = [Float](repeating: 0, count: m * m)
        for row in 0..<m {
            let sy = min(infrared.height - 1, max(0, rect.y + y - search + row))
            for col in 0..<m {
                let sx = min(infrared.width - 1, max(0, rect.x + x - search + col))
                b[row * m + col] = Float(infrared.pixels[sy * infrared.width + sx]) / 65535
            }
        }
        b = detail(b, width: m, height: m)
        let energyA = vDSP.sumOfSquares(a)
        guard energyA > 0 else { return nil }
        var best: (score: Float, dx: Int, dy: Int) = (-1, 0, 0)
        a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in
                for dy in 0...(2 * search) {
                    for dx in 0...(2 * search) {
                        var dot: Float = 0, energyB: Float = 0
                        for row in 0..<n {
                            var d: Float = 0, e: Float = 0
                            let q = pb.baseAddress! + (dy + row) * m + dx
                            vDSP_dotpr(pa.baseAddress! + row * n, 1, q, 1, &d, vDSP_Length(n))
                            vDSP_svesq(q, 1, &e, vDSP_Length(n))
                            dot += d
                            energyB += e
                        }
                        let score = energyB > 0 ? dot / (energyA * energyB).squareRoot() : 0
                        if score > best.score { best = (score, dx - search, dy - search) }
                    }
                }
            }
        }
        // A best match on the rim of the search area is a slope, not a peak.
        guard best.score >= minMatch, abs(best.dx) < search, abs(best.dy) < search else { return nil }
        return (best.dx, best.dy)
    }

    /// The picture minus its local average: specks, hairs and edges stay, smooth tone goes.
    static func detail(_ p: [Float], width: Int, height: Int) -> [Float] {
        vDSP.subtract(p, boxBlur(p, width: width, height: height, radius: highPass))
    }

    /// The infrared pass brought onto the visible frame's pixel grid, 0…1.
    static func resample(_ infrared: Raw16, rect: Rect, fit: Fit) -> FloatImage {
        var out = FloatImage(width: rect.width, height: rect.height, fill: 1)
        let xs = (0..<rect.width).map { x in
            min(infrared.width - 1, max(0, rect.x + x + Int((fit.dx0 + fit.dx1 * Double(x)).rounded())))
        }
        infrared.pixels.withUnsafeBufferPointer { src in
            out.pixels.withUnsafeMutableBufferPointer { dst in
                for y in 0..<rect.height {
                    let sy = min(infrared.height - 1, max(0, rect.y + y + Int((fit.dy0 + fit.dy1 * Double(y)).rounded())))
                    let row = sy * infrared.width, o = y * rect.width
                    for x in 0..<rect.width { dst[o + x] = Float(src[row + xs[x]]) / 65535 }
                }
            }
        }
        return out
    }

    /// Pixels where the film passes clearly less infrared than the film around them.
    static func defects(_ ir: FloatImage) -> [Bool] {
        let step = backgroundStep
        let w = max(1, ir.width / step), h = max(1, ir.height / step)
        var small = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var sum: Float = 0
                for dy in 0..<step {
                    let row = (y * step + dy) * ir.width + x * step
                    for dx in 0..<step { sum += ir.pixels[row + dx] }
                }
                small[y * w + x] = sum / Float(step * step)
            }
        }
        // Clean-film level: a blur, then again with the dark spots taken out of it.
        var level = boxBlur(small, width: w, height: h, radius: backgroundRadius)
        let patched = zip(small, level).map { $0 < 0.9 * $1 ? $1 : $0 }
        level = boxBlur(patched, width: w, height: h, radius: backgroundRadius)

        var mask = [Bool](repeating: false, count: ir.width * ir.height)
        for y in 0..<ir.height {
            let by = min(h - 1, y / step) * w
            for x in 0..<ir.width where ir.pixels[y * ir.width + x] < threshold * level[by + min(w - 1, x / step)] {
                mask[y * ir.width + x] = true
            }
        }
        return grown(mask, width: ir.width, height: ir.height, by: grow)
    }

    static func grown(_ mask: [Bool], width: Int, height: Int, by r: Int) -> [Bool] {
        guard r > 0 else { return mask }
        var across = mask
        for y in 0..<height {
            for x in 0..<width where mask[y * width + x] {
                for k in max(0, x - r)...min(width - 1, x + r) { across[y * width + k] = true }
            }
        }
        var out = across
        for y in 0..<height {
            for x in 0..<width where across[y * width + x] {
                for k in max(0, y - r)...min(height - 1, y + r) { out[k * width + x] = true }
            }
        }
        return out
    }

    /// Replaces the masked pixels from their clean neighbours, working inwards one ring at a time.
    static func fill(_ planes: inout [FloatImage], mask: [Bool]) {
        guard let first = planes.first else { return }
        let (w, h) = (first.width, first.height)
        var unknown = mask
        var todo = mask.indices.filter { mask[$0] }
        while !todo.isEmpty {
            var ring: [(index: Int, values: [Float])] = []
            var rest: [Int] = []
            for i in todo {
                let (x, y) = (i % w, i / w)
                var sums = [Float](repeating: 0, count: planes.count)
                var weight: Float = 0
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let (nx, ny) = (x + dx, y + dy)
                        guard nx >= 0, ny >= 0, nx < w, ny < h, !unknown[ny * w + nx] else { continue }
                        let k: Float = dx == 0 || dy == 0 ? 1 : 0.7
                        for c in planes.indices { sums[c] += k * planes[c].pixels[ny * w + nx] }
                        weight += k
                    }
                }
                if weight > 0 { ring.append((i, sums.map { $0 / weight })) } else { rest.append(i) }
            }
            // Everything is masked: nothing to fill from.
            guard !ring.isEmpty else { return }
            for (i, values) in ring {
                for c in planes.indices { planes[c].pixels[i] = values[c] }
                unknown[i] = false
            }
            todo = rest
        }
    }

    /// Mean over a (2r+1)² window, edges repeated.
    static func boxBlur(_ p: [Float], width: Int, height: Int, radius r: Int) -> [Float] {
        func pass(_ src: [Float], count: Int, lines: Int, stride s: Int, lineStride: Int) -> [Float] {
            var dst = src
            let norm = 1 / Float(2 * r + 1)
            for line in 0..<lines {
                let base = line * lineStride
                var sum: Float = 0
                for k in -r...r { sum += src[base + min(count - 1, max(0, k)) * s] }
                for i in 0..<count {
                    dst[base + i * s] = sum * norm
                    sum += src[base + min(count - 1, i + r + 1) * s] - src[base + max(0, i - r) * s]
                }
            }
            return dst
        }
        let across = pass(p, count: width, lines: height, stride: 1, lineStride: width)
        return pass(across, count: height, lines: width, stride: width, lineStride: 1)
    }
}
