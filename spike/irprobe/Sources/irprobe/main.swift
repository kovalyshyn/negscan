// Probe: talk to the Epson V600 through Epson's own "Interpreter A1" module, bypassing the ICA driver,
// and ask the scanner what it supports (extended identity, FS I). Read-only: no scan is started.
import Foundation
import IOKit
import IOUSBHost

typealias IOCallback = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt32, UnsafeMutableRawPointer?,
                                       UnsafeMutablePointer<UInt32>?) -> Int8
typealias InitFn = @convention(c) (IOCallback, IOCallback, UnsafeMutableRawPointer?) -> UInt8
typealias RWFn = @convention(c) (UnsafeMutablePointer<UInt8>?, UInt32) -> UInt8
typealias VoidFn = @convention(c) () -> Void

var pipeIn: IOUSBHostPipe!
var pipeOut: IOUSBHostPipe!
var trace = CommandLine.arguments.contains("--trace")
var usbCalls = 0

func hex(_ p: UnsafePointer<UInt8>, _ n: Int, max: Int = 32) -> String {
    (0..<min(n, max)).map { String(format: "%02X", p[$0]) }.joined(separator: " ") + (n > max ? " …" : "")
}

let readCallback: IOCallback = { buf, len, _, err in
    guard let buf, let data = NSMutableData(length: Int(len)) else { return 0 }
    var got = 0
    do {
        try pipeIn.__sendIORequest(with: data, bytesTransferred: &got, completionTimeout: 30)
    } catch {
        print("  USB read \(len) failed: \(error.localizedDescription)")
        err?.pointee = 1
        return 0
    }
    memcpy(buf, data.bytes, got)
    usbCalls += 1
    if trace { print("  < \(got)/\(len): \(hex(buf, got))") }
    return 1
}

let writeCallback: IOCallback = { buf, len, _, err in
    guard let buf else { return 0 }
    let data = NSMutableData(bytes: buf, length: Int(len))
    var sent = 0
    do {
        try pipeOut.__sendIORequest(with: data, bytesTransferred: &sent, completionTimeout: 30)
    } catch {
        print("  USB write \(len) failed: \(error.localizedDescription)")
        err?.pointee = 1
        return 0
    }
    usbCalls += 1
    if trace { print("  > \(sent)/\(len): \(hex(buf, Int(len)))") }
    return 1
}

func fail(_ m: String) -> Never { print("помилка: \(m)"); exit(1) }

// 1. USB interface of the scanner.
var service: io_service_t = 0
var iterator: io_iterator_t = 0
IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostInterface"), &iterator)
while case let candidate = IOIteratorNext(iterator), candidate != 0 {
    func number(_ key: String) -> Int? {
        (IORegistryEntryCreateCFProperty(candidate, key as CFString, nil, 0)?.takeRetainedValue() as? NSNumber)?.intValue
    }
    if number("idVendor") == 0x04B8, number("idProduct") == 0x013A, service == 0 { service = candidate }
    else { IOObjectRelease(candidate) }
}
guard service != 0 else { fail("сканер V600 не знайдено на USB") }
let interface: IOUSBHostInterface
do {
    interface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
} catch {
    fail("не можу відкрити USB-інтерфейс сканера: \(error.localizedDescription)")
}
for address in [0x81, 0x82, 0x83, 0x84, 0x01, 0x02, 0x03, 0x04] {
    guard let pipe = try? interface.copyPipe(withAddress: address) else { continue }
    print("USB endpoint 0x\(String(address, radix: 16)): max packet \(pipe.descriptors.pointee.descriptor.wMaxPacketSize)")
    if address & 0x80 != 0 { if pipeIn == nil { pipeIn = pipe } } else if pipeOut == nil { pipeOut = pipe }
}
guard pipeIn != nil, pipeOut != nil else { fail("не знайшов обидва bulk-канали") }

// 2. Epson's interpreter for this model.
let bundleURL = URL(fileURLWithPath:
    "/Library/Image Capture/Devices/EPSON Scanner.app/Contents/PlugIns/Interpreter A1.bundle")
guard let bundle = CFBundleCreate(nil, bundleURL as CFURL), CFBundleLoadExecutable(bundle) else {
    fail("не можу завантажити Interpreter A1.bundle")
}
func symbol<T>(_ name: String, as type: T.Type) -> T {
    guard let p = CFBundleGetFunctionPointerForName(bundle, name as CFString) else { fail("немає символу \(name)") }
    return unsafeBitCast(p, to: type)
}
let intInit = symbol("INTInit", as: InitFn.self)
let intRead = symbol("INTRead", as: RWFn.self)
let intWrite = symbol("INTWrite", as: RWFn.self)
let intClose = symbol("INTClose", as: VoidFn.self)

print("INTInit (прошивка та ініціалізація)…")
let t0 = Date()
guard intInit(readCallback, writeCallback, nil) != 0 else { fail("INTInit повернув помилку") }
print(String(format: "INTInit готово за %.1f с, USB-обмінів: %d", Date().timeIntervalSince(t0), usbCalls))

func command(_ bytes: [UInt8], reply: Int) -> [UInt8]? {
    var out = bytes
    guard intWrite(&out, UInt32(out.count)) != 0 else { print("INTWrite не вдався"); return nil }
    var buf = [UInt8](repeating: 0, count: reply)
    guard intRead(&buf, UInt32(reply)) != 0 else { print("INTRead не вдався"); return nil }
    return buf
}

// 3. FS I: extended identity, 80 bytes.
if let id = command([0x1C, 0x49], reply: 80) {
    print("FS I:", id.map { String(format: "%02X", $0) }.joined(separator: " "))
    func le32(_ o: Int) -> UInt32 { UInt32(id[o]) | UInt32(id[o + 1]) << 8 | UInt32(id[o + 2]) << 16 | UInt32(id[o + 3]) << 24 }
    print("рівень команд: \(String(bytes: id[0..<2], encoding: .ascii) ?? "?")")
    print("роздільна здатність: базова \(le32(4)), мін \(le32(8)), макс \(le32(12))")
    print("планшет: \(le32(20))×\(le32(24)), слайд-модуль: \(le32(36))×\(le32(40))")
    print(String(format: "байт можливостей 1 (44): 0x%02X, 2 (45): 0x%02X", id[44], id[45]))
    print("ІЧ у слайд-модулі (TPIR, біт 0x02 байта 44): \(id[44] & 0x02 != 0 ? "ТАК" : "ні")")
    print("модель: \(String(bytes: id[46..<62], encoding: .ascii) ?? "?")")
}

// 4. Optional scan: irprobe scan ir|gray|rgb [dpi] [out.pnm] [8|16]
func simple(_ bytes: [UInt8], _ what: String) -> Bool {
    guard let r = command(bytes, reply: 1) else { return false }
    if r[0] != 0x06 { print(String(format: "%@: відповідь 0x%02X замість ACK", what, r[0])); return false }
    return true
}
func put32(_ b: inout [UInt8], _ o: Int, _ v: Int) { for k in 0..<4 { b[o + k] = UInt8((v >> (8 * k)) & 0xFF) } }

let args = CommandLine.arguments.filter { !$0.hasPrefix("--") }
if args.count >= 3, args[1] == "scan" {
    let mode = args[2]
    let dpi = args.count > 3 ? Int(args[3]) ?? 400 : 400
    let out = args.count > 4 ? args[4] : "/tmp/irprobe.pnm"
    let channels = mode == "rgb" ? 3 : 1
    let depth = args.count > 5 ? Int(args[5]) ?? 8 : 8
    let width = 17280 * dpi / 6400 / 8 * 8, height = 61056 * dpi / 6400
    trace = false
    scan: do {
        guard var p = command([0x1C, 0x53], reply: 64) else { break scan }
        print("FS S (поточні параметри):", p.prefix(40).map { String(format: "%02X", $0) }.joined(separator: " "))
        put32(&p, 0, dpi); put32(&p, 4, dpi)
        put32(&p, 8, 0); put32(&p, 12, 0); put32(&p, 16, width); put32(&p, 20, height)
        p[24] = channels == 3 ? 0x13 : 0x00     // colour: byte sequence RGB; else monochrome
        p[25] = UInt8(depth)                         // bits per sample
        p[26] = mode == "ir" ? 3 : 1            // option unit: 1 = film unit, 3 = film unit + infrared
        p[27] = 0
        let bytesPerLine = width * channels * depth / 8
        p[28] = UInt8(max(2, min(32, 65536 / bytesPerLine) / 2 * 2))
        p[29] = 0x03                            // gamma: user defined, 1.0
        p[37] = 0x00                            // positive film: no inversion
        guard simple([0x1C, 0x57], "FS W"), simple(p, "параметри FS W") else { break scan }
        if mode == "ir" {
            guard var q = command([0x1C, 0x53], reply: 64) else { break scan }
            let seq: [UInt8] = [0xCA, 0xFB, 0x77, 0x71, 0x20, 0x16, 0xDA, 0x09, 0x5F, 0x57, 0x09, 0x12, 0x04, 0x83, 0x76, 0x77,
                                0x3C, 0x73, 0x9C, 0xBE, 0x7A, 0xE0, 0x52, 0xE2, 0x90, 0x0D, 0xFF, 0x9A, 0xEF, 0x4C, 0x2C, 0x81]
            for k in 0..<32 { q[k] ^= seq[k] }
            guard simple([0x1B, 0x23], "ESC #"), simple(Array(q.prefix(32)), "ключ ESC #") else { break scan }
            print("ESC # прийнято: ІЧ розблоковано")
        }
        let t1 = Date()
        guard let g = command([0x1C, 0x47], reply: 14) else { break scan }
        print("FS G:", g.map { String(format: "%02X", $0) }.joined(separator: " "))
        guard g[0] == 0x02, g[1] & 0xC0 == 0 else { print("сканер не готовий або помилка"); break scan }
        func g32(_ o: Int) -> Int { Int(g[o]) | Int(g[o + 1]) << 8 | Int(g[o + 2]) << 16 | Int(g[o + 3]) << 24 }
        let blockLen = g32(2), blocks = g32(6), lastLen = g32(10)
        print("блоків \(blocks) × \(blockLen) + \(lastLen); очікую \(width)×\(height)×\(channels), \(depth) біт = \(bytesPerLine * height)")
        var image = [UInt8]()
        image.reserveCapacity(bytesPerLine * height)
        let total = blocks + (lastLen > 0 ? 1 : 0)
        for n in 1...max(1, total) {
            let len = (n == total && lastLen > 0) ? lastLen : blockLen
            var buf = [UInt8](repeating: 0, count: len + 1)
            guard intRead(&buf, UInt32(len + 1)) != 0 else { print("читання блоку \(n) не вдалося"); break scan }
            if buf[len] & 0xD0 != 0 { print(String(format: "блок %d: статус 0x%02X", n, buf[len])); break scan }
            image.append(contentsOf: buf.prefix(len))
            if n % 1000 == 0 { print("  блок \(n) з \(total)") }
            if n < total { var ack: [UInt8] = [0x06]; _ = intWrite(&ack, 1) }
        }
        print(String(format: "знято %d байт за %.0f с", image.count, Date().timeIntervalSince(t1)))
        let rows = image.count / bytesPerLine
        if depth == 16 {
            // PNM wants the high byte first; the scanner sends the low one first.
            image.withUnsafeMutableBufferPointer { b in
                var i = 0
                while i + 1 < b.count { b.swapAt(i, i + 1); i += 2 }
            }
        }
        var file = Data("P\(channels == 3 ? 6 : 5)\n\(width) \(rows)\n\(depth == 16 ? 65535 : 255)\n".utf8)
        file.append(contentsOf: image.prefix(rows * bytesPerLine))
        try? file.write(to: URL(fileURLWithPath: out))
        print("збережено \(out) (\(width)×\(rows))")
    }
}
intClose()
print("закрито")
