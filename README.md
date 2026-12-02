# ntfsshift

macOS CLI that **moves an NTFS partition to the left** on a GPT disk, flush against the previous partition.

Why: Windows can only extend a volume into free space on its **right**. If the free space is on the left (e.g. after deleting a Linux partition), you normally need a commercial partition tool. macOS can't write NTFS, so this tool doesn't touch the filesystem contents at all.

[Русская версия](README.ru.md)

## How it works

NTFS addresses are volume-relative, so moving the whole partition only needs:

1. Byte-copy of the partition to the new place (ascending order, overlap-safe).
2. Update *hidden sectors* (offset 0x1C) in the primary and backup NTFS boot sector.
3. Update `StartingLBA`/`EndingLBA` of that entry in **both** GPT copies, CRC32 recomputed. Partition GUID, type, attributes and name are preserved (so BCD / `MountedDevices` keep working).

The volume size doesn't change; the freed space ends up on the right and you extend the volume in Windows.

## Safety

- Raw `/dev/rdiskN`, exclusive lock, volumes unmounted, DiskArbitration blocks re-mounting during the move.
- Refuses: dirty bit, unclean `$LogFile`, hibernation / Fast Startup (`hiberfil.sys`), BitLocker, broken or inconsistent GPT, internal disks (without `--allow-internal`).
- Crash-safe: checkpoint at least every 1 GiB (disk cache flush + atomic state file). Re-run the same command to resume.
- Every block is read back and compared (`--no-verify` to skip).
- GPT and `$Boot` are backed up to `./ntfsshift-backup-<GUID>/` first.
- 1 MiB alignment.

**It writes to raw disks. Back up anything important first. No warranty.**

## Build & use

Requires macOS 13+, Swift 5.9+.

```bash
swift build -c release
sudo .build/release/ntfsshift info disk4          # read-only checks
sudo .build/release/ntfsshift plan disk4s2        # read-only, shows result
sudo .build/release/ntfsshift move disk4s2        # asks to type the partition name
```

Typical flow to extend `C:` that sits after `D:` with free space at the very beginning of the disk: move `disk4s2`, replug the disk, move `disk4s3`, then in Windows *Disk Management → Extend Volume*.

Before: disable Fast Startup (`powercfg /h off`) and fully shut Windows down (`shutdown /s /t 0`). Keep the Mac on power. After: Windows may run chkdsk once.

If interrupted, run the same `move` again from the same directory; `ntfsshift status` shows the state.

## Tests

```bash
tests/run_tests.sh
```

30 integration tests on synthetic GPT/NTFS images (moves, 4K sectors, crashes at different moments + resume, refusals), verified by an independent Python script. Real disks are never touched.

Tested in real use: 512 GB USB-C SSD, two ~200 GB partitions moved by 102.4 GB, Windows booted and extended C: afterwards.

## License

MIT
