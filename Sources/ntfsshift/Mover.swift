import Foundation
import CryptoKit

var stopRequested: Int32 = 0

struct MovePlan {
    let entry: GPTEntry
    let newStart: UInt64
    let prevLabel: String
    let sectorSize: Int
    var oldStart: UInt64 { entry.first }
    var shiftSectors: UInt64 { oldStart - newStart }
    var shiftBytes: UInt64 { shiftSectors * UInt64(sectorSize) }
    var newLast: UInt64 { newStart + entry.sectors - 1 }
    var bytes: UInt64 { entry.sectors * UInt64(sectorSize) }

    static func alignSectors(_ ss: Int) -> UInt64 { UInt64(max(1, (1 << 20) / ss)) }

    static func compute(gpt: GPT, entry: GPTEntry, toLBA: UInt64?) throws -> MovePlan {
        let align = alignSectors(gpt.ss)
        let others = gpt.entries.filter { $0.slot != entry.slot }
        let prev = others.filter { $0.last < entry.first }.max { $0.last < $1.last }
        let prevEnd = prev?.last ?? (gpt.firstUsable - 1)
        let newStart = toLBA ?? ((prevEnd + 1 + align - 1) / align * align)
        let label = prev.map { "s\($0.number) (\($0.typeName))" } ?? "начала области данных GPT"
        guard newStart % align == 0 else {
            throw ShiftError("новое начало LBA \(newStart) не кратно 1 MiB (\(align) секторов)")
        }
        guard newStart >= gpt.firstUsable else { throw ShiftError("LBA \(newStart) раньше первого доступного (\(gpt.firstUsable))") }
        guard newStart < entry.first else {
            throw ShiftError("раздел s\(entry.number) уже прижат влево: слева нет свободного места, кратного 1 MiB")
        }
        let plan = MovePlan(entry: entry, newStart: newStart, prevLabel: label, sectorSize: gpt.ss)
        for o in others where !(o.last < newStart || o.first > plan.newLast) {
            throw ShiftError("новое положение пересекается с разделом s\(o.number) (\(o.typeName))")
        }
        guard plan.shiftBytes >= 1 << 20 else { throw ShiftError("сдвиг меньше 1 MiB — нечего делать") }
        return plan
    }
}

struct MoveState: Codable {
    var version = 1
    var diskGUID: String
    var partGUID: String
    var slot: Int
    var sectorSize: Int
    var oldStart: UInt64
    var newStart: UInt64
    var sectors: UInt64
    var chunkBytes: Int
    var checkpointBytes: UInt64
    var copiedBytes: UInt64
    var phase: String              // copy → bootsector → gpt → done
    var ntfsSerial: String
    var firstChunkSHA256: String
    var verify: Bool
    var started: String
    var updated: String

    static func load(_ path: String) throws -> MoveState? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(MoveState.self, from: data)
    }

    /// Атомарная и надёжная запись: tmp → fsync → rename → fsync каталога.
    func save(_ path: String) throws {
        var s = self
        s.updated = isoNow()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(s)
        let tmp = path + ".tmp"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw ShiftError("не удалось записать файл состояния \(tmp): \(errnoString())") }
        let ok = data.withUnsafeBytes { write(fd, $0.baseAddress!, data.count) } == data.count
        let synced = fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0
        close(fd)
        guard ok, synced else { throw ShiftError("ошибка записи файла состояния \(tmp)") }
        guard rename(tmp, path) == 0 else { throw ShiftError("rename \(tmp): \(errnoString())") }
        let dir = (path as NSString).deletingLastPathComponent
        let dfd = open(dir.isEmpty ? "." : dir, O_RDONLY)
        if dfd >= 0 { _ = fsync(dfd); close(dfd) }
    }
}

final class Mover {
    let dev: Device
    var st: MoveState
    let statePath: String

    init(dev: Device, state: MoveState, statePath: String) {
        self.dev = dev
        st = state
        self.statePath = statePath
    }

    /// Размер блока копирования и шаг контрольной точки так, чтобы
    /// (шаг + блок) ≤ сдвиг: тогда после любого обрыва исходные данные
    /// с последней контрольной точки ещё не затёрты и копирование можно продолжить.
    static func copyParams(shiftBytes: UInt64, sectorSize: Int) -> (chunk: Int, checkpoint: UInt64) {
        let unit = UInt64(max(4096, sectorSize))
        var chunk = min(UInt64(32 << 20), shiftBytes / 2) / unit * unit
        chunk = max(chunk, unit)
        var ckpt = min(UInt64(1 << 30), shiftBytes - chunk) / chunk * chunk
        ckpt = max(ckpt, chunk)
        return (Int(chunk), ckpt)
    }

    static func sha256(_ p: UnsafeRawPointer, _ n: Int) -> String {
        SHA256.hash(data: UnsafeRawBufferPointer(start: p, count: n)).map { String(format: "%02x", $0) }.joined()
    }

    var ss: UInt64 { UInt64(st.sectorSize) }
    var total: UInt64 { st.sectors * ss }

    func checkResumeConsistency() throws {
        let n = Int(min(UInt64(st.chunkBytes), total))
        let buf = AlignedBuffer(n)
        let fromDest = st.copiedBytes >= UInt64(n)
        let off = (fromDest ? st.newStart : st.oldStart) * ss
        try dev.read(into: buf.ptr, count: n, offset: off)
        guard Mover.sha256(buf.ptr, n) == st.firstChunkSHA256 else {
            throw ShiftError("контрольная сумма первого блока не совпадает с файлом состояния — это другой диск или данные изменились. Продолжение небезопасно")
        }
    }

    func run() throws {
        if st.phase == "copy" { try copyPhase(); st.phase = "bootsector"; try st.save(statePath) }
        if st.phase == "bootsector" { try bootSectorPhase(); st.phase = "gpt"; try st.save(statePath) }
        if st.phase == "gpt" { try gptPhase(); st.phase = "done"; try st.save(statePath) }
    }

    // MARK: копирование

    private func testHook(_ pos: UInt64, _ n: Int, _ buf: UnsafeMutableRawPointer) throws {
        guard dev.isImage, let s = ProcessInfo.processInfo.environment["NTFSSHIFT_TEST_CRASH_AT"], let at = UInt64(s),
              at >= pos, at < pos + UInt64(n) else { return }
        let mode = ProcessInfo.processInfo.environment["NTFSSHIFT_TEST_CRASH_MODE"] ?? "before"
        let dst = st.newStart * ss + pos
        switch mode {
        case "after":
            try dev.write(from: buf, count: n, offset: dst)
        case "torn":
            let garbage = AlignedBuffer(n / 2)
            memset(garbage.ptr, 0xEE, n / 2)
            try dev.write(from: garbage.ptr, count: n / 2, offset: dst)
        default: break
        }
        eprint("\n[test] имитация сбоя (\(mode)) на позиции \(pos)")
        _exit(99)
    }

    private func readRetrying(_ buf: UnsafeMutableRawPointer, _ n: Int, _ off: UInt64) throws {
        var attempt = 0
        while true {
            do { try dev.read(into: buf, count: n, offset: off); return } catch {
                attempt += 1
                if attempt >= 3 { throw error }
                eprint("\n⚠︎ \(error) — повтор \(attempt)/2")
                sleep(1)
            }
        }
    }

    private func copyPhase() throws {
        let src = st.oldStart * ss, dst = st.newStart * ss
        let chunk = st.chunkBytes
        let buf = AlignedBuffer(chunk), vbuf = AlignedBuffer(chunk)
        var pos = st.copiedBytes
        var lastCkpt = pos
        let t0 = Date()
        let startPos = pos
        var lastPrint = Date.distantPast
        print("Копирование: \(fmtSize(total)), блок \(chunk >> 10) КиБ, контрольная точка каждые \(fmtSize(st.checkpointBytes))\(st.verify ? ", с проверкой чтением" : "")")
        if pos > 0 { print("Продолжаю с \(fmtSize(pos)) (\(String(format: "%.1f", Double(pos) * 100 / Double(total)))%)") }

        while pos < total {
            if stopRequested != 0 {
                try dev.sync()
                st.copiedBytes = pos
                try st.save(statePath)
                print("\nОстановлено на \(fmtSize(pos)). Состояние сохранено, повторный запуск той же команды продолжит перенос.")
                throw PausedError()
            }
            let n = Int(min(UInt64(chunk), total - pos))
            try readRetrying(buf.ptr, n, src + pos)
            try testHook(pos, n, buf.ptr)
            try dev.write(from: buf.ptr, count: n, offset: dst + pos)
            if st.verify {
                try readRetrying(vbuf.ptr, n, dst + pos)
                if memcmp(buf.ptr, vbuf.ptr, n) != 0 {
                    eprint("\n⚠︎ несовпадение при проверке на \(dst + pos), перезапись блока")
                    try dev.write(from: buf.ptr, count: n, offset: dst + pos)
                    try dev.sync()
                    try readRetrying(vbuf.ptr, n, dst + pos)
                    guard memcmp(buf.ptr, vbuf.ptr, n) == 0 else {
                        throw ShiftError("данные не совпадают после повторной записи на смещении \(dst + pos) — накопитель неисправен. Перенос остановлен, состояние на последней контрольной точке")
                    }
                }
            }
            pos += UInt64(n)
            if pos - lastCkpt >= st.checkpointBytes || pos == total {
                try dev.sync()
                st.copiedBytes = pos
                try st.save(statePath)
                lastCkpt = pos
            }
            if Date().timeIntervalSince(lastPrint) > 0.5 || pos == total {
                lastPrint = Date()
                let el = Date().timeIntervalSince(t0)
                let speed = el > 0 ? Double(pos - startPos) / el : 0
                let eta = speed > 0 ? Double(total - pos) / speed : .infinity
                let line = String(format: "\r  %5.1f%%  %@ / %@  %.0f МБ/с  осталось ~%@   ",
                                  Double(pos) * 100 / Double(total), fmtSize(pos), fmtSize(total), speed / 1e6, fmtDuration(eta))
                FileHandle.standardOutput.write(line.data(using: .utf8)!)
            }
        }
        print("\nДанные перенесены за \(fmtDuration(Date().timeIntervalSince(t0))).")
    }

    // MARK: загрузочный сектор

    private func bootSectorPhase() throws {
        let primary = try dev.readSectors(st.newStart, 1)
        let boot = NTFSBoot(Array(primary.prefix(512)))
        guard boot.isNTFS, boot.serialString == st.ntfsSerial else {
            throw ShiftError("на новом месте нет ожидаемого VBR NTFS (серийный \(st.ntfsSerial)) — остановка")
        }
        var locations: [UInt64] = [st.newStart]
        let end = st.newStart + st.sectors
        for cand in [st.newStart + boot.totalSectors, end - 1] where cand < end && !locations.contains(cand) {
            let s = NTFSBoot(Array(try dev.readSectors(cand, 1).prefix(512)))
            if s.isNTFS && s.serialString == st.ntfsSerial { locations.append(cand) }
        }
        guard st.newStart <= UInt64(UInt32.max) else {
            print("⚠︎ начало раздела > 2^32 секторов — поле hidden sectors оставлено без изменений")
            return
        }
        for lba in locations {
            var s = try dev.readSectors(lba, 1)
            s.put32(0x1C, UInt32(st.newStart))
            try dev.writeSectors(lba, s)
        }
        try dev.sync()
        print("VBR: hidden sectors = \(st.newStart) (основной\(locations.count > 1 ? " и резервный" : "") загрузочный сектор)")
    }

    // MARK: GPT

    private func gptPhase() throws {
        let gpt = try GPT(dev)
        guard gpt.diskGUID.string == st.diskGUID,
              let e = gpt.entries.first(where: { $0.unique.string == st.partGUID }) else {
            throw ShiftError("в GPT не найден раздел \(st.partGUID)")
        }
        let newLast = st.newStart + st.sectors - 1
        if e.first == st.newStart && e.last == newLast { print("GPT уже обновлена."); return }
        guard e.first == st.oldStart, e.sectors == st.sectors else {
            throw ShiftError("запись GPT раздела неожиданно изменилась (LBA \(e.first)…\(e.last)) — остановка")
        }
        gpt.setRange(slot: e.slot, first: st.newStart, last: newLast)
        try gpt.write(dev)
        let check = try GPT(dev)
        guard let e2 = check.entries.first(where: { $0.unique.string == st.partGUID }),
              e2.first == st.newStart, e2.last == newLast else {
            throw ShiftError("после записи GPT проверка не прошла")
        }
        print("GPT: основная и резервная таблицы обновлены, GUID раздела сохранён (\(st.partGUID)).")
    }
}
