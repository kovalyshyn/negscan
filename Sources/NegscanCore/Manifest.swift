import Foundation

public struct FrameRecord: Codable, Equatable {
    public var number: Int
    public var file: String
    public var rect: Rect
    public var partial: Bool
    public var black: Float
    public var white: Float
    public var clippedLowPct: Double
    public var clippedHighPct: Double
}

/// Shooting data the photographer supplies; written into every frame as EXIF.
public struct FrameMetadata: Codable, Equatable {
    /// EXIF form: "YYYY:MM:DD HH:MM:SS".
    public var dateTimeOriginal: String?
    public var iso: Int?
    public var make: String?
    public var model: String?
    /// Lens name, e.g. a zoom whose focal length differs from frame to frame.
    public var lens: String?
    public var focalLength: Double?
    public var fNumber: Double?
    /// Seconds.
    public var exposureTime: Double?

    public init(dateTimeOriginal: String? = nil, iso: Int? = nil, make: String? = nil, model: String? = nil,
                lens: String? = nil, focalLength: Double? = nil, fNumber: Double? = nil, exposureTime: Double? = nil) {
        self.dateTimeOriginal = dateTimeOriginal
        self.iso = iso
        self.make = make
        self.model = model
        self.lens = lens
        self.focalLength = focalLength
        self.fNumber = fNumber
        self.exposureTime = exposureTime
    }

    public var isEmpty: Bool { self == FrameMetadata() }

    /// Fields given now win; anything not given is kept from the earlier run.
    public func merged(over old: FrameMetadata?) -> FrameMetadata {
        guard let old else { return self }
        return FrameMetadata(dateTimeOriginal: dateTimeOriginal ?? old.dateTimeOriginal, iso: iso ?? old.iso,
                             make: make ?? old.make, model: model ?? old.model, lens: lens ?? old.lens,
                             focalLength: focalLength ?? old.focalLength, fNumber: fNumber ?? old.fNumber,
                             exposureTime: exposureTime ?? old.exposureTime)
    }

    /// Accepts "2026:12:07 17:00:00", "2026-12-07 17:00" or just a date; returns the EXIF form.
    public static func normalizeDate(_ text: String) -> String? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let date = parts[0].split(whereSeparator: { $0 == ":" || $0 == "-" }).compactMap { Int($0) }
        var time = parts.count == 2 ? parts[1].split(separator: ":").compactMap { Int($0) } : [0, 0, 0]
        if time.count == 2 { time.append(0) }
        guard date.count == 3, time.count == 3, date[0] >= 1800, (1...12).contains(date[1]), (1...31).contains(date[2]),
              (0...23).contains(time[0]), (0...59).contains(time[1]), (0...59).contains(time[2]) else { return nil }
        return String(format: "%04d:%02d:%02d %02d:%02d:%02d", date[0], date[1], date[2], time[0], time[1], time[2])
    }

    /// Accepts seconds ("0.008") or a fraction ("1/125").
    public static func parseExposure(_ text: String) -> Double? {
        let parts = text.split(separator: "/")
        if parts.count == 2, let a = Double(parts[0]), let b = Double(parts[1]), b > 0, a > 0 { return a / b }
        if parts.count == 1, let v = Double(text), v > 0 { return v }
        return nil
    }
}

/// What one holder scan produced. Stored next to the raw file so a re-convert reuses its numbers.
public struct HolderManifest: Codable, Equatable {
    public var raw: String
    public var film: String
    public var ppi: Double
    public var sharpen: String
    public var firstNumber: Int
    public var frames: [FrameRecord]
    public var metadata: FrameMetadata?
    public var tone: String?

    public init(raw: String, film: String, ppi: Double, sharpen: String, firstNumber: Int,
                frames: [FrameRecord], metadata: FrameMetadata? = nil, tone: String? = nil) {
        self.raw = raw
        self.film = film
        self.ppi = ppi
        self.sharpen = sharpen
        self.firstNumber = firstNumber
        self.frames = frames
        self.metadata = metadata
        self.tone = tone
    }

    public static func url(forRaw raw: URL) -> URL {
        raw.deletingPathExtension().appendingPathExtension("json")
    }

    public static func load(forRaw raw: URL) -> HolderManifest? {
        guard let data = try? Data(contentsOf: url(forRaw: raw)) else { return nil }
        return try? JSONDecoder().decode(HolderManifest.self, from: data)
    }

    public func save(forRaw raw: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: HolderManifest.url(forRaw: raw))
    }
}

public enum Numbering {
    public static func fileName(roll: String, number: Int, ext: String = "tif") -> String {
        "\(roll)_" + String(format: "%02d", number) + "." + ext
    }

    /// One past the highest frame number already present for this roll; 1 for an empty folder.
    public static func nextNumber(existingFiles: [String], roll: String) -> Int {
        let prefix = roll + "_"
        let used = existingFiles.compactMap { name -> Int? in
            guard name.hasPrefix(prefix), name.hasSuffix(".tif") || name.hasSuffix(".jpg") else { return nil }
            return Int(name.dropFirst(prefix.count).dropLast(4))
        }
        return (used.max() ?? 0) + 1
    }

    /// An explicit start wins; otherwise a re-convert keeps its old numbers; otherwise continue the roll.
    public static func firstNumber(start: Int?, previous: HolderManifest?, existingFiles: [String], roll: String) -> Int {
        if let start { return start }
        if let previous { return previous.firstNumber }
        return nextNumber(existingFiles: existingFiles, roll: roll)
    }
}

/// Named camera presets (make, model, lens) kept in one JSON file, so a scan only needs `--camera NAME`.
public enum CameraProfiles {
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/negscan/cameras.json")
    }

    /// A missing file is an empty set of profiles.
    public static func load(from url: URL = defaultURL) throws -> [String: FrameMetadata] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: FrameMetadata].self, from: Data(contentsOf: url))
    }

    public static func save(_ profiles: [String: FrameMetadata], to url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(profiles).write(to: url, options: .atomic)
    }
}
