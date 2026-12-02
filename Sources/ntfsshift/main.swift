import Foundation

let usage = """
ntfsshift — сдвиг раздела NTFS влево на GPT-диске (macOS)

  ntfsshift info   <disk4 | образ.img>
        разметка в физическом порядке, свободные области, проверки NTFS
  ntfsshift plan   <disk4s2 | образ.img --part N> [--to-lba LBA]
        что будет сделано (без записи на диск)
  ntfsshift move   <disk4s2 | образ.img --part N> [--to-lba LBA] [--no-verify] [--state FILE]
        перенос; при обрыве та же команда продолжит с контрольной точки
  ntfsshift status [--state FILE]

Раздел сдвигается целиком (размер, GUID, тип, атрибуты не меняются) вплотную
к предыдущему разделу с выравниванием 1 MiB. Освободившееся место оказывается
справа от раздела — расширьте том штатно в Windows («Расширить том»).

Для работы с реальным диском нужен sudo. Опции для образов: --sector-size 512|4096.
"""

// MARK: аргументы

struct Options {
    var positional: [String] = []
    var part: Int?
    var toLBA: UInt64?
    var statePath: String?
    var verify = true
    var sectorSize = 512
    var allowInternal = false
}

func parseOptions(_ args: [String]) throws -> Options {
    var o = Options()
    var i = 0
    func value() throws -> String {
        i += 1
        guard i < args.count else { throw ShiftError("опции \(args[i - 1]) нужно значение") }
        return args[i]
    }
    while i < args.count {
        let a = args[i]
        switch a {
        case "--part": guard let v = Int(try value()) else { throw ShiftError("--part: ожидается число") }; o.part = v
        case "--to-lba": guard let v = UInt64(try value()) else { throw ShiftError("--to-lba: ожидается число") }; o.toLBA = v
        case "--state": o.statePath = try value()
        case "--no-verify": o.verify = false
        case "--sector-size": guard let v = Int(try value()), [512, 4096].contains(v) else { throw ShiftError("--sector-size: 512 или 4096") }; o.sectorSize = v
        case "--allow-internal": o.allowInternal = true
        case "-h", "--help": print(usage); exit(0)
        default:
            if a.hasPrefix("--") { throw ShiftError("неизвестная опция \(a)") }
            o.positional.append(a)
        }
        i += 1
    }
    return o
}

/// "disk4s2" → ("disk4", 2); образ → (путь, --part)
func splitTarget(_ s: String, part: Int?) -> (device: String, part: Int?) {
    let pattern = #"^(?:/dev/)?r?(disk[0-9]+)s([0-9]+)$"#
    if let re = try? NSRegularExpression(pattern: pattern),
       let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
       let r1 = Range(m.range(at: 1), in: s), let r2 = Range(m.range(at: 2), in: s) {
        return (String(s[r1]), Int(s[r2]))
    }
    return (s, part)
}

// MARK: вывод

func printDeviceHeader(_ dev: Device, _ guardDA: DiskGuard?) {
    var title = dev.isImage ? "образ \(dev.openedPath)" : "/dev/\(dev.bsdWhole!)"
    if let g = guardDA, let w = dev.bsdWhole {
        let m = g.model(w)
        if !m.isEmpty { title += " — \(m)" }
    }
    print("Диск: \(title)")
    print("      \(fmtSizeBoth(dev.sizeBytes)), сектор \(dev.sectorSize) Б, \(fmtNum(dev.sectorCount)) секторов")
}

func printLayout(_ gpt: GPT, _ dev: Device, highlight: Int? = nil) {
    let ss = UInt64(dev.sectorSize)
    let align = MovePlan.alignSectors(dev.sectorSize)
    print("GPT: GUID диска \(gpt.diskGUID.string), основная и резервная копии согласованы ✓")
    for w in gpt.warnings { print("  ⚠︎ \(w)") }
    print("")
    print("      #   начало LBA      конец LBA       размер      тип")
    var cursor = gpt.firstUsable
    func pad(_ s: String, _ w: Int) -> String { String(repeating: " ", count: max(0, w - s.count)) + s }
    func row(_ mark: String, _ id: String, _ a: UInt64, _ b: UInt64, _ type: String) {
        let idc = id + String(repeating: " ", count: max(0, 3 - id.count))
        print("  \(mark) \(idc) \(pad(fmtNum(a), 15)) \(pad(fmtNum(b), 15)) \(pad(fmtSize((b - a + 1) * ss), 10))    \(type)")
    }
    func free(_ a: UInt64, _ b: UInt64) {
        guard b >= a, (b - a + 1) >= align else { return }
        row(" ", "", a, b, "(свободно)")
    }
    for e in gpt.entries.sorted(by: { $0.first < $1.first }) {
        if e.first > cursor { free(cursor, e.first - 1) }
        let mark = highlight == e.number ? "▶" : " "
        let aligned = e.first % align == 0 ? "" : "  ⚠︎ не выровнен на 1 MiB"
        row(mark, "s\(e.number)", e.first, e.last, e.typeName + aligned)
        print("           GUID \(e.unique.string)\(e.name.isEmpty ? "" : "  «\(e.name)»")")
        cursor = max(cursor, e.last + 1)
    }
    if gpt.lastUsable >= cursor { free(cursor, gpt.lastUsable) }
    print("")
}

func findEntry(_ gpt: GPT, number: Int?) throws -> GPTEntry {
    guard let n = number else { throw ShiftError("укажите раздел: disk4s2 или --part N для образа") }
    guard let e = gpt.entries.first(where: { $0.number == n }) else { throw ShiftError("раздела s\(n) нет в GPT") }
    return e
}

/// Сверка: раздел, который macOS называет diskNsM, — это та же запись GPT (по GUID).
func crossCheck(_ guardDA: DiskGuard?, _ dev: Device, _ e: GPTEntry) throws {
    guard let g = guardDA, let w = dev.bsdWhole else { return }
    let bsd = "\(w)s\(e.number)"
    guard let uuid = g.partitionUUID(bsd) else { print("⚠︎ macOS не сообщил GUID для \(bsd) — сверка пропущена"); return }
    guard uuid == e.unique.string else {
        throw ShiftError("GUID \(bsd) по данным macOS (\(uuid)) не совпадает с записью GPT s\(e.number) (\(e.unique.string)) — отказ")
    }
}

func printPlan(_ p: MovePlan, verify: Bool) {
    let ss = UInt64(p.sectorSize)
    let e = p.entry
    print("План переноса s\(e.number) (\(e.typeName), \(fmtSize(p.bytes))), GUID \(e.unique.string)")
    print("  сейчас : LBA \(fmtNum(p.oldStart)) … \(fmtNum(e.last))")
    print("  станет : LBA \(fmtNum(p.newStart)) … \(fmtNum(p.newLast))   (вплотную к \(p.prevLabel), кратно 1 MiB ✓)")
    print("  сдвиг влево: \(fmtSizeBoth(p.shiftBytes)) = \(fmtNum(p.shiftSectors)) секторов")
    print("  после переноса справа от раздела освободится \(fmtSize(p.shiftBytes)) (LBA \(fmtNum(p.newLast + 1)) … \(fmtNum(e.last)))")
    let (chunk, ckpt) = Mover.copyParams(shiftBytes: p.shiftBytes, sectorSize: p.sectorSize)
    print("  копирование от начала к концу блоками по \(chunk >> 20) МиБ, контрольная точка каждые \(fmtSize(ckpt))")
    let passes = verify ? 3.0 : 2.0
    let est = Double(p.bytes) * passes / 400e6
    print("  оценка времени: ~\(fmtDuration(est)) при ~400 МБ/с\(verify ? " (чтение + запись + проверка)" : "")")
    _ = ss
}

func backupMetadata(_ dev: Device, _ gpt: GPT, _ e: GPTEntry, dir: String) throws {
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let primary = try dev.readSectors(0, Int(gpt.primaryEntriesLBA) + gpt.entriesSectors)
    let backup = try dev.readSectors(gpt.backupEntriesLBA, Int(gpt.backupLBA - gpt.backupEntriesLBA) + 1)
    let vbrCount = max(1, 8192 / dev.sectorSize)
    let vbr = try dev.readSectors(e.first, vbrCount)
    try Data(primary).write(to: URL(fileURLWithPath: dir + "/gpt-primary-lba0.bin"))
    try Data(backup).write(to: URL(fileURLWithPath: dir + "/gpt-backup-lba\(gpt.backupEntriesLBA).bin"))
    try Data(vbr).write(to: URL(fileURLWithPath: dir + "/ntfs-boot-lba\(e.first).bin"))
    let info = """
    ntfsshift backup \(isoNow())
    disk: \(dev.displayName), sector \(dev.sectorSize), sectors \(dev.sectorCount), GPT disk GUID \(gpt.diskGUID.string)
    partition s\(e.number) GUID \(e.unique.string) type \(e.type.string) LBA \(e.first)..\(e.last)
    gpt-primary-lba0.bin   -> записать с LBA 0
    gpt-backup-lba\(gpt.backupEntriesLBA).bin -> записать с LBA \(gpt.backupEntriesLBA)
    ntfs-boot-lba\(e.first).bin -> исходный $Boot раздела (с LBA \(e.first))

    """
    try info.write(toFile: dir + "/info.txt", atomically: true, encoding: .utf8)
}

func readConfirmation(_ expected: String) -> Bool {
    print("Для подтверждения введите «\(expected)»: ", terminator: "")
    fflush(stdout)
    guard let line = readLine() else { return false }
    return line.trimmingCharacters(in: .whitespaces) == expected
}

func installSignalHandlers() {
    for sig in [SIGINT, SIGTERM, SIGHUP] {
        signal(sig) { _ in
            if stopRequested != 0 { return }
            stopRequested = 1
            let msg = "\n⏸  Остановка после текущего блока…\n"
            _ = msg.withCString { write(2, $0, strlen($0)) }
        }
    }
}

// MARK: команды

func cmdInfo(_ o: Options) throws {
    guard let t = o.positional.first else { throw ShiftError("укажите диск: ntfsshift info disk4") }
    let (devName, part) = splitTarget(t, part: o.part)
    let dev = try Device(target: devName, writable: false, imageSectorSize: o.sectorSize)
    let guardDA = dev.isImage ? nil : try DiskGuard()
    printDeviceHeader(dev, guardDA)
    let gpt = try GPT(dev)
    printLayout(gpt, dev, highlight: part)
    for e in gpt.entries.sorted(by: { $0.first < $1.first }) where e.isBasicData {
        print("s\(e.number): проверка NTFS…")
        let r = NTFSReport.analyze(dev: dev, entry: e)
        for l in r.lines { print("    \(l)") }
        for p in r.problems where !r.lines.contains(where: { $0.contains(p) }) { print("    ✗ \(p)") }
    }
}

func cmdPlan(_ o: Options) throws {
    guard let t = o.positional.first else { throw ShiftError("укажите раздел: ntfsshift plan disk4s2") }
    let (devName, part) = splitTarget(t, part: o.part)
    let dev = try Device(target: devName, writable: false, imageSectorSize: o.sectorSize)
    let guardDA = dev.isImage ? nil : try DiskGuard()
    printDeviceHeader(dev, guardDA)
    let gpt = try GPT(dev)
    let e = try findEntry(gpt, number: part)
    try crossCheck(guardDA, dev, e)
    printLayout(gpt, dev, highlight: e.number)
    let plan = try MovePlan.compute(gpt: gpt, entry: e, toLBA: o.toLBA)
    printPlan(plan, verify: o.verify)
    print("\nПроверки тома:")
    let r = NTFSReport.analyze(dev: dev, entry: e)
    for l in r.lines { print("  \(l)") }
    if r.canMove {
        print("\nГотово к переносу: sudo ntfsshift move \(dev.isImage ? "\(devName) --part \(e.number)" : "\(devName)s\(e.number)")")
    } else {
        print("\nПеренос будет отклонён:")
        for p in r.problems { print("  ✗ \(p)") }
    }
}

func cmdStatus(_ o: Options) throws {
    let path: String
    if let p = o.statePath { path = p } else {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: ".")) ?? []
        guard let f = files.filter({ $0.hasPrefix("ntfsshift-state-") && $0.hasSuffix(".json") }).sorted().first else {
            print("Файлов состояния в текущем каталоге нет."); return
        }
        path = f
    }
    guard let s = try MoveState.load(path) else { print("Нет файла \(path)"); return }
    let total = s.sectors * UInt64(s.sectorSize)
    print("Состояние: \(path)")
    print("  раздел \(s.partGUID) (запись s\(s.slot + 1)), LBA \(s.oldStart) → \(s.newStart)")
    print("  фаза: \(s.phase), скопировано \(fmtSize(s.copiedBytes)) из \(fmtSize(total)) (\(String(format: "%.1f", Double(s.copiedBytes) * 100 / Double(total)))%)")
    print("  начато \(s.started), обновлено \(s.updated)")
}

func cmdMove(_ o: Options) throws {
    guard let t = o.positional.first else { throw ShiftError("укажите раздел: ntfsshift move disk4s2") }
    let (devName, part) = splitTarget(t, part: o.part)

    // 1. Читаем GPT, пока тома ещё смонтированы (только чтение), чтобы определить раздел.
    var guardDA: DiskGuard? = nil
    let partGUID: String
    let whole: String?
    var otherParts: [Int] = []
    do {
        let ro = try Device(target: devName, writable: false, imageSectorSize: o.sectorSize)
        whole = ro.bsdWhole
        if !ro.isImage {
            let g = try DiskGuard()
            guardDA = g
            if ro.bsdWhole == "disk0" { throw ShiftError("disk0 — системный диск Mac, отказ") }
            if g.isInternal(ro.bsdWhole!) == true && !o.allowInternal {
                throw ShiftError("\(ro.bsdWhole!) — внутренний диск. Утилита работает только с внешними дисками")
            }
        }
        printDeviceHeader(ro, guardDA)
        let gpt = try GPT(ro)
        let e = try findEntry(gpt, number: part)
        try crossCheck(guardDA, ro, e)
        partGUID = e.unique.string
        otherParts = gpt.entries.map { $0.number }
    }
    let statePath = o.statePath ?? "./ntfsshift-state-\(partGUID).json"
    let existing = try MoveState.load(statePath)
    if let s = existing, s.phase == "done" {
        print("Перенос раздела \(partGUID) уже завершён (\(statePath)). Нечего делать.")
        return
    }

    // 2. Блокируем автомонтирование и размонтируем все тома диска.
    var unmounted = false
    if let g = guardDA, let w = whole {
        g.blockMounts(whole: w)
        print("Размонтирую тома \(w)…")
        try g.unmountAll(whole: w, partitions: otherParts)
        unmounted = true
    }

    var outcome: Error? = nil
    do {
        try performMove(o, devName: devName, part: part, partGUID: partGUID, statePath: statePath, existing: existing, guardDA: guardDA)
    } catch { outcome = error }

    if unmounted, let w = whole {
        guardDA?.allowSleep()
        DiskGuard.eject(whole: w)
    }
    if let e = outcome { throw e }
}

func performMove(_ o: Options, devName: String, part: Int?, partGUID: String, statePath: String,
                 existing: MoveState?, guardDA: DiskGuard?) throws {
    let dev = try Device(target: devName, writable: true, imageSectorSize: o.sectorSize)
    let gpt = try GPT(dev)
    guard let e = gpt.entries.first(where: { $0.unique.string == partGUID }) else { throw ShiftError("раздел исчез из GPT") }
    let mover: Mover

    if var s = existing {
        // Продолжение после обрыва.
        guard s.diskGUID == gpt.diskGUID.string, s.sectorSize == dev.sectorSize, s.slot == e.slot else {
            throw ShiftError("файл состояния \(statePath) относится к другому диску")
        }
        print("\nНайден незавершённый перенос (\(statePath)):")
        print("  LBA \(fmtNum(s.oldStart)) → \(fmtNum(s.newStart)), фаза «\(s.phase)», скопировано \(fmtSize(s.copiedBytes)) из \(fmtSize(s.sectors * UInt64(s.sectorSize)))")
        if s.phase == "copy" {
            guard e.first == s.oldStart, e.sectors == s.sectors else {
                throw ShiftError("GPT не соответствует файлу состояния (LBA \(e.first)) — продолжение невозможно")
            }
        }
        if o.verify != s.verify { s.verify = o.verify }
        mover = Mover(dev: dev, state: s, statePath: statePath)
        if s.phase == "copy" { try mover.checkResumeConsistency() }
        print("Контрольная сумма первого блока совпадает ✓")
        guard readConfirmation("продолжить") else { print("Отменено."); return }
    } else {
        print("")
        printLayout(gpt, dev, highlight: e.number)
        let plan = try MovePlan.compute(gpt: gpt, entry: e, toLBA: o.toLBA)
        printPlan(plan, verify: o.verify)
        print("\nПроверки тома (на размонтированном диске):")
        let r = NTFSReport.analyze(dev: dev, entry: e)
        for l in r.lines { print("  \(l)") }
        guard r.canMove, let boot = r.boot else {
            print("\nОтказ:")
            for p in r.problems { print("  ✗ \(p)") }
            print("\nЗагрузите Windows, отключите быстрый запуск (powercfg /h off), при необходимости выполните chkdsk и завершите работу полностью (shutdown /s /t 0).")
            throw ShiftError("проверки тома не пройдены")
        }
        print("""

        ВНИМАНИЕ: операцию нельзя прервать отключением диска без последствий для данных
        раздела — при сбое запустите ту же команду снова, она продолжит с контрольной точки.
        Не подключайте диск к Windows, пока перенос не завершён. Ноутбук держите на зарядке,
        крышку не закрывайте.
        """)
        let expected = dev.isImage ? "yes" : "\(devName)s\(e.number)"
        guard readConfirmation(expected) else { print("Отменено."); return }

        let backupDir = "./ntfsshift-backup-\(partGUID)"
        try backupMetadata(dev, gpt, e, dir: backupDir)
        print("Метаданные (GPT, $Boot) сохранены в \(backupDir)/")

        let (chunk, ckpt) = Mover.copyParams(shiftBytes: plan.shiftBytes, sectorSize: dev.sectorSize)
        let n = Int(min(UInt64(chunk), plan.bytes))
        let buf = AlignedBuffer(n)
        try dev.read(into: buf.ptr, count: n, offset: plan.oldStart * UInt64(dev.sectorSize))
        let s = MoveState(diskGUID: gpt.diskGUID.string, partGUID: partGUID, slot: e.slot, sectorSize: dev.sectorSize,
                          oldStart: plan.oldStart, newStart: plan.newStart, sectors: e.sectors,
                          chunkBytes: chunk, checkpointBytes: ckpt, copiedBytes: 0, phase: "copy",
                          ntfsSerial: boot.serialString, firstChunkSHA256: Mover.sha256(buf.ptr, n),
                          verify: o.verify, started: isoNow(), updated: isoNow())
        try s.save(statePath)
        print("Файл состояния: \(statePath)")
        mover = Mover(dev: dev, state: s, statePath: statePath)
    }

    installSignalHandlers()
    guardDA?.preventSleep()
    try mover.run()

    // Итоговая проверка.
    let final = try GPT(dev)
    guard let fe = final.entries.first(where: { $0.unique.string == partGUID }) else { throw ShiftError("итоговая проверка: раздел не найден") }
    let vol = try NTFSVolume(dev: dev, startLBA: fe.first)
    print("\nИтог:")
    printLayout(final, dev, highlight: fe.number)
    print("NTFS на новом месте читается: серийный \(vol.boot.serialString), \(vol.checkDirty().text)")
    let next = final.entries.filter { $0.first > fe.last }.min { $0.first < $1.first }
    let freeAfter = ((next?.first ?? final.lastUsable + 1) - fe.last - 1) * UInt64(dev.sectorSize)
    print("""

    ✅ Перенос завершён. Справа от раздела теперь \(fmtSize(freeAfter)) свободного места.
    Дальше: поставьте диск в ноутбук, загрузите Windows (возможен однократный chkdsk) и
    расширьте том: «Управление дисками» → правый клик по тому → «Расширить том»
    (или diskpart: list volume → select volume N → extend).
    """)
}

// MARK: main

setvbuf(stdout, nil, _IOLBF, 0)
var args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { print(usage); exit(1) }
args.removeFirst()

do {
    let o = try parseOptions(args)
    switch cmd {
    case "info": try cmdInfo(o)
    case "plan": try cmdPlan(o)
    case "move": try cmdMove(o)
    case "status": try cmdStatus(o)
    case "-h", "--help", "help": print(usage)
    default: throw ShiftError("неизвестная команда «\(cmd)»\n\n\(usage)")
    }
} catch is PausedError {
    exit(3)
} catch {
    eprint("Ошибка: \(error)")
    exit(2)
}
