import Accelerate
import Foundation

public enum SharpenLevel: String, CaseIterable {
    case off, low, medium, high

    /// Blur width (pixels) and iteration count. Sigma is calibrated at 3200 ppi, where the V600's
    /// measured edge blur is about 1.8 px, and scales with scan resolution.
    public func parameters(ppi: Double) -> (sigma: Float, iterations: Int)? {
        let scale = Float(ppi / 3200.0)
        switch self {
        case .off: return nil
        case .low: return (1.2 * scale, 6)
        case .medium: return (1.6 * scale, 10)
        case .high: return (2.0 * scale, 14)
        }
    }
}

public enum Sharpen {
    public static func gaussianBlur(_ img: FloatImage, sigma: Float) -> FloatImage {
        let radius = max(1, Int((3 * sigma).rounded(.up)))
        var kernel = (-radius...radius).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        let sum = kernel.reduce(0, +)
        kernel = kernel.map { $0 / sum }
        let n = UInt32(kernel.count)
        var src = img.pixels
        var mid = [Float](repeating: 0, count: src.count)
        var out = [Float](repeating: 0, count: src.count)
        let rowBytes = img.width * MemoryLayout<Float>.stride
        let flags = vImage_Flags(kvImageEdgeExtend)
        src.withUnsafeMutableBytes { s in
            mid.withUnsafeMutableBytes { m in
                out.withUnsafeMutableBytes { o in
                    var sb = vImage_Buffer(data: s.baseAddress, height: vImagePixelCount(img.height),
                                           width: vImagePixelCount(img.width), rowBytes: rowBytes)
                    var mb = vImage_Buffer(data: m.baseAddress, height: vImagePixelCount(img.height),
                                           width: vImagePixelCount(img.width), rowBytes: rowBytes)
                    var ob = vImage_Buffer(data: o.baseAddress, height: vImagePixelCount(img.height),
                                           width: vImagePixelCount(img.width), rowBytes: rowBytes)
                    vImageConvolve_PlanarF(&sb, &mb, nil, 0, 0, kernel, 1, n, 0, flags)
                    vImageConvolve_PlanarF(&mb, &ob, nil, 0, 0, kernel, n, 1, 0, flags)
                }
            }
        }
        return FloatImage(width: img.width, height: img.height, pixels: out)
    }

    /// Richardson–Lucy deconvolution with a Gaussian blur model. Input must be linear light and
    /// non-negative. It recovers detail the scanner optics smeared and amplifies grain with it.
    public static func richardsonLucy(_ img: FloatImage, sigma: Float, iterations: Int) -> FloatImage {
        let floor: Float = 1e-7
        var estimate = img.pixels
        for _ in 0..<iterations {
            let blurred = gaussianBlur(FloatImage(width: img.width, height: img.height, pixels: estimate), sigma: sigma)
            let safe = vDSP.clip(blurred.pixels, to: floor...Float.greatestFiniteMagnitude)
            let ratio = vDSP.divide(img.pixels, safe)
            let correction = gaussianBlur(FloatImage(width: img.width, height: img.height, pixels: ratio), sigma: sigma)
            estimate = vDSP.multiply(estimate, correction.pixels)
        }
        return FloatImage(width: img.width, height: img.height, pixels: estimate)
    }

    public static func apply(_ level: SharpenLevel, to img: FloatImage, ppi: Double) -> FloatImage {
        guard let p = level.parameters(ppi: ppi) else { return img }
        return richardsonLucy(img, sigma: p.sigma, iterations: p.iterations)
    }
}
