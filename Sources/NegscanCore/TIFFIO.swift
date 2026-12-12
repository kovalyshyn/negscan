import CoreGraphics
import Foundation
import ImageIO

public enum ImageIOError: Error, CustomStringConvertible {
    case cannotRead(String)
    case unsupported(String)
    case cannotWrite(String)

    public var description: String {
        switch self {
        case .cannotRead(let p): return "cannot read image: \(p)"
        case .unsupported(let m): return "unsupported image: \(m)"
        case .cannotWrite(let p): return "cannot write image: \(p)"
        }
    }
}

public enum TIFFIO {
    /// Reads a 16-bit single-channel TIFF without any color conversion.
    public static func readGray16(_ url: URL) throws -> Raw16 {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, opts) else {
            throw ImageIOError.cannotRead(url.path)
        }
        guard img.bitsPerComponent == 16, img.bitsPerPixel == 16 else {
            throw ImageIOError.unsupported(
                "\(url.lastPathComponent) is \(img.bitsPerComponent) bits/component, "
                + "\(img.bitsPerPixel) bits/pixel; expected 16-bit gray")
        }
        guard let data = img.dataProvider?.data, let base = CFDataGetBytePtr(data) else {
            throw ImageIOError.cannotRead(url.path)
        }
        let w = img.width, h = img.height, stride = img.bytesPerRow
        // CoreGraphics reports 16-bit samples as big-endian unless it says otherwise.
        let little = img.byteOrderInfo == .order16Little
        var pixels = [UInt16](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBufferPointer { dst in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let row = UnsafeRawPointer(base + y * stride)
                for x in 0..<w {
                    let v = row.loadUnaligned(fromByteOffset: x * 2, as: UInt16.self)
                    dst[y * w + x] = little ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
                }
            }
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let ppi = (props[kCGImagePropertyDPIWidth] as? Double) ?? 0
        return Raw16(width: w, height: h, pixels: pixels, ppi: ppi)
    }

    /// Resolution and shooting data in the form ImageIO writes into a file.
    static func properties(ppi: Double, metadata: FrameMetadata?) -> [CFString: Any] {
        var tiff: [CFString: Any] = [kCGImagePropertyTIFFSoftware: "negscan"]
        var exif: [CFString: Any] = [:]
        if let m = metadata {
            if let v = m.make { tiff[kCGImagePropertyTIFFMake] = v }
            if let v = m.model { tiff[kCGImagePropertyTIFFModel] = v }
            if let v = m.dateTimeOriginal {
                exif[kCGImagePropertyExifDateTimeOriginal] = v
                tiff[kCGImagePropertyTIFFDateTime] = v
            }
            if let v = m.lens { exif[kCGImagePropertyExifLensModel] = v }
            if let v = m.iso { exif[kCGImagePropertyExifISOSpeedRatings] = [v] }
            if let v = m.focalLength { exif[kCGImagePropertyExifFocalLength] = v }
            if let v = m.fNumber { exif[kCGImagePropertyExifFNumber] = v }
            if let v = m.exposureTime { exif[kCGImagePropertyExifExposureTime] = v }
        }
        var props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: ppi,
            kCGImagePropertyDPIHeight: ppi,
            kCGImagePropertyTIFFDictionary: tiff,
        ]
        if !exif.isEmpty { props[kCGImagePropertyExifDictionary] = exif }
        return props
    }

    /// Writes an uncompressed 16-bit gray TIFF tagged Gray Gamma 2.2.
    /// (LZW makes grainy 16-bit data larger, so no compression.)
    public static func writeGray16(_ pixels: [UInt16], width: Int, height: Int, ppi: Double,
                                  metadata: FrameMetadata? = nil, to url: URL) throws {
        precondition(pixels.count == width * height)
        let data = pixels.withUnsafeBufferPointer { Data(buffer: $0) } as CFData
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        guard let provider = CGDataProvider(data: data),
              let space = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
              let img = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 16,
                                bytesPerRow: width * 2, space: space, bitmapInfo: info, provider: provider,
                                decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, 1, nil) else {
            throw ImageIOError.cannotWrite(url.path)
        }
        let props = properties(ppi: ppi, metadata: metadata)
        CGImageDestinationAddImage(dest, img, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageIOError.cannotWrite(url.path) }
    }

    /// Writes a finished frame as an 8-bit gray JPEG with the same shooting data a TIFF would carry.
    public static func writeJPEG(from pixels: [UInt16], width: Int, height: Int, ppi: Double,
                                 metadata: FrameMetadata? = nil, to url: URL) throws {
        let bytes = pixels.map { UInt8((UInt32($0) * 255 + 32767) / 65535) }
        var props = properties(ppi: ppi, metadata: metadata)
        props[kCGImageDestinationLossyCompressionQuality] = 0.92
        try writeJPEG8(bytes, width: width, height: height, properties: props, to: url)
    }

    /// Writes an 8-bit gray JPEG; with no properties it is a contact-sheet thumbnail.
    public static func writeJPEG8(_ pixels: [UInt8], width: Int, height: Int,
                                  properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85],
                                  to url: URL) throws {
        precondition(pixels.count == width * height)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let space = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
              let img = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                                bytesPerRow: width, space: space,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw ImageIOError.cannotWrite(url.path)
        }
        CGImageDestinationAddImage(dest, img, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageIOError.cannotWrite(url.path) }
    }
}
