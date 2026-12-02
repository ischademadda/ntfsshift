import Foundation
import Darwin

// Значения ioctl из <sys/disk.h> (макросы не импортируются в Swift).
private let DKIOCSYNCHRONIZE: UInt = 0x8018_6416        // _IOW('d', 22, dk_synchronize_t)
private let DKIOCSYNCHRONIZECACHE: UInt = 0x2000_6416   // _IO('d', 22), старый вариант
private let DKIOCGETBLOCKSIZE: UInt = 0x4004_6418       // _IOR('d', 24, uint32_t)
private let DKIOCGETBLOCKCOUNT: UInt = 0x4008_6419      // _IOR('d', 25, uint64_t)

/// Буфер, выровненный по странице — нужен для эффективного I/O через /dev/rdiskN.
final class AlignedBuffer {
    let ptr: UnsafeMutableRawPointer
    let size: Int
    init(_ size: Int) {
        self.size = size
        ptr = UnsafeMutableRawPointer.allocate(byteCount: max(size, 1), alignment: 16384)
        memset(ptr, 0, size)
    }
    deinit { ptr.deallocate() }
}

/// Блочное устройство: либо целый физический диск (/dev/rdiskN), либо файл-образ (для тестов).
final class Device {
    let displayName: String
    let openedPath: String
    let bsdWhole: String?        // "disk4" для реального устройства, nil для образа
    let isImage: Bool
    let writable: Bool
    let fd: Int32
    let sectorSize: Int
    let sectorCount: UInt64
    var sizeBytes: UInt64 { sectorCount * UInt64(sectorSize) }

    /// target: "disk4", "/dev/disk4", "/dev/rdisk4" или путь к файлу-образу.
    init(target: String, writable: Bool, imageSectorSize: Int = 512) throws {
        var path = target
        var bsd: String? = nil
        let looksLikeDev = target.hasPrefix("/dev/") || target.range(of: #"^r?disk[0-9]+$"#, options: .regularExpression) != nil
        if looksLikeDev {
            var name = target.hasPrefix("/dev/") ? String(target.dropFirst(5)) : target
            if name.hasPrefix("r") { name.removeFirst() }
            guard name.range(of: #"^disk[0-9]+$"#, options: .regularExpression) != nil else {
                throw ShiftError("ожидался целый диск вида disk4, получено «\(target)»")
            }
            bsd = name
            path = "/dev/r" + name
        }
        var st = stat()
        guard stat(path, &st) == 0 else { throw ShiftError("не найдено: \(path) (\(errnoString()))") }
        let isReg = (st.st_mode & S_IFMT) == S_IFREG
        let isChr = (st.st_mode & S_IFMT) == S_IFCHR
        guard isReg || isChr else { throw ShiftError("\(path): не диск и не файл-образ") }
        if bsd != nil && !isChr { throw ShiftError("\(path): ожидалось символьное устройство") }

        var fdv: Int32
        let base = writable ? O_RDWR : O_RDONLY
        if writable && isChr {
            // Эксклюзивная блокировка; на некоторых устройствах flock не поддерживается — тогда без неё.
            fdv = open(path, base | O_EXLOCK | O_NONBLOCK)
            if fdv < 0 && (errno == ENOTSUP || errno == EOPNOTSUPP) { fdv = open(path, base) }
            if fdv >= 0 { _ = fcntl(fdv, F_SETFL, fcntl(fdv, F_GETFL) & ~O_NONBLOCK) }
        } else {
            fdv = open(path, base)
        }
        if fdv < 0 {
            let e = errno
            var hint = ""
            if e == EACCES || e == EPERM { hint = " — запустите через sudo" }
            if e == EBUSY { hint = " — устройство занято (тома ещё смонтированы?)" }
            if e == EWOULDBLOCK { hint = " — устройство заблокировано другим процессом" }
            throw ShiftError("не удалось открыть \(path): \(errnoString(e))\(hint)")
        }
        fd = fdv
        displayName = target
        openedPath = path
        bsdWhole = bsd
        isImage = isReg
        self.writable = writable

        if isReg {
            sectorSize = imageSectorSize
            sectorCount = UInt64(st.st_size) / UInt64(imageSectorSize)
        } else {
            var bs: UInt32 = 0
            var bc: UInt64 = 0
            let r1 = withUnsafeMutablePointer(to: &bs) { ioctl(fdv, DKIOCGETBLOCKSIZE, UnsafeMutableRawPointer($0)) }
            let r2 = withUnsafeMutablePointer(to: &bc) { ioctl(fdv, DKIOCGETBLOCKCOUNT, UnsafeMutableRawPointer($0)) }
            guard r1 == 0, r2 == 0, bs >= 512, bc > 0 else {
                close(fdv)
                throw ShiftError("не удалось получить геометрию \(path): \(errnoString())")
            }
            sectorSize = Int(bs)
            sectorCount = bc
        }
    }

    deinit { close(fd) }

    func read(into p: UnsafeMutableRawPointer, count: Int, offset: UInt64) throws {
        var done = 0
        while done < count {
            let r = pread(fd, p + done, count - done, off_t(offset + UInt64(done)))
            if r < 0 {
                if errno == EINTR { continue }
                throw ShiftError("ошибка чтения по смещению \(offset + UInt64(done)): \(errnoString())")
            }
            if r == 0 { throw ShiftError("неожиданный конец устройства по смещению \(offset + UInt64(done))") }
            done += r
        }
    }

    func write(from p: UnsafeRawPointer, count: Int, offset: UInt64) throws {
        guard writable else { throw ShiftError("устройство открыто только для чтения") }
        var done = 0
        while done < count {
            let r = pwrite(fd, p + done, count - done, off_t(offset + UInt64(done)))
            if r < 0 {
                if errno == EINTR { continue }
                throw ShiftError("ошибка записи по смещению \(offset + UInt64(done)): \(errnoString())")
            }
            if r == 0 { throw ShiftError("запись вернула 0 байт по смещению \(offset + UInt64(done))") }
            done += r
        }
    }

    /// Чтение произвольного диапазона байт (внутри выравнивается по секторам).
    func readBytes(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
        if count == 0 { return [] }
        let ss = UInt64(sectorSize)
        let start = offset / ss * ss
        let end = (offset + UInt64(count) + ss - 1) / ss * ss
        let n = Int(end - start)
        let buf = AlignedBuffer(n)
        try read(into: buf.ptr, count: n, offset: start)
        let skip = Int(offset - start)
        let raw = UnsafeRawBufferPointer(start: buf.ptr + skip, count: count)
        return Array(raw)
    }

    func readSectors(_ lba: UInt64, _ count: Int) throws -> [UInt8] {
        try readBytes(lba * UInt64(sectorSize), count * sectorSize)
    }

    /// Запись целых секторов.
    func writeSectors(_ lba: UInt64, _ data: [UInt8]) throws {
        precondition(data.count % sectorSize == 0, "запись не кратна сектору")
        let buf = AlignedBuffer(data.count)
        data.withUnsafeBytes { src in buf.ptr.copyMemory(from: src.baseAddress!, byteCount: data.count) }
        try write(from: buf.ptr, count: data.count, offset: lba * UInt64(sectorSize))
    }

    /// Сброс кэша записи накопителя (данные должны физически лечь на диск до контрольной точки).
    func sync() throws {
        if isImage {
            if fcntl(fd, F_FULLFSYNC) != 0 && fsync(fd) != 0 {
                throw ShiftError("fsync образа: \(errnoString())")
            }
            return
        }
        var req = [UInt8](repeating: 0, count: 24)  // dk_synchronize_t{offset=0,length=0,options=0} — весь диск
        var r = req.withUnsafeMutableBytes { ioctl(fd, DKIOCSYNCHRONIZE, $0.baseAddress!) }
        if r != 0 { r = ioctl(fd, DKIOCSYNCHRONIZECACHE) }
        if r != 0 { throw ShiftError("не удалось сбросить кэш накопителя: \(errnoString())") }
    }
}
