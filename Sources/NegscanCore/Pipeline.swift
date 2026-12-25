import Accelerate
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
    /// Frame numbers (as in the file names) to convert; nil converts the whole holder.
    /// Frames left out keep their files and their record from the previous run.
    public var frames: Set<Int>?
    /// Shooting data to embed; fields left nil are taken from the previous run of the same raw.
    public var metadata: FrameMetadata
    /// Infrared pass of the same holder; when given, dust and scratches are removed (colour film only).
    public var infraredURL: URL?
    public var log: (String) -> Void

    public init(rawURL: URL, rollDir: URL, roll: String, film: String? = nil, format: OutputFormat = .tiff,
                sharpen: SharpenLevel = .medium, tone: ToneMode = .flat,
                start: Int? = nil, frames: Set<Int>? = nil, metadata: FrameMetadata = FrameMetadata(), infraredURL: URL? = nil, log: @escaping (String) -> Void = { _ in }) {
        self.rawURL = rawURL
        self.rollDir = rollDir
        self.roll = roll
        self.film = film
        self.format = format
        self.sharpen = sharpen
        self.tone = tone
        self.start = start
        self.frames = frames
        self.metadata = metadata
        self.infraredURL = infraredURL
        self.log = log
    }
}

public enum PipelineError: Error, CustomStringConvertible {
    case unsupportedFilm(String)
    case wrongScan(film: String, color: Bool)
    case infraredNeedsColour
    case noSuchFrames(asked: [Int], present: [Int])

    public var description: String {
        switch self {
        case .unsupportedFilm(let f):
            return "невідомий тип плівки «\(f)»; є bw135, bw120, color135, color120"
        case .infraredNeedsColour:
            return "--ice працює лише з кольоровою плівкою: срібло ч/б плівки не пропускає інфрачервоне світло"
        case .noSuchFrames(let asked, let present):
            let list = { (n: [Int]) in n.map(String.init).joined(separator: ", ") }
            return "--frames: у цій рамці немає кадрів \(list(asked)); є \(present.isEmpty ? "жодного" : list(present))"
        case .wrongScan(let film, let color):
            return color ? "це кольоровий скан, а вказано --film \(film); потрібен color135 або color120"
                         : "це сірий скан, а вказано --film \(film); кольорову плівку треба сканувати з --film \(film)"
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
        let fm = FileManager.default
        o.log("читаю \(o.rawURL.lastPathComponent)…")
        var planes = try TIFFIO.readPlanes16(o.rawURL)
        let color = planes.count == 3
        let film = o.film ?? previous?.film ?? (color ? "color135" : "bw135")
        guard let format = FilmFormat.named(film) else { throw PipelineError.unsupportedFilm(film) }
        guard film.hasPrefix("color") == color else { throw PipelineError.wrongScan(film: film, color: color) }
        guard color || o.infraredURL == nil else { throw PipelineError.infraredNeedsColour }
        let infrared = try o.infraredURL.map { url -> Raw16 in
            o.log("читаю \(url.lastPathComponent)…")
            return try TIFFIO.readGray16(url)
        }
        let ppi = planes[0].ppi > 0 ? planes[0].ppi : 3200
        for i in planes.indices { planes[i].ppi = ppi }
        let (rawWidth, rawHeight) = (planes[0].width, planes[0].height)

        // Look for frames at roughly 200 ppi: plenty for geometry, quick to analyse.
        let factor = max(1, Int((ppi / 200).rounded()))
        let smalls = planes.map { Tone.downsampledLinear($0, factor: factor) }
        // Green carries the most picture contrast on colour film.
        let found = FrameFinder.find(in: smalls[color ? 1 : 0], factor: factor, ppi: ppi, format: format)

        try fm.createDirectory(at: o.rollDir, withIntermediateDirectories: true)
        let existing = (try? fm.contentsOfDirectory(atPath: o.rollDir.path)) ?? []
        let first = Numbering.firstNumber(start: o.start, previous: previous, existingFiles: existing, roll: o.roll)
        var manifest = HolderManifest(raw: o.rawURL.lastPathComponent, film: film, ppi: ppi,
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
        if let wanted = o.frames {
            let present = Array(first..<first + found.count)
            let missing = wanted.subtracting(present).sorted()
            guard missing.isEmpty else { throw PipelineError.noSuchFrames(asked: missing, present: present) }
        }

        let thumbDir = o.rollDir.appendingPathComponent("thumbs")
        try fm.createDirectory(at: thumbDir, withIntermediateDirectories: true)
        var thumbs: [String: String] = [:]

        // Colour: film base per strip and channel, and one density scale per channel for the whole holder.
        var bases: [Int: [Float]] = [:]
        var whites: [Float] = [1]
        if color {
            let pxPerMM = ppi / 25.4 / Double(factor)
            for strip in Set(found.map(\.strip)) {
                let rects = found.filter { $0.strip == strip }.map(\.rect)
                bases[strip] = smalls.map {
                    ColorNegative.base($0, frames: rects, factor: factor, pxPerMM: pxPerMM) ?? found[0].baseT
                }
            }
            whites = ColorNegative.whites(smalls, frames: found.map { ($0.rect, bases[$0.strip]!) }, factor: factor)
            for (strip, b) in bases.sorted(by: { $0.key < $1.key }) {
                o.log(String(format: "  смужка %d: основа плівки R %.3f  G %.3f  B %.3f", strip + 1, b[0], b[1], b[2]))
            }
            o.log(String(format: "  шкала щільності каналів: R %.2f  G %.2f  B %.2f", whites[0], whites[1], whites[2]))
        }

        for (i, frame) in found.enumerated() {
            let number = first + i
            if let wanted = o.frames, !wanted.contains(number) {
                // Left as the previous run made it, so the manifest and the contact sheet stay complete.
                if let old = previous?.frames.first(where: { $0.number == number }) {
                    manifest.frames.append(old)
                    thumbs[old.file] = "thumbs/" + (old.file as NSString).deletingPathExtension + ".jpg"
                }
                continue
            }
            let name = Numbering.fileName(roll: o.roll, number: number, ext: o.format.ext)
            let padded = frame.rect.padded(sharpenPad, within: rawWidth, rawHeight)
            let inner = Rect(x: frame.rect.x - padded.x, y: frame.rect.y - padded.y,
                             width: frame.rect.width, height: frame.rect.height)
            // Density above film base per channel; colour channels are brought to one scale.
            var linear = planes.map { Tone.linear($0, rect: padded) }
            var dust = ""
            if let infrared {
                // Before sharpening, which would smear every speck into its surroundings.
                switch Dust.clean(&linear, infrared: infrared, rect: padded) {
                case .success(let r):
                    dust = String(format: "  пил %.2f%%", r.fraction * 100)
                case .failure(.noMatch):
                    dust = "  пил не прибрано: ІЧ-прохід не вдалося сумістити з кадром"
                case .failure(.tooMuch(let f)):
                    dust = String(format: "  пил не прибрано: ІЧ-прохід позначив %.0f%% кадру, це не схоже на пил", f * 100)
                }
            }
            let densities: [FloatImage] = planes.indices.map { c in
                let t = Sharpen.apply(o.sharpen, to: linear[c], ppi: ppi).cropped(inner)
                var d = Invert.density(t, baseT: color ? bases[frame.strip]![c] : frame.baseT)
                if color { d.pixels = vDSP.multiply(1 / whites[c], d.pixels) }
                return d
            }
            let (black, white) = color ? ColorNegative.points(densities, tone: o.tone)
                                       : Invert.points(densities[0], tone: o.tone)
            let positives = densities.map { Invert.positive($0, black: black, white: white, tone: o.tone) }
            let turn = format.turn(frameLengthMM: Double(frame.rect.height) / ppi * 25.4)
            var turned: [[UInt16]] = []
            var (width, height) = (0, 0)
            for p in positives {
                let r = turn == .half ? Rotate.half(p.pixels, width: p.width, height: p.height)
                                      : Rotate.counterClockwise(p.pixels, width: p.width, height: p.height)
                turned.append(r.pixels)
                (width, height) = (r.width, r.height)
            }
            let url = o.rollDir.appendingPathComponent(name)
            switch o.format {
            case .tiff:
                try TIFFIO.write16(turned, width: width, height: height, ppi: ppi, metadata: manifest.metadata, to: url)
            case .jpeg:
                try TIFFIO.writeJPEG(from: turned, width: width, height: height, ppi: ppi,
                                     metadata: manifest.metadata, to: url)
            }

            let thumbName = (name as NSString).deletingPathExtension + ".jpg"
            let thumbs8 = turned.map { thumbnail($0, width: width, height: height) }
            try TIFFIO.writeJPEG8(thumbs8.map(\.pixels), width: thumbs8[0].width, height: thumbs8[0].height,
                                  to: thumbDir.appendingPathComponent(thumbName))
            thumbs[name] = "thumbs/" + thumbName

            let low = positives.map(\.clippedLowPct).reduce(0, +) / Double(positives.count)
            let high = positives.map(\.clippedHighPct).reduce(0, +) / Double(positives.count)
            manifest.frames.append(FrameRecord(number: number, file: name, rect: frame.rect, partial: frame.partial,
                                               black: black, white: white, clippedLowPct: low, clippedHighPct: high))
            o.log(String(format: "  %@  %d×%d  обрізано %.3f%%%@", name, width, height, low + high,
                         frame.partial ? "  (неповний кадр)" : "") + dust)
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
