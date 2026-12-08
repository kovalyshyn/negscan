import Accelerate
import Foundation

public struct Positive {
    public let pixels: [UInt16]
    public let width: Int
    public let height: Int
    /// Density (above film base) mapped to output black and white.
    public let black: Float
    public let white: Float
    /// Share of pixels that fell outside black…white, in percent.
    public let clippedLowPct: Double
    public let clippedHighPct: Double
}

/// How densities become output tones.
public enum ToneMode: String, CaseIterable {
    /// The frame's whole density range spread evenly: nothing lost, low contrast.
    case flat
    /// A finished-looking picture: black at film base, an S-curve for contrast, soft shoulders.
    case normal
}

public enum Invert {
    /// Midtone contrast gain of the `normal` curve.
    static let normalContrast: Float = 1.5
    /// Width of the soft toe around film base, as a share of the output range.
    static let toeWidth: Float = 0.03

    /// The `normal` curve for inputs 0…1, as a 16-bit lookup table.
    static let normalLUT: [UInt16] = (0..<65536).map { i in
        let y = Double(i) / 65535, a = Double(normalContrast)
        let up = pow(y, a), down = pow(1 - y, a)
        return UInt16((up / (up + down) * 65535).rounded())
    }

    /// Black and white points for a tone mode. `normal` anchors black to bare film base, so
    /// unexposed film is black on every frame of the roll.
    public static func points(_ density: FloatImage, tone: ToneMode) -> (black: Float, white: Float) {
        let p = points(density)
        return tone == .normal ? (0, max(p.white, 0.2)) : p
    }

    static let lowPercentile = 0.0001
    static let highPercentile = 0.9999
    static let marginFraction: Float = 0.02
    /// Anything this much brighter than bare film base is not film: open light through sprocket
    /// holes or past a strip end. It must not set the black point or count as clipped image.
    public static let notFilm: Float = -0.1

    /// Optical density above film base: 0 is bare base, larger is more exposed.
    public static func density(_ transmittance: FloatImage, baseT: Float) -> FloatImage {
        let safe = vDSP.clip(transmittance.pixels, to: 1e-6...Float.greatestFiniteMagnitude)
        var logT = [Float](repeating: 0, count: safe.count)
        vForce.log10(safe, result: &logT)
        // D = log10(base) - log10(T)
        let d = vDSP.add(log10(baseT), vDSP.multiply(-1, logT))
        return FloatImage(width: transmittance.width, height: transmittance.height, pixels: d)
    }

    /// Black and white points: the 0.01 % and 99.99 % densities of the frame,
    /// widened by 2 % of the range, so real image tones are never cut off.
    public static func points(_ density: FloatImage) -> (black: Float, white: Float) {
        let lo = max(notFilm, vDSP.minimum(density.pixels)), hi = vDSP.maximum(density.pixels)
        guard hi > lo else { return (lo, lo + 1e-3) }
        let bins = 16384
        var hist = [Int](repeating: 0, count: bins)
        let scale = Float(bins - 1) / (hi - lo)
        var counted = 0
        for v in density.pixels where v >= lo {
            hist[Int((v - lo) * scale)] += 1
            counted += 1
        }
        func value(at fraction: Double) -> Float {
            let target = Int(Double(counted) * fraction)
            var seen = 0
            for (i, n) in hist.enumerated() {
                seen += n
                if seen > target { return lo + Float(i) / scale }
            }
            return hi
        }
        let p0 = value(at: lowPercentile), p1 = value(at: highPercentile)
        let margin = max(1e-4, (p1 - p0) * marginFraction)
        return (p0 - margin, p1 + margin)
    }

    /// Positive image, linear in density: denser negative means brighter output.
    public static func positive(_ density: FloatImage, black: Float, white: Float,
                                tone: ToneMode = .flat) -> Positive {
        let scale = 1 / (white - black)
        var out = [UInt16](repeating: 0, count: density.pixels.count)
        var low = 0, high = 0
        if tone == .normal {
            // Grain makes bare base scatter around zero; a smooth toe keeps that from clipping.
            let e2 = toeWidth * toeWidth
            let lut = normalLUT
            for (i, d) in density.pixels.enumerated() {
                let v = (d - black) * scale
                let y = (v + (v * v + e2).squareRoot()) / 2
                if y > 1 { high += 1; out[i] = 65535 } else { out[i] = lut[Int(y * 65535 + 0.5)] }
            }
            return Positive(pixels: out, width: density.width, height: density.height, black: black, white: white,
                            clippedLowPct: 0, clippedHighPct: Double(high) / Double(out.count) * 100)
        }
        for (i, d) in density.pixels.enumerated() {
            let v = (d - black) * scale
            if v < 0 { if d >= notFilm { low += 1 }; out[i] = 0 }
            else if v > 1 { high += 1; out[i] = 65535 }
            else { out[i] = UInt16(v * 65535 + 0.5) }
        }
        let n = Double(out.count)
        return Positive(pixels: out, width: density.width, height: density.height, black: black, white: white,
                        clippedLowPct: Double(low) / n * 100, clippedHighPct: Double(high) / n * 100)
    }
}
