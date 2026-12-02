import Foundation

struct ShiftError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

/// Пользователь прервал операцию (Ctrl+C / SIGTERM / SIGHUP) — состояние сохранено.
struct PausedError: Error {}

func errnoString(_ e: Int32 = errno) -> String { String(cString: strerror(e)) }

extension Array where Element == UInt8 {
    func u16(_ o: Int) -> UInt16 { UInt16(self[o]) | UInt16(self[o + 1]) << 8 }
    func u32(_ o: Int) -> UInt32 {
        var v: UInt32 = 0
        for i in 0..<4 { v |= UInt32(self[o + i]) << (8 * UInt32(i)) }
        return v
    }
    func u64(_ o: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(self[o + i]) << (8 * UInt64(i)) }
        return v
    }
    mutating func put32(_ o: Int, _ v: UInt32) {
        for i in 0..<4 { self[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) }
    }
    mutating func put64(_ o: Int, _ v: UInt64) {
        for i in 0..<8 { self[o + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(i))) }
    }
    func ascii(_ o: Int, _ n: Int) -> String {
        String(decoding: self[o..<(o + n)], as: UTF8.self)
    }
    func utf16le(_ o: Int, chars: Int) -> String {
        var units: [UInt16] = []
        units.reserveCapacity(chars)
        for i in 0..<chars { units.append(u16(o + 2 * i)) }
        return String(decoding: units, as: UTF16.self)
    }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }
    static func of<C: Collection>(_ data: C) -> UInt32 where C.Element == UInt8 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in data { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

struct GUID: Equatable, Hashable {
    let bytes: [UInt8]
    init(_ b: ArraySlice<UInt8>) { bytes = Array(b) }
    var isZero: Bool { bytes.allSatisfy { $0 == 0 } }
    /// GPT хранит GUID в смешанном порядке байт (первые три поля little-endian).
    var string: String {
        let b = bytes
        let p1 = String(format: "%02X%02X%02X%02X-%02X%02X-%02X%02X", b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6])
        let p2 = String(format: "%02X%02X-%02X%02X%02X%02X%02X%02X", b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
        return p1 + "-" + p2
    }
}

func fmtSize(_ bytes: UInt64) -> String {
    let gb = Double(bytes) / 1e9
    if gb >= 1 { return String(format: "%.1f GB", gb) }
    return String(format: "%.1f MB", Double(bytes) / 1e6)
}

func fmtSizeBoth(_ bytes: UInt64) -> String {
    String(format: "%@ (%.2f GiB)", fmtSize(bytes), Double(bytes) / 1_073_741_824)
}

func fmtNum(_ v: UInt64) -> String {
    let s = String(v)
    var out = ""
    for (i, ch) in s.enumerated() {
        if i > 0 && (s.count - i) % 3 == 0 { out.append("_") }
        out.append(ch)
    }
    return out
}

func fmtDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "—" }
    let s = Int(seconds)
    if s >= 3600 { return String(format: "%dч %02dм", s / 3600, (s % 3600) / 60) }
    if s >= 60 { return String(format: "%dм %02dс", s / 60, s % 60) }
    return "\(s)с"
}

func isoNow() -> String { ISO8601DateFormatter().string(from: Date()) }

func eprint(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
