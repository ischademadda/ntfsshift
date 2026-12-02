import Foundation

/// Загрузочный сектор NTFS (VBR).
struct NTFSBoot {
    let raw: [UInt8]
    init(_ raw: [UInt8]) { self.raw = raw }

    var oem: String { raw.ascii(3, 8) }
    var hasSignature: Bool { raw.count >= 512 && raw[510] == 0x55 && raw[511] == 0xAA }
    var isNTFS: Bool { oem == "NTFS    " && hasSignature }
    var isBitLocker: Bool { oem == "-FVE-FS-" }
    var bytesPerSector: Int { Int(raw.u16(0x0B)) }
    var sectorsPerCluster: Int {
        let v = Int(raw[0x0D])
        return v <= 0x80 ? v : 1 << (256 - v)
    }
    var clusterSize: Int { bytesPerSector * sectorsPerCluster }
    var hiddenSectors: UInt32 { raw.u32(0x1C) }
    var totalSectors: UInt64 { raw.u64(0x28) }
    var mftLCN: UInt64 { raw.u64(0x30) }
    var mftMirrLCN: UInt64 { raw.u64(0x38) }
    var recordSize: Int {
        let c = Int(Int8(bitPattern: raw[0x40]))
        return c > 0 ? c * clusterSize : 1 << (-c)
    }
    var serial: UInt64 { raw.u64(0x48) }
    var serialString: String { String(format: "%016llX", serial) }

    var sane: Bool {
        isNTFS && [512, 1024, 2048, 4096].contains(bytesPerSector) && sectorsPerCluster > 0
            && clusterSize <= 2 << 20 && [1024, 2048, 4096].contains(recordSize) && totalSectors > 0
    }
}

struct Run {
    let vcn: UInt64
    let lcn: UInt64?     // nil — разреженный участок
    let length: UInt64
}

struct Attr {
    let type: UInt32
    let nonResident: Bool
    let name: String
    let value: [UInt8]       // для резидентного
    let runs: [Run]          // для нерезидентного
    let startVCN: UInt64
    let dataSize: UInt64
    let initSize: UInt64
}

enum CheckResult: Equatable {
    case ok(String)
    case bad(String)
    case unknown(String)
    var isOK: Bool { if case .ok = self { return true }; return false }
    var text: String {
        switch self { case .ok(let s), .bad(let s), .unknown(let s): return s }
    }
}

/// Минимальный read-only разбор NTFS: только то, что нужно для проверок перед переносом.
final class NTFSVolume {
    let dev: Device
    let base: UInt64           // байтовое смещение тома на диске
    let boot: NTFSBoot
    private(set) var mftRuns: [Run] = []
    private(set) var mftSize: UInt64 = 0

    init(dev: Device, startLBA: UInt64) throws {
        self.dev = dev
        base = startLBA * UInt64(dev.sectorSize)
        boot = NTFSBoot(try dev.readBytes(base, 512))
        guard boot.sane else { throw ShiftError("загрузочный сектор NTFS некорректен") }
        // Первые записи $MFT лежат подряд начиная с mftLCN — этого хватает для чтения записи 0.
        let bootstrapClusters = UInt64((16 * boot.recordSize + boot.clusterSize - 1) / boot.clusterSize)
        mftRuns = [Run(vcn: 0, lcn: boot.mftLCN, length: bootstrapClusters)]
        mftSize = UInt64(16 * boot.recordSize)
        guard let rec0 = try readRecord(0) else { throw ShiftError("не читается запись $MFT #0") }
        guard let data = try dataAttribute(rec0, recordNo: 0), data.resident == nil else {
            throw ShiftError("не найден $DATA у $MFT")
        }
        mftRuns = data.runs
        mftSize = data.size
    }

    // MARK: чтение

    func readClusters(_ lcn: UInt64, bytes: Int) throws -> [UInt8] {
        try dev.readBytes(base + lcn * UInt64(boot.clusterSize), bytes)
    }

    /// Чтение байтов нерезидентного атрибута по списку отрезков.
    func readRuns(_ runs: [Run], offset: UInt64, count: Int) throws -> [UInt8] {
        let cs = UInt64(boot.clusterSize)
        var out = [UInt8]()
        out.reserveCapacity(count)
        var pos = offset
        let end = offset + UInt64(count)
        while pos < end {
            let vcn = pos / cs
            guard let run = runs.first(where: { vcn >= $0.vcn && vcn < $0.vcn + $0.length }) else {
                throw ShiftError("смещение \(pos) вне отрезков атрибута")
            }
            let runEndByte = (run.vcn + run.length) * cs
            let n = Int(min(end, runEndByte) - pos)
            if let lcn = run.lcn {
                let diskOff = base + lcn * cs + (pos - run.vcn * cs)
                out += try dev.readBytes(diskOff, n)
            } else {
                out += [UInt8](repeating: 0, count: n)
            }
            pos += UInt64(n)
        }
        return out
    }

    static func applyFixup(_ r: inout [UInt8]) -> Bool {
        guard r.count >= 48 else { return false }
        let usaOfs = Int(r.u16(4)), usaCount = Int(r.u16(6))
        guard usaCount >= 1, usaOfs + usaCount * 2 <= r.count, (usaCount - 1) * 512 <= r.count else { return false }
        let usn = r.u16(usaOfs)
        for i in 1..<usaCount {
            let p = i * 512 - 2
            if r.u16(p) != usn { return false }
            r[p] = r[usaOfs + 2 * i]
            r[p + 1] = r[usaOfs + 2 * i + 1]
        }
        return true
    }

    func readRecord(_ n: UInt64) throws -> [UInt8]? {
        let rs = UInt64(boot.recordSize)
        guard (n + 1) * rs <= mftSize else { return nil }
        var r = try readRuns(mftRuns, offset: n * rs, count: boot.recordSize)
        guard r.ascii(0, 4) == "FILE", NTFSVolume.applyFixup(&r) else { return nil }
        return r
    }

    static func decodeRuns(_ r: [UInt8], from start: Int, to end: Int, startVCN: UInt64) -> [Run]? {
        var p = start
        var vcn = startVCN
        var lcn: Int64 = 0
        var runs: [Run] = []
        while p < end && r[p] != 0 {
            let h = r[p]
            let ls = Int(h & 0x0F), os = Int(h >> 4)
            p += 1
            guard ls >= 1, ls <= 8, os <= 8, p + ls + os <= end else { return nil }
            var len: UInt64 = 0
            for i in 0..<ls { len |= UInt64(r[p + i]) << (8 * UInt64(i)) }
            p += ls
            if os == 0 {
                runs.append(Run(vcn: vcn, lcn: nil, length: len))
            } else {
                var d: Int64 = 0
                for i in 0..<os { d |= Int64(r[p + i]) << (8 * Int64(i)) }
                if os < 8 && (r[p + os - 1] & 0x80) != 0 { d |= Int64(-1) << (8 * Int64(os)) }
                p += os
                lcn += d
                guard lcn >= 0 else { return nil }
                runs.append(Run(vcn: vcn, lcn: UInt64(lcn), length: len))
            }
            vcn += len
        }
        return runs
    }

    static func attributes(_ r: [UInt8]) -> [Attr] {
        var out: [Attr] = []
        var off = Int(r.u16(0x14))
        while off + 16 <= r.count {
            let type = r.u32(off)
            if type == 0xFFFF_FFFF { break }
            let len = Int(r.u32(off + 4))
            guard len >= 16, off + len <= r.count else { break }
            let nonRes = r[off + 8] != 0
            let nameLen = Int(r[off + 9]), nameOfs = Int(r.u16(off + 10))
            let name = nameLen > 0 && off + nameOfs + 2 * nameLen <= off + len ? r.utf16le(off + nameOfs, chars: nameLen) : ""
            if !nonRes {
                let vlen = Int(r.u32(off + 0x10)), vofs = Int(r.u16(off + 0x14))
                if vofs + vlen <= len {
                    let v = Array(r[(off + vofs)..<(off + vofs + vlen)])
                    out.append(Attr(type: type, nonResident: false, name: name, value: v, runs: [],
                                    startVCN: 0, dataSize: UInt64(vlen), initSize: UInt64(vlen)))
                }
            } else if len >= 0x40 {
                let startVCN = r.u64(off + 0x10)
                let mpOfs = Int(r.u16(off + 0x20))
                if let runs = decodeRuns(r, from: off + mpOfs, to: off + len, startVCN: startVCN) {
                    out.append(Attr(type: type, nonResident: true, name: name, value: [], runs: runs,
                                    startVCN: startVCN, dataSize: r.u64(off + 0x30), initSize: r.u64(off + 0x38)))
                }
            }
            off += len
        }
        return out
    }

    /// Неименованный $DATA записи, с учётом $ATTRIBUTE_LIST (атрибут может быть разнесён по нескольким записям).
    func dataAttribute(_ rec: [UInt8], recordNo: UInt64) throws -> (runs: [Run], size: UInt64, initSize: UInt64, resident: [UInt8]?)? {
        let attrs = NTFSVolume.attributes(rec)
        var parts = attrs.filter { $0.type == 0x80 && $0.name.isEmpty }
        if let al = attrs.first(where: { $0.type == 0x20 }) {
            let list = al.nonResident ? try readRuns(al.runs, offset: 0, count: Int(al.dataSize)) : al.value
            var off = 0
            var seen = Set<UInt64>()
            while off + 0x1A <= list.count {
                let type = list.u32(off)
                let len = Int(list.u16(off + 4))
                guard len >= 0x1A else { break }
                let nameLen = Int(list[off + 6])
                let ref = list.u64(off + 0x10) & 0xFFFF_FFFF_FFFF
                if type == 0x80 && nameLen == 0 && ref != recordNo && !seen.contains(ref) {
                    seen.insert(ref)
                    if let ext = try readRecord(ref) {
                        parts += NTFSVolume.attributes(ext).filter { $0.type == 0x80 && $0.name.isEmpty }
                    }
                }
                off += len
            }
        }
        if let r = parts.first(where: { !$0.nonResident }) {
            return ([], UInt64(r.value.count), UInt64(r.value.count), r.value)
        }
        let nr = parts.filter { $0.nonResident }.sorted { $0.startVCN < $1.startVCN }
        guard let first = nr.first, first.startVCN == 0 else { return nil }
        return (nr.flatMap { $0.runs }, first.dataSize, first.initSize, nil)
    }

    // MARK: проверки

    /// Флаг «грязного» тома в $VOLUME_INFORMATION записи $Volume (#3).
    func checkDirty() -> CheckResult {
        do {
            guard let rec = try readRecord(3) else { return .unknown("не читается запись $Volume") }
            guard let vi = NTFSVolume.attributes(rec).first(where: { $0.type == 0x70 && !$0.nonResident }),
                  vi.value.count >= 12 else { return .unknown("нет $VOLUME_INFORMATION") }
            let flags = vi.value.u16(0x0A)
            let ver = "NTFS \(vi.value[8]).\(vi.value[9])"
            if flags & 0x0001 != 0 { return .bad("установлен dirty bit (\(ver), флаги 0x\(String(flags, radix: 16)))") }
            return .ok("dirty bit снят (\(ver))")
        } catch { return .unknown("\(error)") }
    }

    /// Состояние журнала $LogFile (#2) — та же логика, что у ntfs-3g.
    func checkLogFile() -> CheckResult {
        do {
            guard let rec = try readRecord(2), let data = try dataAttribute(rec, recordNo: 2), data.resident == nil else {
                return .unknown("не найден $LogFile")
            }
            let first = try readRuns(data.runs, offset: 0, count: 4096)
            if first.allSatisfy({ $0 == 0xFF }) { return .ok("журнал пуст") }
            let magic = first.ascii(0, 4)
            if magic == "CHKD" { return .bad("журнал помечен chkdsk как незавершённый (CHKD)") }
            guard magic == "RSTR" else { return .unknown("неизвестная сигнатура журнала «\(magic)»") }
            let pageSize = Int(first.u32(0x10))
            guard [4096, 8192, 16384, 65536].contains(pageSize) else { return .unknown("странный размер страницы журнала \(pageSize)") }
            var best: (lsn: UInt64, inUse: UInt16, flags: UInt16)? = nil
            for i in 0..<2 {
                var page = try readRuns(data.runs, offset: UInt64(i * pageSize), count: pageSize)
                guard page.ascii(0, 4) == "RSTR", NTFSVolume.applyFixup(&page) else { continue }
                let ra = Int(page.u16(0x18))
                guard ra + 0x10 <= page.count else { continue }
                let lsn = page.u64(ra), inUse = page.u16(ra + 0x0C), flags = page.u16(ra + 0x0E)
                if best == nil || lsn > best!.lsn { best = (lsn, inUse, flags) }
            }
            guard let b = best else { return .unknown("обе restart-страницы журнала повреждены") }
            if b.inUse != 0xFFFF && (b.flags & 0x0002) == 0 {
                return .bad("журнал не закрыт чисто (том не был корректно отключён Windows)")
            }
            return .ok("журнал закрыт чисто")
        } catch { return .unknown("\(error)") }
    }

    /// Ищет в корне тома файл hiberfil.sys (сканом $MFT) и проверяет заголовок.
    func checkHibernation() -> CheckResult {
        do {
            guard let recNo = try findInRoot("hiberfil.sys") else { return .ok("hiberfil.sys отсутствует") }
            guard let rec = try readRecord(recNo), let data = try dataAttribute(rec, recordNo: recNo) else {
                return .unknown("не читается запись hiberfil.sys")
            }
            if data.size == 0 || data.initSize == 0 { return .ok("hiberfil.sys пуст") }
            let head: [UInt8]
            if let r = data.resident { head = Array(r.prefix(4)) } else { head = try readRuns(data.runs, offset: 0, count: 4) }
            guard head.count == 4 else { return .ok("hiberfil.sys пуст") }
            let sig = String(decoding: head, as: UTF8.self).lowercased()
            if sig == "hibr" || sig == "rstr" {
                return .bad("Windows в гибернации или Fast Startup (hiberfil.sys = «\(String(decoding: head, as: UTF8.self))»)")
            }
            let shown = head.allSatisfy { $0 == 0 } ? "нули" : "«\(String(decoding: head, as: UTF8.self))»"
            return .ok("гибернации нет (hiberfil.sys: \(shown), \(fmtSize(data.size)))")
        } catch { return .unknown("\(error)") }
    }

    /// Поиск файла в корневом каталоге (#5) полным сканом $MFT.
    func findInRoot(_ name: String) throws -> UInt64? {
        let rs = boot.recordSize
        let total = mftSize / UInt64(rs)
        let target = name.lowercased()
        let batch: UInt64 = 8192
        var n: UInt64 = 0
        while n < total {
            let cnt = min(batch, total - n)
            let chunk = try readRuns(mftRuns, offset: n * UInt64(rs), count: Int(cnt) * rs)
            for i in 0..<Int(cnt) {
                let o = i * rs
                guard chunk[o] == 0x46, chunk[o + 1] == 0x49, chunk[o + 2] == 0x4C, chunk[o + 3] == 0x45 else { continue } // FILE
                var r = Array(chunk[o..<(o + rs)])
                guard r.u16(0x16) & 1 != 0, r.u64(0x20) == 0, NTFSVolume.applyFixup(&r) else { continue }
                for a in NTFSVolume.attributes(r) where a.type == 0x30 && !a.nonResident && a.value.count >= 0x42 {
                    let parent = a.value.u64(0) & 0xFFFF_FFFF_FFFF
                    let len = Int(a.value[0x40])
                    guard parent == 5, 0x42 + 2 * len <= a.value.count else { continue }
                    if a.value.utf16le(0x42, chars: len).lowercased() == target { return n + UInt64(i) }
                }
            }
            n += cnt
        }
        return nil
    }
}

/// Сводная проверка NTFS-раздела.
struct NTFSReport {
    let boot: NTFSBoot?
    let problems: [String]       // блокирующие
    let lines: [String]          // для вывода
    var canMove: Bool { problems.isEmpty }

    static func analyze(dev: Device, entry: GPTEntry) -> NTFSReport {
        var lines: [String] = []
        var problems: [String] = []
        let raw: [UInt8]
        do { raw = try dev.readSectors(entry.first, 1) } catch {
            return NTFSReport(boot: nil, problems: ["не читается VBR: \(error)"], lines: [])
        }
        let boot = NTFSBoot(Array(raw.prefix(512)))
        if boot.isBitLocker {
            return NTFSReport(boot: boot, problems: ["том зашифрован BitLocker (-FVE-FS-): проверить его состояние невозможно. Расшифруйте в Windows (manage-bde -off) и повторите"], lines: ["BitLocker"])
        }
        guard boot.isNTFS else {
            return NTFSReport(boot: boot, problems: ["это не NTFS (OEM «\(boot.oem)»)"], lines: [])
        }
        guard boot.sane else { return NTFSReport(boot: boot, problems: ["параметры VBR NTFS некорректны"], lines: []) }
        lines.append("NTFS, серийный \(boot.serialString), кластер \(boot.clusterSize) Б, запись MFT \(boot.recordSize) Б")
        if boot.bytesPerSector != dev.sectorSize {
            problems.append("размер сектора NTFS (\(boot.bytesPerSector)) ≠ размер сектора диска (\(dev.sectorSize))")
        }
        if boot.totalSectors >= entry.sectors {
            problems.append("том NTFS (\(boot.totalSectors) секторов) не помещается в раздел (\(entry.sectors))")
        }
        if UInt64(boot.hiddenSectors) != entry.first && entry.first <= UInt64(UInt32.max) {
            lines.append("⚠︎ hidden sectors в VBR = \(boot.hiddenSectors), а раздел начинается с \(entry.first) (будет исправлено)")
        }
        let vol: NTFSVolume
        do { vol = try NTFSVolume(dev: dev, startLBA: entry.first) } catch {
            return NTFSReport(boot: boot, problems: problems + ["не удалось разобрать $MFT: \(error)"], lines: lines)
        }
        for (label, res) in [("Dirty bit ", vol.checkDirty()), ("$LogFile  ", vol.checkLogFile()), ("Гибернация", vol.checkHibernation())] {
            switch res {
            case .ok(let s): lines.append("✓ \(label): \(s)")
            case .bad(let s): lines.append("✗ \(label): \(s)"); problems.append(s)
            case .unknown(let s): lines.append("? \(label): не удалось проверить — \(s)"); problems.append("\(label.trimmingCharacters(in: .whitespaces)): не удалось проверить (\(s))")
            }
        }
        return NTFSReport(boot: boot, problems: problems, lines: lines)
    }
}
