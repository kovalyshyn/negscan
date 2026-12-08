// THROWAWAY SPIKE: checks what the Epson ICA driver exposes for the V600.
//
//   probe info
//       Opens a session and dumps every functional unit: resolutions, bit depths,
//       physical size, vendor features. Does not move the scan head.
//
//   probe scan [--unit flatbed|positive|negative] [--res N] [--depth 8|16]
//              [--color gray|rgb] [--area x,y,w,h] [--out DIR] [--name NAME]
//       Scans one file and reports what the resulting TIFF really contains.
//       --area is in the unit's measurement unit (inches by default).

import Foundation
import ImageCaptureCore
import ImageIO

func say(_ s: String) {
    FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!)
}

func fail(_ s: String) -> Never {
    FileHandle.standardError.write(("ERROR: " + s + "\n").data(using: .utf8)!)
    exit(1)
}

func unitName(_ t: ICScannerFunctionalUnitType) -> String {
    switch t {
    case .flatbed: return "flatbed"
    case .positiveTransparency: return "positive"
    case .negativeTransparency: return "negative"
    case .documentFeeder: return "feeder"
    @unknown default: return "unknown(\(t.rawValue))"
    }
}

func pixelTypeName(_ t: ICScannerPixelDataType) -> String {
    switch t {
    case .BW: return "bw"
    case .gray: return "gray"
    case .RGB: return "rgb"
    default: return "other(\(t.rawValue))"
    }
}

func summarize(_ set: IndexSet, limit: Int = 24) -> String {
    let all = Array(set)
    if all.count <= limit { return all.map(String.init).joined(separator: ", ") }
    return "\(all.count) values, \(all.first!)…\(all.last!); sample: "
        + all.prefix(6).map(String.init).joined(separator: ", ") + " … "
        + all.suffix(6).map(String.init).joined(separator: ", ")
}

struct Options {
    var mode = ""
    var unit: ICScannerFunctionalUnitType = .positiveTransparency
    var res = 300
    var depth = 16
    var color: ICScannerPixelDataType = .gray
    var area: [Double]? = nil
    var out = FileManager.default.currentDirectoryPath
    var name = "probe"
}

func parseArgs() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    guard let mode = args.first, ["info", "scan"].contains(mode) else {
        say("usage: probe info | probe scan [--unit flatbed|positive|negative] [--res N] "
            + "[--depth 8|16] [--color gray|rgb] [--area x,y,w,h] [--out DIR] [--name NAME]")
        exit(2)
    }
    o.mode = mode
    args.removeFirst()
    var i = 0
    func value() -> String {
        i += 1
        guard i < args.count else { fail("missing value for \(args[i - 1])") }
        return args[i]
    }
    while i < args.count {
        switch args[i] {
        case "--unit":
            switch value() {
            case "flatbed": o.unit = .flatbed
            case "positive": o.unit = .positiveTransparency
            case "negative": o.unit = .negativeTransparency
            default: fail("bad --unit")
            }
        case "--res": o.res = Int(value()) ?? 300
        case "--depth": o.depth = Int(value()) ?? 16
        case "--color": o.color = value() == "rgb" ? .RGB : .gray
        case "--area":
            let p = value().split(separator: ",").compactMap { Double($0) }
            guard p.count == 4 else { fail("--area needs x,y,w,h") }
            o.area = p
        case "--out": o.out = value()
        case "--name": o.name = value()
        default: fail("unknown argument \(args[i])")
        }
        i += 1
    }
    return o
}

/// Reports what a scanned file really holds: declared depth vs. distinct levels used.
func analyze(_ url: URL) {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        say("  cannot read \(url.path)")
        return
    }
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    say("  file: \(url.path) (\(size / 1_048_576) MB)")
    say("  pixels: \(img.width) x \(img.height), bits/component: \(img.bitsPerComponent), "
        + "bits/pixel: \(img.bitsPerPixel)")
    say("  dpi: \(props[kCGImagePropertyDPIWidth] ?? "?") x \(props[kCGImagePropertyDPIHeight] ?? "?"), "
        + "color model: \(props[kCGImagePropertyColorModel] ?? "?"), "
        + "profile: \(props[kCGImagePropertyProfileName] ?? "none")")
    guard img.bitsPerComponent == 16, let data = img.dataProvider?.data else { return }
    let length = CFDataGetLength(data)
    guard let bytes = CFDataGetBytePtr(data) else { return }
    var seen = [Bool](repeating: false, count: 65536)
    var lo = 65535, hi = 0
    bytes.withMemoryRebound(to: UInt16.self, capacity: length / 2) { p in
        for k in 0..<(length / 2) {
            let v = Int(p[k])
            seen[v] = true
            if v < lo { lo = v }
            if v > hi { hi = v }
        }
    }
    let distinct = seen.filter { $0 }.count
    say("  16-bit samples: distinct levels = \(distinct), min = \(lo), max = \(hi) (raw byte order)")
    say(distinct <= 256
        ? "  VERDICT: only \(distinct) levels -> this is 8-bit data padded to 16 bits"
        : "  VERDICT: real >8-bit data")
}

final class Probe: NSObject, ICDeviceBrowserDelegate, ICScannerDeviceDelegate {
    let opts: Options
    let browser = ICDeviceBrowser()
    var scanner: ICScannerDevice?
    var pendingUnits: [ICScannerFunctionalUnitType] = []
    var scanStart = Date()
    var scannedFiles: [URL] = []
    var lastProgress = -1
    var selectAttempts = 0
    var scanStarted = false

    init(_ opts: Options) {
        self.opts = opts
        super.init()
    }

    func start() {
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:
            ICDeviceTypeMask.scanner.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        browser.start()
        say("looking for a scanner…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            if self?.scanner == nil { fail("no scanner found in 20 s (is another app holding it?)") }
        }
    }

    func finish(_ code: Int32 = 0) {
        scanner?.requestCloseSession()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(code) }
    }

    // MARK: browser

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard scanner == nil, let s = device as? ICScannerDevice else { return }
        say("found: \(s.name ?? "?") | usb \(String(format: "%04x:%04x", s.usbVendorID, s.usbProductID))"
            + " | driver: \(s.modulePath) \(s.moduleVersion ?? "")")
        scanner = s
        s.delegate = self
        s.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {}

    // MARK: device

    func didRemove(_ device: ICDevice) { fail("scanner disconnected") }

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error { fail("open session: \(error.localizedDescription)") }
        say("session open")
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}

    func device(_ device: ICDevice, didEncounterError error: Error?) {
        say("device error: \(error?.localizedDescription ?? "?")")
    }

    func device(_ device: ICDevice, didReceiveStatusInformation status: [ICDeviceStatus: Any]) {
        say("status: \(status)")
    }

    func deviceDidBecomeReady(_ device: ICDevice) {
        guard let s = scanner else { return }
        let types = s.availableFunctionalUnitTypes.compactMap {
            ICScannerFunctionalUnitType(rawValue: $0.uintValue)
        }
        say("ready. functional units: \(types.map(unitName).joined(separator: ", "))")
        if opts.mode == "info" {
            pendingUnits = types
            selectNext()
        } else {
            guard types.contains(opts.unit) else { fail("unit \(unitName(opts.unit)) not offered") }
            s.requestSelect(opts.unit)
        }
    }

    func selectNext() {
        guard let s = scanner else { return }
        if pendingUnits.isEmpty { finish(); return }
        s.requestSelect(pendingUnits.removeFirst())
    }

    // MARK: scanner

    func scannerDevice(_ scanner: ICScannerDevice, didSelect functionalUnit: ICScannerFunctionalUnit,
                       error: Error?) {
        if let error { say("select unit error: \(error.localizedDescription)") }
        dump(functionalUnit)
        if opts.mode == "info" {
            selectNext()
        } else {
            // The driver's first callback reports an empty flatbed unit; ask again until it sticks.
            guard functionalUnit.type == opts.unit, !functionalUnit.supportedBitDepths.isEmpty else {
                selectAttempts += 1
                if selectAttempts > 5 {
                    fail("driver keeps selecting \(unitName(functionalUnit.type)) instead of \(unitName(opts.unit))")
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { scanner.requestSelect(self.opts.unit) }
                return
            }
            guard !scanStarted else { return }
            scanStarted = true
            startScan(scanner, functionalUnit)
        }
    }

    func dump(_ fu: ICScannerFunctionalUnit) {
        say("\n=== unit: \(unitName(fu.type)) ===")
        say("  physical size: \(fu.physicalSize.width) x \(fu.physicalSize.height) "
            + "(measurement unit \(fu.measurementUnit.rawValue); 0 = inches)")
        say("  native resolution: \(fu.nativeXResolution) x \(fu.nativeYResolution)")
        say("  supported resolutions: \(summarize(fu.supportedResolutions))")
        say("  preferred resolutions: \(summarize(fu.preferredResolutions))")
        say("  supported bit depths: \(summarize(fu.supportedBitDepths))")
        say("  current: \(pixelTypeName(fu.pixelDataType)), \(fu.bitDepth.rawValue) bit, "
            + "\(fu.resolution) ppi, scale \(fu.scaleFactor)")
        say("  overview scan: \(fu.canPerformOverviewScan), overview res \(fu.overviewResolution)")
        var docTypes: IndexSet?
        if let u = fu as? ICScannerFunctionalUnitPositiveTransparency { docTypes = u.supportedDocumentTypes }
        if let u = fu as? ICScannerFunctionalUnitNegativeTransparency { docTypes = u.supportedDocumentTypes }
        if let d = docTypes { say("  document types: \(summarize(d)) (76 = 135, 77 = MF)") }
        let features = fu.vendorFeatures ?? []
        say("  vendor features: \(features.count)")
        for f in features {
            let label = "\(f.internalName ?? "?") / \(f.humanReadableName ?? "?")"
            if let e = f as? ICScannerFeatureEnumeration {
                say("    [enum] \(label): current \(e.currentValue), default \(e.defaultValue), "
                    + "values \(e.values) labels \(e.menuItemLabels)")
            } else if let r = f as? ICScannerFeatureRange {
                say("    [range] \(label): current \(r.currentValue), default \(r.defaultValue), "
                    + "\(r.minValue)…\(r.maxValue) step \(r.stepSize)")
            } else if let b = f as? ICScannerFeatureBoolean {
                say("    [bool] \(label): \(b.value)")
            } else {
                say("    [other] \(label)")
            }
        }
    }

    func startScan(_ s: ICScannerDevice, _ fu: ICScannerFunctionalUnit) {
        guard fu.supportedBitDepths.contains(opts.depth) else {
            fail("bit depth \(opts.depth) not supported by \(unitName(fu.type))")
        }
        fu.pixelDataType = opts.color
        fu.bitDepth = ICScannerBitDepth(rawValue: UInt(opts.depth))!
        fu.resolution = opts.res
        let size = fu.physicalSize
        if let a = opts.area {
            fu.scanArea = NSRect(x: a[0], y: a[1], width: a[2], height: a[3])
        } else {
            fu.scanArea = NSRect(x: 0, y: 0, width: size.width, height: size.height)
        }
        try? FileManager.default.createDirectory(atPath: opts.out, withIntermediateDirectories: true)
        s.transferMode = .fileBased
        s.downloadsDirectory = URL(fileURLWithPath: opts.out)
        s.documentName = opts.name
        s.documentUTI = "public.tiff"
        say("\nscanning: \(unitName(fu.type)), \(pixelTypeName(fu.pixelDataType)), "
            + "\(fu.bitDepth.rawValue) bit, \(fu.resolution) ppi, area \(fu.scanArea)")
        scanStart = Date()
        s.requestScan()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, let u = self.scanner?.selectedFunctionalUnit, u.scanInProgress else { return }
            let p = Int(u.scanProgressPercentDone)
            if p != self.lastProgress {
                self.lastProgress = p
                say("  \(p)%")
            }
        }
    }

    func scannerDevice(_ scanner: ICScannerDevice, didScanTo url: URL) {
        scannedFiles.append(url)
    }

    func scannerDevice(_ scanner: ICScannerDevice, didCompleteScanWithError error: Error?) {
        let secs = Date().timeIntervalSince(scanStart)
        if let error {
            say("scan failed after \(Int(secs)) s: \(error.localizedDescription)")
            finish(1)
            return
        }
        say("scan done in \(String(format: "%.1f", secs)) s")
        for url in scannedFiles { analyze(url) }
        if scannedFiles.isEmpty { say("  no file was delivered") }
        finish()
    }
}

let probe = Probe(parseArgs())
probe.start()
RunLoop.main.run()
