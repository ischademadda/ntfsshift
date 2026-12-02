#!/usr/bin/env python3
"""Независимая проверка результата: verify.py before.img after.img SS SLOT[,SLOT...]
Каждый перечисленный раздел (номер sN) должен быть сдвинут вплотную к предыдущему с
выравниванием 1 MiB, данные — побайтно совпадать (кроме поля hidden sectors), GPT —
корректна в обеих копиях, GUID/типы/имена/остальные разделы — не тронуты."""
import struct, sys, zlib


def gpt(img, ss):
    h = img[ss:2 * ss]
    assert h[:8] == b"EFI PART", "нет GPT"
    hs = struct.unpack_from("<I", h, 12)[0]
    t = bytearray(h[:hs]); t[16:20] = b"\0\0\0\0"
    assert zlib.crc32(t) & 0xFFFFFFFF == struct.unpack_from("<I", h, 16)[0], "CRC основного заголовка"
    alt, = struct.unpack_from("<Q", h, 0x20)
    ent_lba, n, esz, ecrc = struct.unpack_from("<QIII", h, 0x48)
    ents = img[ent_lba * ss:ent_lba * ss + n * esz]
    assert zlib.crc32(ents) & 0xFFFFFFFF == ecrc, "CRC основных записей"
    bh = img[alt * ss:(alt + 1) * ss]
    t = bytearray(bh[:hs]); t[16:20] = b"\0\0\0\0"
    assert zlib.crc32(t) & 0xFFFFFFFF == struct.unpack_from("<I", bh, 16)[0], "CRC резервного заголовка"
    b_ent, = struct.unpack_from("<Q", bh, 0x48)
    assert img[b_ent * ss:b_ent * ss + n * esz] == ents, "резервные записи отличаются"
    assert struct.unpack_from("<I", bh, 0x58)[0] == ecrc
    parts = {}
    for i in range(n):
        e = ents[i * esz:(i + 1) * esz]
        if e[:16] == bytes(16):
            continue
        first, last = struct.unpack_from("<QQ", e, 32)
        parts[i + 1] = dict(raw=e, first=first, last=last)
    return parts


def main():
    before = open(sys.argv[1], "rb").read()
    after = open(sys.argv[2], "rb").read()
    ss = int(sys.argv[3])
    moved = [int(x) for x in sys.argv[4].split(",")]
    align = (1 << 20) // ss
    pb, pa = gpt(before, ss), gpt(after, ss)
    assert pb.keys() == pa.keys()
    order = sorted(pb, key=lambda k: pb[k]["first"])
    prev_end = None
    for k in order:
        b, a = pb[k], pa[k]
        assert b["last"] - b["first"] == a["last"] - a["first"], f"s{k}: размер изменился"
        assert b["raw"][:32] == a["raw"][:32] and b["raw"][48:] == a["raw"][48:], f"s{k}: GUID/тип/атрибуты/имя изменились"
        if k in moved:
            exp = (prev_end + 1 + align - 1) // align * align
            assert a["first"] == exp, f"s{k}: начало {a['first']}, ожидалось {exp}"
            n = (b["last"] - b["first"] + 1) * ss
            src = bytearray(before[b["first"] * ss:b["first"] * ss + n])
            dst = after[a["first"] * ss:a["first"] * ss + n]
            for off in (0, n - ss):          # основной и резервный VBR
                if src[off + 3:off + 11] == b"NTFS    ":
                    struct.pack_into("<I", src, off + 0x1C, a["first"])
            if bytes(src) != dst:
                diff = next(i for i in range(n) if src[i] != dst[i])
                raise AssertionError(f"s{k}: данные отличаются, первое отличие на байте {diff}")
            print(f"  s{k}: {b['first']} -> {a['first']}, {n >> 20} MiB совпадают, hidden sectors = {a['first']}")
        else:
            assert a["first"] == b["first"], f"s{k} сдвинут, хотя не должен"
            n = (b["last"] - b["first"] + 1) * ss
            o = b["first"] * ss
            assert before[o:o + n] == after[o:o + n], f"s{k}: содержимое неперемещаемого раздела изменилось"
        prev_end = a["last"]
    print("  GPT: обе копии корректны, CRC сходятся, GUID сохранены ✓")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as e:
        print("  ПРОВАЛ:", e)
        sys.exit(1)
