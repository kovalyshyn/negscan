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
        let planes = try readPlanes16(url)
        guard planes.count == 1 else {
            throw ImageIOError.unsupported("\(url.lastPathComponent) is a colour scan; expected 16-bit gray")
        }
        return planes[0]
    }

    /// Reads a 16-bit gray or RGB TIFF as one plane per channel, without any color conversion.
    public static func readPlanes16(_ url: URL) throws -> [Raw16] {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, opts) else {
            throw ImageIOError.cannotRead(url.path)
        }
        let channels = img.bitsPerPixel / 16
        guard img.bitsPerComponent == 16, img.bitsPerPixel % 16 == 0, channels == 1 || channels == 3 else {
            throw ImageIOError.unsupported(
                "\(url.lastPathComponent) is \(img.bitsPerComponent) bits/component, "
                + "\(img.bitsPerPixel) bits/pixel; expected 16-bit gray or 48-bit RGB")
        }
        guard let data = img.dataProvider?.data, let base = CFDataGetBytePtr(data) else {
            throw ImageIOError.cannotRead(url.path)
        }
        let w = img.width, h = img.height, stride = img.bytesPerRow
        // CoreGraphics reports 16-bit samples as big-endian unless it says otherwise.
        let little = img.byteOrderInfo == .order16Little
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let ppi = (props[kCGImagePropertyDPIWidth] as? Double) ?? 0
        return (0..<channels).map { c in
            var pixels = [UInt16](repeating: 0, count: w * h)
            pixels.withUnsafeMutableBufferPointer { dst in
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    let row = UnsafeRawPointer(base + y * stride)
                    for x in 0..<w {
                        let v = row.loadUnaligned(fromByteOffset: (x * channels + c) * 2, as: UInt16.self)
                        dst[y * w + x] = little ? UInt16(littleEndian: v) : UInt16(bigEndian: v)
                    }
                }
            }
            return Raw16(width: w, height: h, pixels: pixels, ppi: ppi)
        }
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

    /// One plane is gray (Gamma 2.2), three are RGB (sRGB), stored interleaved.
    private static func image(planes: Int, width: Int, height: Int, bits: Int, data: Data) -> CGImage? {
        let name = planes == 1 ? CGColorSpace.genericGrayGamma2_2 : CGColorSpace.sRGB
        var info = CGImageAlphaInfo.none.rawValue
        if bits == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: name) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * planes,
                       bytesPerRow: width * planes * bits / 8, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    static func interleave<T>(_ planes: [[T]]) -> [T] {
        guard planes.count > 1 else { return planes[0] }
        var out = [T]()
        out.reserveCapacity(planes[0].count * planes.count)
        for i in 0..<planes[0].count { for p in planes { out.append(p[i]) } }
        return out
    }

    private static func write(_ img: CGImage?, type: String, properties: [CFString: Any], to url: URL) throws {
        guard let img, let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
            throw ImageIOError.cannotWrite(url.path)
        }
        CGImageDestinationAddImage(dest, img, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw ImageIOError.cannotWrite(url.path) }
    }

    /// Writes an uncompressed 16-bit TIFF: one plane as gray (Gamma 2.2), three as RGB (sRGB).
    /// (LZW makes grainy 16-bit data larger, so no compression.)
    public static func write16(_ planes: [[UInt16]], width: Int, height: Int, ppi: Double,
                               metadata: FrameMetadata? = nil, to url: URL) throws {
        precondition(planes.allSatisfy { $0.count == width * height })
        let data = interleave(planes).withUnsafeBufferPointer { Data(buffer: $0) }
        try write(image(planes: planes.count, width: width, height: height, bits: 16, data: data),
                  type: "public.tiff", properties: properties(ppi: ppi, metadata: metadata), to: url)
    }

    public static func writeGray16(_ pixels: [UInt16], width: Int, height: Int, ppi: Double,
                                  metadata: FrameMetadata? = nil, to url: URL) throws {
        try write16([pixels], width: width, height: height, ppi: ppi, metadata: metadata, to: url)
    }

    /// Writes a finished frame as an 8-bit JPEG with the same shooting data a TIFF would carry.
    public static func writeJPEG(from planes: [[UInt16]], width: Int, height: Int, ppi: Double,
                                 metadata: FrameMetadata? = nil, to url: URL) throws {
        let bytes = planes.map { $0.map { UInt8((UInt32($0) * 255 + 32767) / 65535) } }
        var props = properties(ppi: ppi, metadata: metadata)
        props[kCGImageDestinationLossyCompressionQuality] = 0.92
        try writeJPEG8(bytes, width: width, height: height, properties: props, to: url)
    }

    public static func writeJPEG(from pixels: [UInt16], width: Int, height: Int, ppi: Double,
                                 metadata: FrameMetadata? = nil, to url: URL) throws {
        try writeJPEG(from: [pixels], width: width, height: height, ppi: ppi, metadata: metadata, to: url)
    }

    /// Writes an 8-bit JPEG; with no properties it is a contact-sheet thumbnail.
    public static func writeJPEG8(_ planes: [[UInt8]], width: Int, height: Int,
                                  properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85],
                                  to url: URL) throws {
        precondition(planes.allSatisfy { $0.count == width * height })
        try write(image(planes: planes.count, width: width, height: height, bits: 8, data: Data(interleave(planes))),
                  type: "public.jpeg", properties: properties, to: url)
    }

    public static func writeJPEG8(_ pixels: [UInt8], width: Int, height: Int,
                                  properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85],
                                  to url: URL) throws {
        try writeJPEG8([pixels], width: width, height: height, properties: properties, to: url)
    }
}
