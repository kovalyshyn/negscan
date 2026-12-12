import Foundation
import IOKit
import IOUSBHost
import NegscanCore

/// Infrared pass of the whole film holder, for dust removal.
///
/// Epson's Image Capture driver does not offer the infrared lamp for the V600, so this pass talks to
/// the scanner over USB directly, through the same closed "Interpreter A1" module the driver itself
/// uses (it carries the firmware and translates ESC/I commands for this model).
enum InfraredScanner {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// The interpreter's table for the infrared lamp has only these.
    static let resolutions = [800, 1600, 3200]
    static let interpreterPath = "/Library/Image Capture/Devices/EPSON Scanner.app/Contents/PlugIns/Interpreter A1.bundle"
    /// Film area of the transparency unit at the 6400 ppi base resolution.
    static let baseWidth = 17280, baseHeight = 61056, baseResolution = 6400
    /// The scanner answers the parameters read back, XORed with this, as the key for the lamp.
    static let key: [UInt8] = [0xCA, 0xFB, 0x77, 0x71, 0x20, 0x16, 0xDA, 0x09, 0x5F, 0x57, 0x09, 0x12, 0x04, 0x83, 0x76, 0x77,
                               0x3C, 0x73, 0x9C, 0xBE, 0x7A, 0xE0, 0x52, 0xE2, 0x90, 0x0D, 0xFF, 0x9A, 0xEF, 0x4C, 0x2C, 0x81]

    private typealias IOCallback = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt32, UnsafeMutableRawPointer?,
                                                   UnsafeMutablePointer<UInt32>?) -> Int8
    private typealias InitFn = @convention(c) (IOCallback, IOCallback, UnsafeMutableRawPointer?) -> UInt8
    private typealias RWFn = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt32) -> UInt8
    private typealias VoidFn = @convention(c) () -> Void

    // The interpreter calls back through plain C functions, which cannot capture anything.
    private static var pipeIn: IOUSBHostPipe?
    private static var pipeOut: IOUSBHostPipe?

    private static let readCallback: IOCallback = { buf, len, _, err in
        guard let buf, let pipe = pipeIn, let data = NSMutableData(length: Int(len)) else { return 0 }
        var got = 0
        do { try pipe.__sendIORequest(with: data, bytesTransferred: &got, completionTimeout: 60) } catch {
            err?.pointee = 1
            return 0
        }
        memcpy(buf, data.bytes, got)
        return 1
    }

    private static let writeCallback: IOCallback = { buf, len, _, err in
        guard let buf, let pipe = pipeOut else { return 0 }
        var sent = 0
        do {
            try pipe.__sendIORequest(with: NSMutableData(bytes: buf, length: Int(len)), bytesTransferred: &sent,
                                     completionTimeout: 60)
        } catch {
            err?.pointee = 1
            return 0
        }
        return 1
    }

    /// Scans the whole holder in infrared, 16-bit grey, into a TIFF at `url`.
    static func scan(resolution: Int, to url: URL, log: (String) -> Void) -> Result<Void, Failure> {
        guard resolutions.contains(resolution) else {
            return .failure(Failure("інфрачервоний прохід буває лише на 800, 1600 і 3200 ppi"))
        }
        // 1. The scanner's USB interface.
        var service: io_service_t = 0
        var iterator: io_iterator_t = 0
        IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator)
        while case let candidate = IOIteratorNext(iterator), candidate != 0 {
            func number(_ key: String) -> Int? {
                (IORegistryEntryCreateCFProperty(candidate, key as CFString, nil, 0)?.takeRetainedValue() as? NSNumber)?.intValue
            }
            if service == 0, number("idVendor") == 0x04B8, number("idProduct") == 0x013A { service = candidate }
            else { IOObjectRelease(candidate) }
        }
        IOObjectRelease(iterator)
        guard service != 0 else { return .failure(Failure("сканер V600 не знайдено на USB")) }
        defer { IOObjectRelease(service) }
        let interface: IOUSBHostInterface
        do {
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        } catch {
            return .failure(Failure("не можу відкрити USB-інтерфейс сканера: \(error.localizedDescription)"))
        }
        defer { pipeIn = nil; pipeOut = nil; interface.destroy() }
        pipeIn = try? interface.copyPipe(withAddress: 0x81)
        pipeOut = try? interface.copyPipe(withAddress: 0x02)
        guard pipeIn != nil, pipeOut != nil else { return .failure(Failure("не знайшов USB-канали сканера")) }

        // 2. Epson's interpreter.
        guard let bundle = CFBundleCreate(nil, URL(fileURLWithPath: interpreterPath) as CFURL),
              CFBundleLoadExecutable(bundle) else {
            return .failure(Failure("немає модуля Epson \(interpreterPath); він ставиться разом із драйвером сканера"))
        }
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            CFBundleGetFunctionPointerForName(bundle, name as CFString).map { unsafeBitCast($0, to: type) }
        }
        guard let intInit = symbol("INTInit", as: InitFn.self), let intRead = symbol("INTRead", as: RWFn.self),
              let intWrite = symbol("INTWrite", as: RWFn.self), let intClose = symbol("INTClose", as: VoidFn.self) else {
            return .failure(Failure("модуль Epson не має потрібних функцій (інша версія драйвера?)"))
        }
        guard intInit(readCallback, writeCallback, nil) != 0 else {
            return .failure(Failure("сканер не відповів на ініціалізацію (зайнятий іншою програмою?)"))
        }
        defer { intClose() }

        func command(_ bytes: [UInt8], reply: Int) -> [UInt8]? {
            var out = bytes
            guard intWrite(&out, UInt32(out.count)) != 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: reply)
            guard intRead(&buf, UInt32(reply)) != 0 else { return nil }
            return buf
        }
        func acknowledged(_ bytes: [UInt8]) -> Bool { command(bytes, reply: 1)?.first == 0x06 }
        func put32(_ b: inout [UInt8], _ o: Int, _ v: Int) { for k in 0..<4 { b[o + k] = UInt8((v >> (8 * k)) & 0xFF) } }

        // 3. Scan parameters (FS W), then the key that unlocks the infrared lamp (ESC #).
        let width = baseWidth * resolution / baseResolution / 8 * 8, height = baseHeight * resolution / baseResolution
        let bytesPerLine = width * 2
        guard var p = command([0x1C, 0x53], reply: 64) else { return .failure(Failure("сканер не віддав параметри")) }
        put32(&p, 0, resolution); put32(&p, 4, resolution)
        put32(&p, 8, 0); put32(&p, 12, 0); put32(&p, 16, width); put32(&p, 20, height)
        p[24] = 0x00                            // monochrome
        p[25] = 16                              // bits per sample
        p[26] = 3                               // film unit with the infrared lamp
        p[27] = 0
        p[28] = UInt8(max(2, min(32, 65536 / bytesPerLine) / 2 * 2))   // lines per block
        p[29] = 0x03                            // gamma as in the visible scan
        p[37] = 0x00                            // no inversion
        guard acknowledged([0x1C, 0x57]), acknowledged(p) else {
            return .failure(Failure("сканер відхилив параметри інфрачервоного проходу"))
        }
        guard var q = command([0x1C, 0x53], reply: 64) else { return .failure(Failure("сканер не віддав параметри")) }
        for k in 0..<32 { q[k] ^= key[k] }
        guard acknowledged([0x1B, 0x23]), acknowledged(Array(q.prefix(32))) else {
            return .failure(Failure("сканер не ввімкнув інфрачервону лампу"))
        }

        // 4. Start (FS G) and read the blocks; each ends with a status byte and is acknowledged.
        guard let g = command([0x1C, 0x47], reply: 14), g[0] == 0x02, g[1] & 0xC0 == 0 else {
            return .failure(Failure("сканер не почав інфрачервоний прохід"))
        }
        func g32(_ o: Int) -> Int { Int(g[o]) | Int(g[o + 1]) << 8 | Int(g[o + 2]) << 16 | Int(g[o + 3]) << 24 }
        let blockLen = g32(2), blocks = g32(6), lastLen = g32(10)
        let total = blocks + (lastLen > 0 ? 1 : 0)
        var bytes = [UInt8]()
        bytes.reserveCapacity(bytesPerLine * height)
        var shown = -1
        for n in 1...max(1, total) {
            let len = (n == total && lastLen > 0) ? lastLen : blockLen
            var buf = [UInt8](repeating: 0, count: len + 1)
            guard intRead(&buf, UInt32(len + 1)) != 0 else { return .failure(Failure("обрив зв'язку під час інфрачервоного проходу")) }
            guard buf[len] & 0xD0 == 0 else {
                return .failure(Failure(String(format: "сканер повідомив про помилку (0x%02X) під час інфрачервоного проходу", buf[len])))
            }
            bytes.append(contentsOf: buf.prefix(len))
            if n < total { var ack: [UInt8] = [0x06]; _ = intWrite(&ack, 1) }
            let percent = n * 100 / total
            if percent / 10 != shown / 10 || shown < 0 { log("  ІЧ \(percent)%"); shown = percent }
        }
        let rows = bytes.count / bytesPerLine
        guard rows > 0 else { return .failure(Failure("інфрачервоний прохід не дав даних")) }
        // Low byte first, as the Mac stores it.
        let pixels = bytes.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: UInt16.self).prefix(rows * width))
        }
        do {
            try TIFFIO.writeGray16(pixels, width: width, height: rows, ppi: Double(resolution), to: url)
        } catch {
            return .failure(Failure("не можу записати \(url.path): \(error)"))
        }
        return .success(())
    }
}
