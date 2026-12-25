import Foundation
import NegscanCore

let usage = """
negscan — сканування і конвертація негативів на Epson V600

  negscan scan --roll НАЗВА [--out ПАПКА] [--res 3200] [--sharpen off|low|medium|high]
               [--tone flat|normal] [--format tiff|jpeg]
               [--start N] [--film bw135|bw120|color135|color120] [--ice] [--no-keep-raw] [--raw-only]
               [--area x,y,ш,в]
      Сканує всю рамку одним проходом і розкладає на кадри.
      Результат: ПАПКА/НАЗВА/НАЗВА_NN.tif, сирий скан у ПАПКА/НАЗВА/raw/.
      ПАПКА за замовчуванням — ~/Pictures/scan.
      --tone flat (типово): увесь діапазон негатива, низький контраст, під обробку.
      --tone normal: готовіша картинка — чорне на основі плівки, контрастна крива.
      --format jpeg: готові 8-бітні JPEG замість 16-бітних TIFF (у ~10 разів менші, запасу
      для обробки мало); якщо --tone не вказано, вмикає --tone normal.
      --film bw135 (типово) — вузька ч/б плівка; bw120 — ч/б середній формат (6×4,5, 6×6, 6×7).
      color135, color120 — кольоровий негатив (C-41, ECN-2): скан у кольорі 48 біт, маска плівки
      знімається сама, баланс кольору однаковий для всіх кадрів рамки.
      --ice (лише кольорова плівка): другий прохід з інфрачервоною лампою (ще ~7 хв), за яким
      з кадрів прибираються пил, волосини і подряпини. На ч/б плівці не працює: срібло
      не пропускає інфрачервоне світло.
      --no-keep-raw видаляє сирий скан (~565 МБ) після успішної конвертації;
      переробити ці кадри через convert потім буде неможливо.

  negscan convert СИРИЙ.tiff [--roll НАЗВА] [--out ПАПКА] [--film …] [--sharpen …] [--tone …]
                  [--format …] [--start N] [--frames 1,3] [--ice]
      Конвертує вже збережений сирий скан рамки ще раз, без сканера.
      --frames 1,3 (або 2-4) переробляє лише кадри з цими номерами (як у назвах файлів);
      решта кадрів рамки лишається як є.
      --ice прибирає пил, якщо поруч лежить інфрачервоний прохід (holder-NN-ir.tiff).

  negscan info
      Показує, що віддає драйвер сканера.

  negscan camera list | add НАЗВА --make … --model … [--lens …] [--focal …] | remove НАЗВА
      Профілі камер, щоб не вводити їх щоразу.

  Дані зйомки (для scan і convert) записуються в EXIF кожного кадру:
      --camera НАЗВА                профіль камери (make, model, focal)
      --date "2026:12:07 17:00:00"  --iso 320  --fnumber 5.6  --exposure 1/125
      --make, --model, --lens, --focal   перекривають профіль
  При повторній конвертації не вказані поля беруться з попереднього разу.
"""

func say(_ s: String) {
    FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!)
}

func die(_ s: String) -> Never {
    FileHandle.standardError.write(("помилка: " + s + "\n").data(using: .utf8)!)
    exit(1)
}

struct Arguments {
    var positional: [String] = []
    var values: [String: String] = [:]
    var flags: Set<String> = []

    static let valueOptions: Set<String> = ["--roll", "--out", "--res", "--sharpen", "--start", "--film", "--area",
                                            "--date", "--iso", "--make", "--model", "--focal", "--fnumber",
                                            "--exposure", "--camera", "--lens", "--tone", "--format", "--frames"]
    static let flagOptions: Set<String> = ["--raw-only", "--ice", "--no-keep-raw"]

    init(_ args: [String]) {
        var i = 0
        while i < args.count {
            let a = args[i]
            if Arguments.valueOptions.contains(a) {
                guard i + 1 < args.count else { die("для \(a) потрібне значення") }
                values[a] = args[i + 1]
                i += 1
            } else if Arguments.flagOptions.contains(a) {
                flags.insert(a)
            } else if a.hasPrefix("--") {
                die("невідомий параметр \(a)\n\n" + usage)
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    var sharpen: SharpenLevel {
        guard let s = values["--sharpen"] else { return .medium }
        guard let level = SharpenLevel(rawValue: s) else { die("--sharpen: off, low, medium або high") }
        return level
    }

    var format: OutputFormat {
        guard let s = values["--format"] else { return .tiff }
        guard let f = OutputFormat(rawValue: s == "jpg" ? "jpeg" : s == "tif" ? "tiff" : s) else {
            die("--format: tiff або jpeg")
        }
        return f
    }

    /// A JPEG has no room for heavy editing, so it gets the finished look unless told otherwise.
    var tone: ToneMode {
        guard let s = values["--tone"] else { return format == .jpeg ? .normal : .flat }
        guard let mode = ToneMode(rawValue: s) else { die("--tone: flat або normal") }
        return mode
    }

    var start: Int? {
        guard let s = values["--start"] else { return nil }
        guard let n = Int(s), n >= 0 else { die("--start має бути цілим числом") }
        return n
    }

    /// Frame numbers as in the file names: "1,3" or "2-4".
    var frames: Set<Int>? {
        guard let s = values["--frames"] else { return nil }
        var out = Set<Int>()
        for part in s.split(separator: ",") {
            let ends = part.split(separator: "-").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard (1...2).contains(ends.count), let a = ends[0], let b = ends[ends.count - 1], a >= 0, a <= b, b - a < 1000 else {
                die("--frames: номери кадрів через кому, наприклад 1,3 або 2-4")
            }
            out.formUnion(a...b)
        }
        guard !out.isEmpty else { die("--frames: номери кадрів через кому, наприклад 1,3 або 2-4") }
        return out
    }

    var film: String? { values["--film"] }

    /// Shooting data from the command line only.
    var explicitMetadata: FrameMetadata {
        var m = FrameMetadata(make: values["--make"], model: values["--model"], lens: values["--lens"])
        if let v = values["--date"] {
            guard let d = FrameMetadata.normalizeDate(v) else { die("--date: наприклад \"2026:12:07 17:00:00\"") }
            m.dateTimeOriginal = d
        }
        if let v = values["--iso"] {
            guard let n = Int(v), n > 0 else { die("--iso має бути додатним цілим числом") }
            m.iso = n
        }
        if let v = values["--focal"] {
            guard let n = Double(v), n > 0 else { die("--focal: фокусна відстань у мм") }
            m.focalLength = n
        }
        if let v = values["--fnumber"] {
            guard let n = Double(v), n > 0 else { die("--fnumber: наприклад 5.6") }
            m.fNumber = n
        }
        if let v = values["--exposure"] {
            guard let n = FrameMetadata.parseExposure(v) else { die("--exposure: секунди (0.008) або дріб (1/125)") }
            m.exposureTime = n
        }
        return m
    }

    /// Command-line values on top of the chosen camera profile.
    var metadata: FrameMetadata {
        guard let name = values["--camera"] else { return explicitMetadata }
        let profiles: [String: FrameMetadata]
        do { profiles = try CameraProfiles.load() } catch { die("не можу прочитати \(CameraProfiles.defaultURL.path): \(error)") }
        guard let profile = profiles[name] else {
            let known = profiles.keys.sorted().joined(separator: ", ")
            die("профілю камери «\(name)» немає. Наявні: \(known.isEmpty ? "жодного" : known). "
                + "Додати: negscan camera add \(name) --make … --model … --focal …")
        }
        return explicitMetadata.merged(over: profile)
    }

    var outDir: URL? {
        values["--out"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
    }
}

/// The infrared pass of a holder lies next to its raw scan: holder-01.tiff → holder-01-ir.tiff.
func infraredURL(forRaw raw: URL) -> URL {
    raw.deletingLastPathComponent()
        .appendingPathComponent(raw.deletingPathExtension().lastPathComponent + "-ir.tiff")
}

/// Returns the number of frames written.
@discardableResult
func runConvert(raw: URL, rollDir: URL, roll: String, args: Arguments) -> Int {
    let t0 = Date()
    var infrared: URL? = nil
    if args.flags.contains("--ice") {
        let url = infraredURL(forRaw: raw)
        guard FileManager.default.fileExists(atPath: url.path) else {
            die("--ice: поруч із сирим сканом немає інфрачервоного проходу \(url.lastPathComponent); його знімає negscan scan --ice")
        }
        infrared = url
    }
    do {
        let m = try Pipeline.convert(ConvertOptions(rawURL: raw, rollDir: rollDir, roll: roll, film: args.film, format: args.format,
                                                    sharpen: args.sharpen, tone: args.tone, start: args.start, frames: args.frames,
                                                    metadata: args.metadata, infraredURL: infrared, log: say))
        let done = args.frames.map { wanted in m.frames.filter { wanted.contains($0.number) }.count } ?? m.frames.count
        say(String(format: "готово: %d кадрів у %@ (обробка %.0f с)", done, rollDir.path,
                   Date().timeIntervalSince(t0)))
        return m.frames.count
    } catch {
        die("\(error)")
    }
}

var argv = Array(CommandLine.arguments.dropFirst())
guard let command = argv.first else {
    say(usage)
    exit(2)
}
argv.removeFirst()
let args = Arguments(argv)
let fm = FileManager.default

switch command {
case "info":
    if case .failure(let e) = ScannerSession(request: nil, log: say).run() { die(e.description) }

case "convert":
    guard let path = args.positional.first else { die("вкажіть сирий файл\n\n" + usage) }
    let raw = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
    guard fm.fileExists(atPath: raw.path) else { die("файл не знайдено: \(raw.path)") }
    let parent = raw.deletingLastPathComponent()
    let rollDir: URL, roll: String
    if let name = args.values["--roll"] {
        roll = name
        rollDir = (args.outDir ?? parent).appendingPathComponent(name)
    } else if parent.lastPathComponent == "raw" {
        // A scan made by `negscan scan`: …/НАЗВА/raw/holder-NN.tiff
        rollDir = parent.deletingLastPathComponent()
        roll = rollDir.lastPathComponent
    } else {
        die("вкажіть --roll НАЗВА")
    }
    runConvert(raw: raw, rollDir: rollDir, roll: roll, args: args)

case "scan":
    guard let roll = args.values["--roll"], !roll.isEmpty, !roll.contains("/") else {
        die("вкажіть --roll НАЗВА (без «/»)\n\n" + usage)
    }
    guard args.values["--frames"] == nil else { die("--frames працює лише з convert: scan завжди розкладає всю рамку") }
    let color = args.film?.hasPrefix("color") ?? false
    if let f = args.film, FilmFormat.named(f) == nil { die("\(PipelineError.unsupportedFilm(f))") }
    guard !(args.flags.contains("--raw-only") && args.flags.contains("--no-keep-raw")) else {
        die("--raw-only і --no-keep-raw разом не мають сенсу: скан було б одразу видалено")
    }
    let res = Int(args.values["--res"] ?? "3200") ?? 0
    guard (300...6400).contains(res) else { die("--res: від 300 до 6400") }
    let ice = args.flags.contains("--ice")
    if ice {
        guard color else { die("\(PipelineError.infraredNeedsColour)") }
        guard InfraredScanner.resolutions.contains(res) else { die("--ice працює на 800, 1600 і 3200 ppi") }
        guard args.values["--area"] == nil else { die("--ice і --area разом не підтримуються") }
    }
    var area: [Double]? = nil
    if let a = args.values["--area"] {
        area = a.split(separator: ",").compactMap { Double($0) }
        guard area?.count == 4 else { die("--area: x,y,ширина,висота в сантиметрах") }
    }
    let home = fm.homeDirectoryForCurrentUser
    let rollDir = (args.outDir ?? home.appendingPathComponent("Pictures/scan")).appendingPathComponent(roll)
    let rawDir = rollDir.appendingPathComponent("raw")
    do {
        try fm.createDirectory(at: rawDir, withIntermediateDirectories: true)
    } catch {
        die("не можу створити \(rawDir.path): \(error.localizedDescription)")
    }
    let taken = ((try? fm.contentsOfDirectory(atPath: rawDir.path)) ?? []).compactMap { name -> Int? in
        guard name.hasPrefix("holder-") else { return nil }
        return Int((name as NSString).deletingPathExtension.dropFirst("holder-".count))
    }
    let name = "holder-" + String(format: "%02d", (taken.max() ?? 0) + 1)
    let t0 = Date()
    let request = ScanRequest(resolution: res, directory: rawDir, name: name, area: area, color: color)
    switch ScannerSession(request: request, log: say).run() {
    case .failure(let e):
        die(e.description)
    case .success(let url):
        guard let url else { die("драйвер не віддав файл") }
        say(String(format: "скан збережено за %.0f с: %@", Date().timeIntervalSince(t0), url.path))
        if ice {
            // A second pass with the infrared lamp: dyes let it through, dust does not.
            say("сканую: інфрачервоний прохід для видалення пилу…")
            let t1 = Date()
            let irURL = infraredURL(forRaw: url)
            switch InfraredScanner.scan(resolution: res, to: irURL, log: say) {
            case .success:
                say(String(format: "інфрачервоний прохід збережено за %.0f с: %@", Date().timeIntervalSince(t1), irURL.path))
            case .failure(let e):
                die("\(e.description)\nКольоровий скан збережено: \(url.path); без пилу його конвертує negscan convert.")
            }
        }
        if args.flags.contains("--raw-only") { exit(0) }
        let frames = runConvert(raw: url, rollDir: rollDir, roll: roll, args: args)
        if args.flags.contains("--no-keep-raw") {
            if frames == 0 {
                say("сирий скан залишено, бо кадрів не знайдено: \(url.path)")
            } else {
                // The manifest next to it stays, so holder numbering continues.
                do {
                    try fm.removeItem(at: url)
                    if ice { try? fm.removeItem(at: infraredURL(forRaw: url)) }
                    say("сирий скан видалено (--no-keep-raw)")
                } catch {
                    say("увага: не вдалося видалити сирий скан: \(error.localizedDescription)")
                }
            }
        }
    }

case "camera":
    let sub = args.positional.first ?? "list"
    var profiles: [String: FrameMetadata]
    do { profiles = try CameraProfiles.load() } catch { die("не можу прочитати \(CameraProfiles.defaultURL.path): \(error)") }
    func describe(_ m: FrameMetadata) -> String {
        var parts: [String] = []
        if let v = m.make { parts.append("make: \(v)") }
        if let v = m.model { parts.append("model: \(v)") }
        if let v = m.lens { parts.append("lens: \(v)") }
        if let v = m.focalLength { parts.append(String(format: "focal: %g мм", v)) }
        if let v = m.fNumber { parts.append(String(format: "f/%g", v)) }
        if let v = m.iso { parts.append("ISO \(v)") }
        return parts.joined(separator: ", ")
    }
    switch sub {
    case "list":
        if profiles.isEmpty { say("профілів ще немає. Додати: negscan camera add НАЗВА --make … --model … --focal …") }
        for name in profiles.keys.sorted() { say("\(name): \(describe(profiles[name]!))") }
        say("файл: \(CameraProfiles.defaultURL.path)")
    case "add":
        guard args.positional.count == 2 else { die("negscan camera add НАЗВА --make … --model … --focal …") }
        let m = args.explicitMetadata
        guard !m.isEmpty else { die("вкажіть хоча б одне з: --make, --model, --lens, --focal, --fnumber, --iso") }
        guard m.dateTimeOriginal == nil, m.exposureTime == nil else {
            die("дата і витримка стосуються плівки, а не камери; у профіль вони не записуються")
        }
        profiles[args.positional[1]] = m
        do { try CameraProfiles.save(profiles) } catch { die("не можу записати профілі: \(error)") }
        say("збережено \(args.positional[1]): \(describe(m))")
    case "remove":
        guard args.positional.count == 2, profiles[args.positional[1]] != nil else { die("такого профілю немає") }
        profiles[args.positional[1]] = nil
        do { try CameraProfiles.save(profiles) } catch { die("не можу записати профілі: \(error)") }
        say("видалено \(args.positional[1])")
    default:
        die("negscan camera list | add НАЗВА … | remove НАЗВА")
    }

case "help", "--help", "-h":
    say(usage)

default:
    die("невідома команда «\(command)»\n\n" + usage)
}
