#!/usr/bin/env python3
"""Генерирует тестовый GPT-образ, повторяющий раскладку реального диска:
s1 EFI, дыра, s2 NTFS, s3 NTFS, s4 Recovery, s5 MSR.
NTFS — синтетический, но с корректными структурами, которые читает ntfsshift."""
import argparse, random, struct, uuid, zlib

MiB = 1 << 20
EFI = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
BASIC = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
RECOVERY = "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC"
MSR = "E3C9E316-0B5C-4DB8-817D-F92DF00215AE"


def guid_bytes(s):
    return uuid.UUID(s).bytes_le


def minimal_unsigned(v):
    b = v.to_bytes(8, "little").rstrip(b"\0")
    return b or b"\0"


def minimal_signed(v):
    for n in range(1, 9):
        if -(1 << (8 * n - 1)) <= v < (1 << (8 * n - 1)):
            return v.to_bytes(n, "little", signed=True)
    raise ValueError(v)


def mapping_pairs(runs):
    out, prev = bytearray(), 0
    for lcn, ln in runs:
        lb, db = minimal_unsigned(ln), minimal_signed(lcn - prev)
        out.append(len(db) << 4 | len(lb))
        out += lb + db
        prev = lcn
    out.append(0)
    return out


def resident(t, value):
    vo = 0x18
    ln = (vo + len(value) + 7) // 8 * 8
    a = bytearray(ln)
    struct.pack_into("<IIBBHHH", a, 0, t, ln, 0, 0, vo, 0, 0)
    struct.pack_into("<IH", a, 0x10, len(value), vo)
    a[vo:vo + len(value)] = value
    return a


def nonresident(t, runs, size, cluster, start_vcn=0):
    mp = mapping_pairs(runs)
    ln = (0x40 + len(mp) + 7) // 8 * 8
    a = bytearray(ln)
    nclusters = sum(r[1] for r in runs)
    struct.pack_into("<IIBBHHH", a, 0, t, ln, 1, 0, 0x40, 0, 0)
    struct.pack_into("<QQHH", a, 0x10, start_vcn, start_vcn + nclusters - 1, 0x40, 0)
    struct.pack_into("<QQQ", a, 0x28, nclusters * cluster, size, size)
    a[0x40:0x40 + len(mp)] = mp
    return a


def file_name(parent, name):
    n = name.encode("utf-16-le")
    v = bytearray(0x42 + len(n))
    struct.pack_into("<Q", v, 0, parent | (1 << 48))
    v[0x40] = len(name)
    v[0x41] = 3
    v[0x42:] = n
    return resident(0x30, v)


def record(attrs, rs, base_ref=0, flags=1):
    r = bytearray(rs)
    r[0:4] = b"FILE"
    cnt = rs // 512 + 1
    struct.pack_into("<HH", r, 4, 0x30, cnt)
    struct.pack_into("<HH", r, 0x10, 1, 1)
    first = (0x30 + 2 * cnt + 7) // 8 * 8
    struct.pack_into("<HH", r, 0x14, first, flags)
    off = first
    for a in attrs:
        r[off:off + len(a)] = a
        off += len(a)
    r[off:off + 4] = b"\xff\xff\xff\xff"
    off += 8
    struct.pack_into("<IIQ", r, 0x18, off, rs, base_ref)
    return fixup(r, 0x30, cnt)


def fixup(r, usa_ofs, cnt, usn=7):
    struct.pack_into("<H", r, usa_ofs, usn)
    for i in range(1, cnt):
        p = i * 512 - 2
        r[usa_ofs + 2 * i:usa_ofs + 2 * i + 2] = r[p:p + 2]
        struct.pack_into("<H", r, p, usn)
    return r


def restart_page(clean, lsn):
    p = bytearray(4096)
    p[0:4] = b"RSTR"
    cnt = 4096 // 512 + 1
    struct.pack_into("<HHQIIHhh", p, 4, 0x1E, cnt, 0, 4096, 4096, 0x30, 1, 1)
    ra = 0x30
    in_use, flags = (0xFFFF, 0x0002) if clean else (0x0000, 0x0000)
    struct.pack_into("<QHHHH", p, ra, lsn, 1, 0xFFFF, in_use, flags)
    return fixup(p, 0x1E, cnt)


def build_ntfs(nsectors, ss, start_lba, seed, dirty=False, hiber=False, unclean=False, attrlist=False):
    cluster = 4096
    rs = 1024
    r = random.Random(seed)
    size = nsectors * ss
    vol = bytearray(b"".join(r.randbytes(min(MiB, size - o)) for o in range(0, size, MiB)))

    def put_cluster(lcn, data):
        vol[lcn * cluster:lcn * cluster + len(data)] = data

    # VBR
    b = bytearray(512)
    b[0:3] = b"\xEB\x52\x90"
    b[3:11] = b"NTFS    "
    struct.pack_into("<HB", b, 0x0B, ss, cluster // ss)
    struct.pack_into("<I", b, 0x1C, start_lba)
    struct.pack_into("<QQQ", b, 0x28, nsectors - 1, 16, 8)
    b[0x40] = 0xF6  # 1024-байтные записи
    b[0x44] = 1
    struct.pack_into("<Q", b, 0x48, 0x1234_5678_0000_0000 + seed)
    b[510:512] = b"\x55\xAA"
    boot_sector = bytes(b) + bytes(ss - 512)

    nrec = 64
    mft_runs = [(16, 8), (100, 8)]   # $MFT из двух фрагментов
    recs = {i: bytearray(rs) for i in range(nrec)}
    recs[0] = record([file_name(5, "$MFT"), nonresident(0x80, mft_runs, nrec * rs, cluster)], rs)
    recs[2] = record([file_name(5, "$LogFile"), nonresident(0x80, [(200, 4)], 16384, cluster)], rs)
    vi = bytearray(12)
    vi[8], vi[9] = 3, 1
    struct.pack_into("<H", vi, 10, 1 if dirty else 0)
    recs[3] = record([file_name(5, "$Volume"), resident(0x70, vi)], rs)
    recs[5] = record([file_name(5, ".")], rs, flags=3)
    hdr = (b"HIBR" if hiber else b"\0\0\0\0") + bytes(8188)
    put_cluster(300, hdr)
    data = nonresident(0x80, [(300, 2)], 8192, cluster)
    if attrlist:
        def al(t, ref):
            e = bytearray(0x20)
            struct.pack_into("<IHBBQQH", e, 0, t, 0x20, 0, 0x1A, 0, ref | (1 << 48), 0)
            return e
        recs[40] = record([resident(0x20, al(0x30, 40) + al(0x80, 41)), file_name(5, "hiberfil.sys")], rs)
        recs[41] = record([data], rs, base_ref=40 | (1 << 48))
    else:
        recs[40] = record([file_name(5, "hiberfil.sys"), data], rs)
    recs[42] = record([file_name(5, "pagefile.sys"), nonresident(0x80, [(400, 4)], 16384, cluster)], rs)

    mft = b"".join(bytes(recs[i]) for i in range(nrec))
    put_cluster(16, mft[:32 * rs])
    put_cluster(100, mft[32 * rs:])
    put_cluster(200, restart_page(not unclean, 100) + restart_page(not unclean, 90) + bytes(8192))

    vol[0:ss] = boot_sector
    vol[(nsectors - 1) * ss:nsectors * ss] = boot_sector  # резервный VBR — последний сектор раздела
    return vol


def gpt_image(path, ss, parts, disk_sectors):
    img = bytearray(disk_sectors * ss)
    nent, esz = 128, 128
    ent_sectors = nent * esz // ss
    first_usable = 2 + ent_sectors
    last_usable = disk_sectors - 2 - ent_sectors
    entries = bytearray(nent * esz)
    for slot, (typ, uniq, first, last, name, payload) in enumerate(parts):
        o = slot * esz
        entries[o:o + 16] = guid_bytes(typ)
        entries[o + 16:o + 32] = guid_bytes(uniq)
        struct.pack_into("<QQQ", entries, o + 32, first, last, 0)
        nm = name.encode("utf-16-le")[:72]
        entries[o + 56:o + 56 + len(nm)] = nm
        if payload is not None:
            img[first * ss:first * ss + len(payload)] = payload
    ecrc = zlib.crc32(entries) & 0xFFFFFFFF
    disk_guid = guid_bytes("11111111-2222-3333-4444-555555555555")

    def header(my, alt, ent_lba):
        h = bytearray(ss)
        h[0:8] = b"EFI PART"
        struct.pack_into("<IIII", h, 8, 0x00010000, 92, 0, 0)
        struct.pack_into("<QQQQ", h, 0x18, my, alt, first_usable, last_usable)
        h[0x38:0x48] = disk_guid
        struct.pack_into("<QIII", h, 0x48, ent_lba, nent, esz, ecrc)
        struct.pack_into("<I", h, 0x10, zlib.crc32(h[:92]) & 0xFFFFFFFF)
        return h

    mbr = bytearray(ss)
    mbr[446 + 4] = 0xEE
    struct.pack_into("<II", mbr, 446 + 8, 1, min(disk_sectors - 1, 0xFFFFFFFF))
    mbr[510:512] = b"\x55\xAA"
    img[0:ss] = mbr
    img[ss:2 * ss] = header(1, disk_sectors - 1, 2)
    img[2 * ss:(2 + ent_sectors) * ss] = entries
    b_ent = disk_sectors - 1 - ent_sectors
    img[b_ent * ss:(b_ent + ent_sectors) * ss] = entries
    img[(disk_sectors - 1) * ss:] = header(disk_sectors - 1, 1, b_ent)
    with open(path, "wb") as f:
        f.write(img)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--ss", type=int, default=512)
    ap.add_argument("--gap-mib", type=int, default=40)
    ap.add_argument("--s2-mib", type=int, default=64)
    ap.add_argument("--s3-mib", type=int, default=64)
    ap.add_argument("--dirty", action="store_true")
    ap.add_argument("--hiber", action="store_true")
    ap.add_argument("--unclean", action="store_true")
    ap.add_argument("--attrlist", action="store_true")
    a = ap.parse_args()
    ss = a.ss
    m = MiB // ss
    efi_first, efi_len = 1 * m, 8 * m
    s2_first = efi_first + efi_len + a.gap_mib * m
    s2_len = a.s2_mib * m
    s3_first = s2_first + s2_len
    s3_len = a.s3_mib * m
    s4_first, s4_len = s3_first + s3_len, 4 * m
    s5_first, s5_len = s4_first + s4_len, 1 * m
    disk = s5_first + s5_len + 4 * m
    rnd = random.Random(99)
    flags = dict(dirty=a.dirty, hiber=a.hiber, unclean=a.unclean, attrlist=a.attrlist)
    parts = [
        (EFI, "A0000001-0000-4000-8000-000000000001", efi_first, efi_first + efi_len - 1, "EFI system partition", rnd.randbytes(efi_len * ss)),
        (BASIC, "A0000002-0000-4000-8000-000000000002", s2_first, s2_first + s2_len - 1, "Basic data partition", build_ntfs(s2_len, ss, s2_first, 2, **flags)),
        (BASIC, "A0000003-0000-4000-8000-000000000003", s3_first, s3_first + s3_len - 1, "Basic data partition", build_ntfs(s3_len, ss, s3_first, 3)),
        (RECOVERY, "A0000004-0000-4000-8000-000000000004", s4_first, s4_first + s4_len - 1, "", rnd.randbytes(s4_len * ss)),
        (MSR, "A0000005-0000-4000-8000-000000000005", s5_first, s5_first + s5_len - 1, "Microsoft reserved partition", rnd.randbytes(s5_len * ss)),
    ]
    gpt_image(a.out, ss, parts, disk)


if __name__ == "__main__":
    main()
