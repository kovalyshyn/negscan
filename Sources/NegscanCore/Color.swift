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

    /// One black and one white point for all three channels of a frame, so its colour balance stays.
    /// `scaled` are the channel densities divided by the holder-wide channel whites.
    static func points(_ scaled: [FloatImage], tone: ToneMode) -> (black: Float, white: Float) {
        let each = scaled.map { Invert.points($0) }
        let black = each.map(\.black).min() ?? 0, white = each.map(\.white).max() ?? 1
        return tone == .normal ? (0, max(white, minNormalWhite)) : (black, white)
    }
}
