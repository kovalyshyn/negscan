import Foundation

/// Pixel rectangle in the raw scan's native orientation.
public struct Rect: Codable, Equatable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    /// Grows the rectangle by `pad` on every side, clamped to an image of the given size.
    public func padded(_ pad: Int, within width: Int, _ height: Int) -> Rect {
        let x0 = max(0, x - pad), y0 = max(0, y - pad)
        let x1 = min(width, x + self.width + pad), y1 = min(height, y + self.height + pad)
        return Rect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }
}

/// A raw scan as the driver delivered it: 16-bit gray, gamma 2.2 encoded.
public struct Raw16 {
    public let width: Int
    public let height: Int
    public var pixels: [UInt16]
    public var ppi: Double

    public init(width: Int, height: Int, pixels: [UInt16], ppi: Double) {
        precondition(pixels.count == width * height)
        self.width = width
        self.height = height
        self.pixels = pixels
        self.ppi = ppi
    }
}

/// A single-channel float image. Holds linear transmittance or density, depending on the stage.
public struct FloatImage {
    public let width: Int
    public let height: Int
    public var pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) {
        precondition(pixels.count == width * height)
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, fill: Float) {
        self.init(width: width, height: height, pixels: [Float](repeating: fill, count: width * height))
    }

    public subscript(x: Int, y: Int) -> Float {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    public func cropped(_ r: Rect) -> FloatImage {
        var out = [Float](repeating: 0, count: r.width * r.height)
        for row in 0..<r.height {
            let src = (r.y + row) * width + r.x
            out.replaceSubrange(row * r.width..<(row + 1) * r.width, with: pixels[src..<src + r.width])
        }
        return FloatImage(width: r.width, height: r.height, pixels: out)
    }
}

public enum Tone {
    /// The driver tags its output "Generic Gray Gamma 2.2"; this undoes that encoding.
    public static let decodeLUT: [Float] = (0..<65536).map { Float(pow(Double($0) / 65535.0, 2.2)) }

    /// Linear transmittance (0…1) of a region of the raw scan.
    public static func linear(_ raw: Raw16, rect: Rect) -> FloatImage {
        var out = [Float](repeating: 0, count: rect.width * rect.height)
        let lut = decodeLUT
        raw.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                lut.withUnsafeBufferPointer { l in
                    for row in 0..<rect.height {
                        let s = (rect.y + row) * raw.width + rect.x
                        let d = row * rect.width
                        for col in 0..<rect.width { dst[d + col] = l[Int(src[s + col])] }
                    }
                }
            }
        }
        return FloatImage(width: rect.width, height: rect.height, pixels: out)
    }

    /// Whole scan in linear light, shrunk by block averaging. Used to find frames.
    public static func downsampledLinear(_ raw: Raw16, factor: Int) -> FloatImage {
        let w = raw.width / factor, h = raw.height / factor
        var out = [Float](repeating: 0, count: w * h)
        let lut = decodeLUT
        let norm = 1.0 / Float(factor * factor)
        raw.pixels.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                lut.withUnsafeBufferPointer { l in
                    DispatchQueue.concurrentPerform(iterations: h) { y in
                        for x in 0..<w {
                            var sum: Float = 0
                            for dy in 0..<factor {
                                let s = (y * factor + dy) * raw.width + x * factor
                                for dx in 0..<factor { sum += l[Int(src[s + dx])] }
                            }
                            dst[y * w + x] = sum * norm
                        }
                    }
                }
            }
        }
        return FloatImage(width: w, height: h, pixels: out)
    }
}

public enum Rotate {
    /// Rotates 90° counter-clockwise. A 135 frame lies with its long side along the scan
    /// direction; this turns it landscape, the same way up as SilverFast delivers it.
    public static func counterClockwise<T>(_ pixels: [T], width: Int, height: Int) -> (pixels: [T], width: Int, height: Int) {
        var out = [T]()
        out.reserveCapacity(pixels.count)
        // Output is `height` wide and `width` tall: out(xo, yo) = in(width - 1 - yo, xo).
        for yo in 0..<width {
            let xi = width - 1 - yo
            for xo in 0..<height { out.append(pixels[xo * width + xi]) }
        }
        return (out, height, width)
    }

    /// Rotates 180°. A 6×6 frame from a twin-lens camera lies upside down in the 120 holder.
    public static func half<T>(_ pixels: [T], width: Int, height: Int) -> (pixels: [T], width: Int, height: Int) {
        (Array(pixels.reversed()), width, height)
    }
}
