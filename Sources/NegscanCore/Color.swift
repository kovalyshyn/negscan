import Accelerate
import Foundation

/// Colour negative: each channel is inverted like a black-and-white one, with its own film base
/// (that is what removes the orange mask) and its own density scale (the three dye layers differ
/// in contrast). Both are measured once for the whole holder, so every frame of a roll gets the
/// same colour balance and only brightness is fitted frame by frame.
public enum ColorNegative {
    /// Rows of bare film beyond the first and last frame that may be searched for base.
    static let baseMarginMM = 2.0
    static let basePercentile = 0.99
    static let whitePercentile = 0.999
    /// Thinner green density than this is too close to bare film to compare the channels by.
    static let minRatioDensity: Float = 0.1
    /// In `normal` tone a frame is never stretched by more than this (1 = the densest frame of the holder).
    static let minNormalWhite: Float = 0.25

    /// Transmittance of bare film in one channel for one strip: the brightest film there is,
    /// taken over the strip's frames and the gaps between them. `frames` are in full-resolution pixels.
    static func base(_ small: FloatImage, frames: [Rect], factor: Int, pxPerMM: Double) -> Float? {
        guard let first = frames.min(by: { $0.y < $1.y }), let last = frames.max(by: { $0.y < $1.y }) else { return nil }
        let margin = Int(baseMarginMM * pxPerMM)
        let x0 = max(0, first.x / factor), x1 = min(small.width, (first.x + first.width) / factor)
        let y0 = max(0, first.y / factor - margin), y1 = min(small.height, (last.y + last.height) / factor + margin)
        var values: [Float] = []
        for y in y0..<y1 {
            for x in x0..<x1 {
                let v = small[x, y]
                if v > FrameFinder.holderT, v < FrameFinder.openT { values.append(v) }
            }
        }
        guard !values.isEmpty else { return nil }
        values.sort()
        return values[min(values.count - 1, Int(Double(values.count) * basePercentile))]
    }

    /// The density that the densest real picture content reaches in one channel across all frames.
    /// Measured on the shrunken scan, where dust specks and grain are averaged away.
    static func white(_ small: FloatImage, frames: [(rect: Rect, base: Float)], factor: Int) -> Float {
        var values: [Float] = []
        for f in frames {
            let x0 = f.rect.x / factor + 1, x1 = min(small.width, (f.rect.x + f.rect.width) / factor) - 1
            let y0 = f.rect.y / factor + 1, y1 = min(small.height, (f.rect.y + f.rect.height) / factor) - 1
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0..<y1 {
                for x in x0..<x1 { values.append(log10(f.base / max(small[x, y], 1e-6))) }
            }
        }
        guard !values.isEmpty else { return 1 }
        values.sort()
        return max(0.05, values[min(values.count - 1, Int(Double(values.count) * whitePercentile))])
    }

    /// Density scale of each channel for the whole holder. Green sets the size (its densest picture
    /// content); red and blue follow from how their density relates to green in a typical pixel.
    /// The densest spot itself is no guide: it is usually sky, and sky is not neutral.
    static func whites(_ smalls: [FloatImage], frames: [(rect: Rect, bases: [Float])], factor: Int) -> [Float] {
        let green = white(smalls[1], frames: frames.map { ($0.rect, $0.bases[1]) }, factor: factor)
        var ratios: [[Float]] = [[], []]
        for f in frames {
            let x0 = f.rect.x / factor + 1, x1 = min(smalls[1].width, (f.rect.x + f.rect.width) / factor) - 1
            let y0 = f.rect.y / factor + 1, y1 = min(smalls[1].height, (f.rect.y + f.rect.height) / factor) - 1
            guard x1 > x0, y1 > y0 else { continue }
            for y in y0..<y1 {
                for x in x0..<x1 {
                    let g = log10(f.bases[1] / max(smalls[1][x, y], 1e-6))
                    guard g > minRatioDensity else { continue }
                    ratios[0].append(log10(f.bases[0] / max(smalls[0][x, y], 1e-6)) / g)
                    ratios[1].append(log10(f.bases[2] / max(smalls[2][x, y], 1e-6)) / g)
                }
            }
        }
        let median = ratios.map { r -> Float in r.isEmpty ? 1 : r.sorted()[r.count / 2] }
        return [max(0.05, green * median[0]), green, max(0.05, green * median[1])]
    }

    /// One black and one white point for all three channels of a frame, so its colour balance stays.
    /// `scaled` are the channel densities divided by the holder-wide channel whites.
    static func points(_ scaled: [FloatImage], tone: ToneMode) -> (black: Float, white: Float) {
        if tone == .normal {
            // Brightness is judged by the three channels together: a deep blue sky is very dense in one
            // channel only, and fitting that one in would leave the rest of the picture in the dark.
            var mean = scaled[0]
            for c in scaled.dropFirst() { mean.pixels = vDSP.add(mean.pixels, c.pixels) }
            mean.pixels = vDSP.multiply(1 / Float(scaled.count), mean.pixels)
            return (0, max(Invert.points(mean).white, minNormalWhite))
        }
        let each = scaled.map { Invert.points($0) }
        return (each.map(\.black).min() ?? 0, each.map(\.white).max() ?? 1)
    }
}
