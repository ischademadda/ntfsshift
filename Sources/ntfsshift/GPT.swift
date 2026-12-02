import Foundation

struct GPTEntry {
    let slot: Int            // 0-based индекс в массиве записей; в macOS это diskNs(slot+1)
    var number: Int { slot + 1 }
    let type: GUID
    let unique: GUID
    let first: UInt64
    let last: UInt64
    let attrs: UInt64
    let name: String
    var sectors: UInt64 { last - first + 1 }

    var typeName: String {
        switch type.string {
        case "C12A7328-F81F-11D2-BA4B-00A0C93EC93B": return "EFI System"
        case "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7": return "Microsoft Basic Data"
        case "E3C9E316-0B5C-4DB8-817D-F92DF00215AE": return "Microsoft Reserved (MSR)"
        case "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC": return "Windows Recovery"
        case "0FC63DAF-8483-4772-8E79-3D69D8477DE4": return "Linux filesystem"
        case "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F": return "Linux swap"
        case "7C3457EF-0000-11AA-AA11-00306543ECAC": return "Apple APFS"
        case "48465300-0000-11AA-AA11-00306543ECAC": return "Apple HFS+"
        default: return type.string
        }
    }
    var isBasicData: Bool { type.string == "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7" }
}

/// GUID Partition Table: основная (LBA 1) и резервная (последний LBA) копии.
final class GPT {
    let ss: Int
    private(set) var primaryHeader: [UInt8]
    private(set) var backupHeader: [UInt8]
    private(set) var entriesArea: [UInt8]       // целые секторы массива записей
    let headerSize: Int
    let numEntries: Int
    let entrySize: Int
    let primaryEntriesLBA: UInt64
    let backupEntriesLBA: UInt64
    let backupLBA: UInt64
    let firstUsable: UInt64
    let lastUsable: UInt64
    let diskGUID: GUID
    var warnings: [String] = []

    private var entriesBytes: Int { numEntries * entrySize }
    var entriesSectors: Int { (entriesBytes + ss - 1) / ss }

    init(_ dev: Device) throws {
        ss = dev.sectorSize
        let mbr = try dev.readSectors(0, 1)
        if mbr.u16(510) != 0xAA55 { warnings.append("защитный MBR без сигнатуры 55AA") }

        let h = try dev.readSectors(1, 1)
        guard h.ascii(0, 8) == "EFI PART" else { throw ShiftError("на диске нет GPT (LBA 1 без сигнатуры EFI PART)") }
        guard GPT.headerCRCValid(h) else { throw ShiftError("CRC заголовка основной GPT неверна — диск повреждён, отказ") }
        headerSize = Int(h.u32(0x0C))
        guard h.u64(0x18) == 1 else { throw ShiftError("основной заголовок GPT указывает на чужой LBA") }
        backupLBA = h.u64(0x20)
        firstUsable = h.u64(0x28)
        lastUsable = h.u64(0x30)
        diskGUID = GUID(h[0x38..<0x48])
        primaryEntriesLBA = h.u64(0x48)
        numEntries = Int(h.u32(0x50))
        entrySize = Int(h.u32(0x54))
        guard entrySize >= 128, entrySize % 8 == 0, numEntries > 0, numEntries * entrySize <= 4 << 20 else {
            throw ShiftError("нестандартные параметры массива записей GPT (\(numEntries) × \(entrySize))")
        }
        let areaSectors = (numEntries * entrySize + ss - 1) / ss
        let area = try dev.readSectors(primaryEntriesLBA, areaSectors)
        guard CRC32.of(area[0..<(numEntries * entrySize)]) == h.u32(0x58) else {
            throw ShiftError("CRC массива записей основной GPT неверна — отказ")
        }

        guard backupLBA < dev.sectorCount else { throw ShiftError("резервная GPT за пределами диска (LBA \(backupLBA))") }
        if backupLBA != dev.sectorCount - 1 {
            warnings.append("резервная GPT не на последнем секторе диска (LBA \(backupLBA) из \(dev.sectorCount - 1))")
        }
        let bh = try dev.readSectors(backupLBA, 1)
        guard bh.ascii(0, 8) == "EFI PART", GPT.headerCRCValid(bh), bh.u64(0x18) == backupLBA, bh.u64(0x20) == 1 else {
            throw ShiftError("резервная GPT повреждена. Сначала восстановите её (например, gdisk → r → d → w), затем повторите")
        }
        backupEntriesLBA = bh.u64(0x48)
        guard Int(bh.u32(0x50)) == numEntries, Int(bh.u32(0x54)) == entrySize else {
            throw ShiftError("основная и резервная GPT различаются по формату — отказ")
        }
        let barea = try dev.readSectors(backupEntriesLBA, areaSectors)
        guard CRC32.of(barea[0..<(numEntries * entrySize)]) == bh.u32(0x58) else {
            throw ShiftError("CRC массива записей резервной GPT неверна — отказ")
        }
        guard Array(barea[0..<(numEntries * entrySize)]) == Array(area[0..<(numEntries * entrySize)]) else {
            throw ShiftError("основная и резервная таблицы разделов различаются — отказ")
        }
        primaryHeader = h
        backupHeader = bh
        entriesArea = area
    }

    static func headerCRCValid(_ h: [UInt8]) -> Bool {
        let size = Int(h.u32(0x0C))
        guard size >= 92, size <= h.count else { return false }
        var tmp = Array(h[0..<size])
        tmp.put32(0x10, 0)
        return CRC32.of(tmp) == h.u32(0x10)
    }

    var entries: [GPTEntry] {
        var out: [GPTEntry] = []
        for i in 0..<numEntries {
            let o = i * entrySize
            let e = Array(entriesArea[o..<(o + entrySize)])
            let type = GUID(e[0..<16])
            if type.isZero { continue }
            var nameChars = 0
            while nameChars < 36 && e.u16(56 + 2 * nameChars) != 0 { nameChars += 1 }
            out.append(GPTEntry(slot: i, type: type, unique: GUID(e[16..<32]),
                                first: e.u64(32), last: e.u64(40), attrs: e.u64(48),
                                name: e.utf16le(56, chars: nameChars)))
        }
        return out
    }

    /// Меняет только начальный и конечный LBA записи. GUID, тип, атрибуты и имя остаются прежними.
    func setRange(slot: Int, first: UInt64, last: UInt64) {
        let o = slot * entrySize
        entriesArea.put64(o + 32, first)
        entriesArea.put64(o + 40, last)
    }

    private static func finalize(_ header: [UInt8], entriesCRC: UInt32) -> [UInt8] {
        var h = header
        let size = Int(h.u32(0x0C))
        h.put32(0x58, entriesCRC)
        h.put32(0x10, 0)
        h.put32(0x10, CRC32.of(h[0..<size]))
        return h
    }

    /// Пишет сначала резервную копию, затем основную (каждую — записи, потом заголовок).
    func write(_ dev: Device) throws {
        let crc = CRC32.of(entriesArea[0..<entriesBytes])
        backupHeader = GPT.finalize(backupHeader, entriesCRC: crc)
        primaryHeader = GPT.finalize(primaryHeader, entriesCRC: crc)
        try dev.writeSectors(backupEntriesLBA, entriesArea)
        try dev.writeSectors(backupLBA, backupHeader)
        try dev.sync()
        try dev.writeSectors(primaryEntriesLBA, entriesArea)
        try dev.writeSectors(1, primaryHeader)
        try dev.sync()
    }
}
