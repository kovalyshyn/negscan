import Foundation
import ImageCaptureCore

struct ScanRequest {
    var resolution: Int
    var directory: URL
    var name: String
    /// x, y, width, height in the driver's measurement unit (centimetres on the V600); nil = whole holder.
    var area: [Double]?
    /// RGB 48 bit instead of gray 16 bit.
    var color = false
}

enum ScannerError: Error, CustomStringConvertible {
    case notFound
    case failed(String)

    var description: String {
        switch self {
        case .notFound:
            return "сканер не знайдено за 20 с. Перевірте, що він увімкнений і що SilverFast чи інша програма його не тримає."
        case .failed(let m): return m
        }
    }
}

/// One session with the scanner through the system Epson driver (ImageCaptureCore).
/// Uses the "positive transparency" unit, which delivers the negative raw, without inversion.
final class ScannerSession: NSObject, ICDeviceBrowserDelegate, ICScannerDeviceDelegate {
    private let request: ScanRequest?
    private let log: (String) -> Void
    private let browser = ICDeviceBrowser()
    private var scanner: ICScannerDevice?
    private var result: Result<URL?, ScannerError>?
    private var selectAttempts = 0
    private var started = false
    private var scannedFile: URL?
    private var lastProgress = -1
    private var progressTimer: Timer?
    /// Kept alive here because the driver's `currentValue` does not retain what it is given.
    private let noCorrection = NSNumber(value: 0)

    /// `request == nil` only reports what the driver offers.
    init(request: ScanRequest?, log: @escaping (String) -> Void) {
        self.request = request
        self.log = log
    }

    /// Blocks until the job is done. Returns the scanned file for a scan, nil for an info run.
    func run() -> Result<URL?, ScannerError> {
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:
            ICDeviceTypeMask.scanner.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        browser.start()
        let deadline = Date().addingTimeInterval(20)
        while result == nil {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
            if scanner == nil, Date() > deadline { result = .failure(.notFound) }
        }
        progressTimer?.invalidate()
        if let s = scanner, s.hasOpenSession {
            s.requestCloseSession()
            RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        }
        browser.stop()
        return result!
    }

    // MARK: browser

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard scanner == nil, let s = device as? ICScannerDevice else { return }
        log("сканер: \(s.name ?? "?")")
        scanner = s
        s.delegate = self
        s.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {}

    // MARK: device

    func didRemove(_ device: ICDevice) {
        if result == nil { result = .failure(.failed("сканер відключився")) }
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error { result = .failure(.failed("не вдалося відкрити сесію: \(error.localizedDescription)")) }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}

    func deviceDidBecomeReady(_ device: ICDevice) {
        scanner?.requestSelect(.positiveTransparency)
    }

    // MARK: scanner

    func scannerDevice(_ scanner: ICScannerDevice, didSelect functionalUnit: ICScannerFunctionalUnit, error: Error?) {
        // The driver first answers with an empty flatbed unit (and error -9922); ask until the film unit arrives.
        guard functionalUnit.type == .positiveTransparency, !functionalUnit.supportedBitDepths.isEmpty else {
            // After power-on or a long idle the scanner first homes its carriage and warms the lamp,
            // and refuses the film unit until that is over; give it a minute.
            selectAttempts += 1
            if selectAttempts > 30 {
                result = .failure(.failed("драйвер не вмикає слайд-модуль (режим «позитив на просвіт») за 60 с"))
                return
            }
            if selectAttempts == 4 { log("сканер прокидається, чекаю (до 1 хв)…") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { scanner.requestSelect(.positiveTransparency) }
            return
        }
        guard !started else { return }
        started = true
        if let request {
            startScan(scanner, functionalUnit, request)
        } else {
            report(functionalUnit)
            functionalUnit.pixelDataType = .RGB
            functionalUnit.bitDepth = .depth16Bits
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.logFeatures(functionalUnit, mode: "колір")
                self?.result = .success(nil)
            }
        }
    }

    private func report(_ fu: ICScannerFunctionalUnit) {
        let unit = fu.measurementUnit == .centimeters ? "см" : "од. \(fu.measurementUnit.rawValue)"
        log(String(format: "область слайд-модуля: %.2f × %.2f %@", fu.physicalSize.width, fu.physicalSize.height, unit))
        log("оптична роздільна здатність: \(fu.nativeXResolution) ppi")
        log("бітність: \(fu.supportedBitDepths.map(String.init).joined(separator: ", "))")
        logFeatures(fu, mode: "сірий")
    }

    /// The driver offers a different set of corrections for colour, so both are worth seeing.
    private func logFeatures(_ fu: ICScannerFunctionalUnit, mode: String) {
        for f in fu.vendorFeatures ?? [] {
            let name = "\(mode): корекція «\(f.humanReadableName ?? "?")» [\(f.internalName ?? "?")]"
            if let e = f as? ICScannerFeatureEnumeration {
                log("\(name): \(e.currentValue) з \(e.values)")
            } else if let b = f as? ICScannerFeatureBoolean {
                log("\(name): \(b.value ? "увімкнено" : "вимкнено")")
            } else {
                log("\(name): \(type(of: f))")
            }
        }
    }

    /// Makes sure none of the driver's "enhancements" touch the data.
    private func disableVendorFeatures(_ fu: ICScannerFunctionalUnit) {
        for f in fu.vendorFeatures ?? [] {
            if let e = f as? ICScannerFeatureEnumeration {
                if (e.currentValue as? NSNumber)?.intValue != 0 { e.currentValue = noCorrection }
            } else if let b = f as? ICScannerFeatureBoolean, b.value {
                b.value = false
            }
        }
    }

    private func startScan(_ s: ICScannerDevice, _ fu: ICScannerFunctionalUnit, _ r: ScanRequest) {
        guard fu.supportedBitDepths.contains(16) else {
            result = .failure(.failed("драйвер не пропонує 16 біт"))
            return
        }
        disableVendorFeatures(fu)
        fu.pixelDataType = r.color ? .RGB : .gray
        fu.bitDepth = .depth16Bits
        fu.resolution = r.resolution
        if let a = r.area {
            fu.scanArea = NSRect(x: a[0], y: a[1], width: a[2], height: a[3])
        } else {
            fu.scanArea = NSRect(x: 0, y: 0, width: fu.physicalSize.width, height: fu.physicalSize.height)
        }
        s.transferMode = .fileBased
        s.downloadsDirectory = r.directory
        s.documentName = r.name
        s.documentUTI = "public.tiff"
        log("сканую: \(fu.resolution) ppi, \(r.color ? "колір 48 біт" : "сірий 16 біт"), один прохід…")
        s.requestScan()
        progressTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, let u = self.scanner?.selectedFunctionalUnit, u.scanInProgress else { return }
            let p = Int(u.scanProgressPercentDone / 10) * 10
            if p != self.lastProgress {
                self.lastProgress = p
                self.log("  \(p)%")
            }
        }
    }

    func scannerDevice(_ scanner: ICScannerDevice, didScanTo url: URL) {
        scannedFile = url
    }

    func scannerDevice(_ scanner: ICScannerDevice, didCompleteScanWithError error: Error?) {
        if let error {
            result = .failure(.failed("сканування не вдалося: \(error.localizedDescription)"))
        } else if let scannedFile {
            result = .success(scannedFile)
        } else {
            result = .failure(.failed("драйвер завершив скан, але не віддав файл"))
        }
    }
}
