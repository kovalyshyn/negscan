import Foundation

public enum OutputFormat: String {
    /// 16-bit TIFF: the master for further editing.
    case tiff
    /// 8-bit JPEG: a finished picture, a tenth of the size, little room left for editing.
    case jpeg

    var ext: String { self == .tiff ? "tif" : "jpg" }
}

public struct ConvertOptions {
    public var rawURL: URL
    /// Folder that receives the frames; its name is not used, `roll` names the files.
    public var rollDir: URL
    public var roll: String
    /// nil: the film of the previous conversion of this raw, or bw135.
    public var film: String?
    public var format: OutputFormat
    public var sharpen: SharpenLevel
    public var tone: ToneMode
    public var start: Int?
    /// Shooting data to embed; fields left nil are taken from the previous run of the same raw.
    public var metadata: FrameMetadata
    public var log: (String) -> Void

    public init(rawURL: URL, rollDir: URL, roll: String, film: String? = nil, format: OutputFormat = .tiff,
                sharpen: SharpenLevel = .medium, tone: ToneMode = .flat,
                start: Int? = nil, metadata: FrameMetadata = FrameMetadata(), log: @escaping (String) -> Void = { _ in }) {
        self.rawURL = rawURL
        self.rollDir = rollDir
        self.roll = roll
        self.film = film
        self.format = format
        self.sharpen = sharpen
        self.tone = tone
        self.start = start
        self.metadata = metadata
        self.log = log
    }
}

public enum PipelineError: Error, CustomStringConvertible {
    case unsupportedFilm(String)

    public var description: String {
        switch self {
        case .unsupportedFilm(let f):
            return "тип плівки «\(f)» ще не реалізовано; зараз працюють bw135 і bw120"
        }
    }
}

public enum Pipeline {
    /// Padding around a frame while sharpening, so the blur model has real neighbours at the edges.
    static let sharpenPad = 32
    static let thumbWidth = 900

    /// Turns a raw whole-holder scan into positive frames, a manifest and a contact sheet.
    @discardableResult
    public static func convert(_ o: ConvertOptions) throws -> HolderManifest {
        let previous = HolderManifest.load(forRaw: o.rawURL)
        let film = o.film ?? previous?.film ?? "bw135"
        guard let format = FilmFormat.named(film) else { throw PipelineError.unsupportedFilm(film) }
        let fm = FileManager.default
        o.log("читаю \(o.rawURL.lastPathComponent)…")
        var raw = try TIFFIO.readGray16(o.rawURL)
        if raw.ppi <= 0 { raw.ppi = 3200 }

        // Look for frames at roughly 200 ppi: plenty for geometry, quick to analyse.
        let factor = max(1, Int((raw.ppi / 200).rounded()))
        let small = Tone.downsampledLinear(raw, factor: factor)
        let found = FrameFinder.find(in: small, factor: factor, ppi: raw.ppi, format: format)

        try fm.createDirectory(at: o.rollDir, withIntermediateDirectories: true)
        let existing = (try? fm.contentsOfDirectory(atPath: o.rollDir.path)) ?? []
        let first = Numbering.firstNumber(start: o.start, previous: previous, existingFiles: existing, roll: o.roll)
        var manifest = HolderManifest(raw: o.rawURL.lastPathComponent, film: film, ppi: raw.ppi,
                                      sharpen: o.sharpen.rawValue, firstNumber: first, frames: [],
                                      tone: o.tone.rawValue)
        let metadata = o.metadata.merged(over: previous?.metadata)
        manifest.metadata = metadata.isEmpty ? nil : metadata
        guard !found.isEmpty else {
            o.log("кадрів не знайдено: рамка порожня або плівка не розпізнана. Сирий скан збережено.")
            try manifest.save(forRaw: o.rawURL)
            return manifest
        }
        o.log("знайдено кадрів: \(found.count)")

        let thumbDir = o.rollDir.appendingPathComponent("thumbs")
        try fm.createDirectory(at: thumbDir, withIntermediateDirectories: true)
        var thumbs: [String: String] = [:]

        for (i, frame) in found.enumerated() {
            let number = first + i
            let name = Numbering.fileName(roll: o.roll, number: number, ext: o.format.ext)
            let padded = frame.rect.padded(sharpenPad, within: raw.width, raw.height)
            var t = Tone.linear(raw, rect: padded)
            t = Sharpen.apply(o.sharpen, to: t, ppi: raw.ppi)
            t = t.cropped(Rect(x: frame.rect.x - padded.x, y: frame.rect.y - padded.y,
                               width: frame.rect.width, height: frame.rect.height))
            let density = Invert.density(t, baseT: frame.baseT)
            let (black, white) = Invert.points(density, tone: o.tone)
            let positive = Invert.positive(density, black: black, white: white, tone: o.tone)
            let turned: (pixels: [UInt16], width: Int, height: Int)
            switch format.turn(frameLengthMM: Double(frame.rect.height) / raw.ppi * 25.4) {
            case .counterClockwise:
                turned = Rotate.counterClockwise(positive.pixels, width: positive.width, height: positive.height)
            case .half:
                turned = Rotate.half(positive.pixels, width: positive.width, height: positive.height)
            }
            let url = o.rollDir.appendingPathComponent(name)
            switch o.format {
            case .tiff:
                try TIFFIO.writeGray16(turned.pixels, width: turned.width, height: turned.height, ppi: raw.ppi,
                                       metadata: manifest.metadata, to: url)
            case .jpeg:
                try TIFFIO.writeJPEG(from: turned.pixels, width: turned.width, height: turned.height, ppi: raw.ppi,
                                     metadata: manifest.metadata, to: url)
            }

            let thumbName = (name as NSString).deletingPathExtension + ".jpg"
            let thumb = thumbnail(turned.pixels, width: turned.width, height: turned.height)
            try TIFFIO.writeJPEG8(thumb.pixels, width: thumb.width, height: thumb.height,
                                  to: thumbDir.appendingPathComponent(thumbName))
            thumbs[name] = "thumbs/" + thumbName

            manifest.frames.append(FrameRecord(number: number, file: name, rect: frame.rect, partial: frame.partial,
                                               black: black, white: white,
                                               clippedLowPct: positive.clippedLowPct,
                                               clippedHighPct: positive.clippedHighPct))
            o.log(String(format: "  %@  %d×%d  обрізано %.3f%%%@", name, turned.width, turned.height,
                         positive.clippedLowPct + positive.clippedHighPct, frame.partial ? "  (неповний кадр)" : ""))
        }

        // Only meaningful when the earlier run wrote into this same roll.
        if let previous, previous.frames.first?.file.hasPrefix(o.roll + "_") ?? false {
            let now = Set(manifest.frames.map(\.file))
            let stale = previous.frames.map(\.file).filter { !now.contains($0) }
            if !stale.isEmpty {
                o.log("увага: від попередньої конвертації лишились файли, яких тепер немає: "
                      + stale.joined(separator: ", "))
            }
        }
        try manifest.save(forRaw: o.rawURL)
        let holder = o.rawURL.deletingPathExtension().lastPathComponent
        let sheet = ContactSheet.html(roll: o.roll, holder: holder, manifest: manifest, thumbs: thumbs)
        let sheetURL = o.rollDir.appendingPathComponent("contact-\(holder).html")
        try sheet.write(to: sheetURL, atomically: true, encoding: .utf8)
        o.log("контактний аркуш: \(sheetURL.path)")
        return manifest
    }

    /// Block-averaged 8-bit preview no wider than `thumbWidth`.
    static func thumbnail(_ pixels: [UInt16], width: Int, height: Int) -> (pixels: [UInt8], width: Int, height: Int) {
        let f = max(1, Int((Double(width) / Double(thumbWidth)).rounded(.up)))
        let w = width / f, h = height / f
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                var sum = 0
                for dy in 0..<f {
                    let row = (y * f + dy) * width + x * f
                    for dx in 0..<f { sum += Int(pixels[row + dx]) }
                }
                out[y * w + x] = UInt8((sum / (f * f)) >> 8)
            }
        }
        return (out, w, h)
    }
}
