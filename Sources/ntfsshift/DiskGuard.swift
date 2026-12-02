import Foundation
import DiskArbitration
import IOKit.pwr_mgt

/// Префикс BSD-имени, монтирование которого запрещено, пока идёт операция.
private var blockedWhole: String = ""

/// Работа с DiskArbitration: описание дисков, размонтирование, запрет автомонтирования, eject.
final class DiskGuard {
    let session: DASession
    private let queue = DispatchQueue(label: "ntfsshift.diskarbitration")
    private var sleepAssertion: IOPMAssertionID = 0

    init() throws {
        guard let s = DASessionCreate(kCFAllocatorDefault) else { throw ShiftError("DiskArbitration недоступен") }
        session = s
        DASessionSetDispatchQueue(s, queue)
    }

    func describe(_ bsd: String) -> [String: Any]? {
        guard let d = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd) else { return nil }
        return DADiskCopyDescription(d) as? [String: Any]
    }

    func isInternal(_ bsd: String) -> Bool? {
        describe(bsd)?[kDADiskDescriptionDeviceInternalKey as String] as? Bool
    }

    func model(_ bsd: String) -> String {
        let d = describe(bsd)
        let vendor = (d?[kDADiskDescriptionDeviceVendorKey as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let model = (d?[kDADiskDescriptionDeviceModelKey as String] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let proto = d?[kDADiskDescriptionDeviceProtocolKey as String] as? String ?? ""
        return [vendor, model, proto.isEmpty ? "" : "(\(proto))"].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// GUID раздела, как его видит macOS (для сверки с записью GPT).
    func partitionUUID(_ bsd: String) -> String? {
        guard let v = describe(bsd)?[kDADiskDescriptionMediaUUIDKey as String] else { return nil }
        let u = v as CFTypeRef
        guard CFGetTypeID(u) == CFUUIDGetTypeID() else { return nil }
        return (CFUUIDCreateString(kCFAllocatorDefault, (u as! CFUUID)) as String).uppercased()
    }

    func mountPoint(_ bsd: String) -> String? {
        (describe(bsd)?[kDADiskDescriptionVolumePathKey as String] as? URL)?.path
    }

    /// Запрещает macOS монтировать любые разделы этого диска до завершения процесса.
    func blockMounts(whole: String) {
        blockedWhole = whole
        DARegisterDiskMountApprovalCallback(session, nil, { disk, _ in
            guard let c = DADiskGetBSDName(disk) else { return nil }
            let name = String(cString: c)
            guard !blockedWhole.isEmpty, name == blockedWhole || name.hasPrefix(blockedWhole + "s") else { return nil }
            let d = DADissenterCreate(kCFAllocatorDefault, DAReturn(truncatingIfNeeded: kDAReturnBusy),
                                      "ntfsshift: идёт перенос раздела" as CFString)
            return Unmanaged.passRetained(d)
        }, nil)
    }

    @discardableResult
    static func diskutil(_ args: [String]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func unmountAll(whole: String, partitions: [Int]) throws {
        let (st, out) = DiskGuard.diskutil(["unmountDisk", "/dev/\(whole)"])
        if st != 0 {
            throw ShiftError("не удалось размонтировать \(whole): \(out)\nЗакройте программы, использующие тома, или выполните: diskutil unmountDisk force \(whole)")
        }
        for n in partitions {
            if let mp = mountPoint("\(whole)s\(n)") { throw ShiftError("\(whole)s\(n) всё ещё смонтирован в \(mp)") }
        }
    }

    static func eject(whole: String) {
        let (st, out) = diskutil(["eject", "/dev/\(whole)"])
        if st == 0 { print("Диск \(whole) извлечён. Переподключите его, чтобы macOS перечитала таблицу разделов.") }
        else { print("⚠︎ Не удалось извлечь \(whole): \(out). Извлеките и переподключите диск вручную.") }
    }

    func preventSleep() {
        _ = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "ntfsshift: перенос раздела" as CFString, &sleepAssertion)
    }

    func allowSleep() {
        if sleepAssertion != 0 { IOPMAssertionRelease(sleepAssertion); sleepAssertion = 0 }
    }
}
