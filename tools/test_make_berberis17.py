#!/usr/bin/env python3
"""Offline unit tests for tools/make_berberis17.py using a synthetic ext4 image."""
import os
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import make_berberis17 as mb  # noqa: E402

BLOCK_SIZE = 4096
INODE_SIZE = 256
INODES_COUNT = 64
BLOCKS_COUNT = 256


def make_elf64(e_machine, payload=b''):
    hdr = bytearray(64)
    hdr[0:4] = b'\x7fELF'
    hdr[4] = 2  # ELFCLASS64
    hdr[5] = 1  # ELFDATA2LSB
    hdr[6] = 1  # EV_CURRENT
    struct.pack_into('<H', hdr, 16, 3)  # ET_DYN
    struct.pack_into('<H', hdr, 18, e_machine)
    struct.pack_into('<I', hdr, 20, 1)
    return bytes(hdr) + payload


class MiniExt4Builder:
    """Builds a minimal 4 KiB-block ext4 image with 1 block group and extent-backed files."""

    def __init__(self):
        # Layout:
        #   block 0: boot sector + superblock at offset 1024
        #   block 1: block group descriptor table
        #   block 2: block bitmap
        #   block 3: inode bitmap
        #   blocks 4..7: inode table (64 * 256 = 16384 bytes = 4 blocks)
        #   blocks 8..: data blocks
        self.img = bytearray(BLOCKS_COUNT * BLOCK_SIZE)
        self.next_inode = 12  # inode 2 is root; 1..11 reserved
        self.next_block = 8
        self.dirs = {}  # path -> ino
        self.dir_entries = {}  # ino -> list[(name, child_ino, ftype)]

        self._write_superblock()
        self._write_bgdt()
        self.dirs[''] = 2
        self.dir_entries[2] = [('.', 2, 2), ('..', 2, 2)]

    def _write_superblock(self):
        sb_off = 1024
        struct.pack_into('<I', self.img, sb_off + 0x00, INODES_COUNT)
        struct.pack_into('<I', self.img, sb_off + 0x04, BLOCKS_COUNT)
        struct.pack_into('<I', self.img, sb_off + 0x14, 0)  # s_first_data_block
        struct.pack_into('<I', self.img, sb_off + 0x18, 2)  # s_log_block_size (1024<<2 = 4096)
        struct.pack_into('<I', self.img, sb_off + 0x20, BLOCKS_COUNT)
        struct.pack_into('<I', self.img, sb_off + 0x28, INODES_COUNT)
        struct.pack_into('<H', self.img, sb_off + 0x38, 0xEF53)
        struct.pack_into('<I', self.img, sb_off + 0x4C, 1)  # dynamic rev
        struct.pack_into('<H', self.img, sb_off + 0x58, INODE_SIZE)
        struct.pack_into('<I', self.img, sb_off + 0x60, 0x40)  # EXT4_FEATURE_INCOMPAT_EXTENTS

    def _write_bgdt(self):
        bg_off = BLOCK_SIZE
        struct.pack_into('<I', self.img, bg_off + 0, 2)  # block bitmap
        struct.pack_into('<I', self.img, bg_off + 4, 3)  # inode bitmap
        struct.pack_into('<I', self.img, bg_off + 8, 4)  # inode table

    def _alloc_blocks(self, data):
        nblocks = max(1, (len(data) + BLOCK_SIZE - 1) // BLOCK_SIZE)
        start = self.next_block
        self.next_block += nblocks
        if self.next_block > BLOCKS_COUNT:
            raise RuntimeError('MiniExt4Builder out of space')
        self.img[start * BLOCK_SIZE:start * BLOCK_SIZE + len(data)] = data
        return start, nblocks

    def _write_inode(self, ino, mode, size, phys_block, nblocks):
        off = 4 * BLOCK_SIZE + (ino - 1) * INODE_SIZE
        struct.pack_into('<H', self.img, off + 0x00, mode)
        struct.pack_into('<I', self.img, off + 0x04, size & 0xFFFFFFFF)
        struct.pack_into('<I', self.img, off + 0x20, 0x80000)  # EXT4_EXTENTS_FL
        # Extent header (magic, entries, max, depth) + 1 extent leaf (ee_block, ee_len, ee_start_hi, ee_start_lo)
        ext = struct.pack('<HHHHIIHHI', 0xF30A, 1, 4, 0, 0, 0, nblocks, 0, phys_block)
        self.img[off + 0x28:off + 0x28 + len(ext)] = ext
        if stat.S_ISREG(mode):
            struct.pack_into('<I', self.img, off + 0x6C, size >> 32)

    def mkdir(self, path):
        parts = [p for p in path.strip('/').split('/') if p]
        cur = ''
        for p in parts:
            nxt = f'{cur}/{p}' if cur else p
            if nxt not in self.dirs:
                ino = self.next_inode
                self.next_inode += 1
                parent_ino = self.dirs[cur]
                self.dirs[nxt] = ino
                self.dir_entries[ino] = [('.', ino, 2), ('..', parent_ino, 2)]
                self.dir_entries[parent_ino].append((p, ino, 2))
            cur = nxt
        return self.dirs[cur]

    def add_file(self, path, data):
        parent_path, name = path.strip('/').rsplit('/', 1)
        parent_ino = self.mkdir(parent_path)
        ino = self.next_inode
        self.next_inode += 1
        phys, nblocks = self._alloc_blocks(data)
        self._write_inode(ino, stat.S_IFREG | 0o644, len(data), phys, nblocks)
        self.dir_entries[parent_ino].append((name, ino, 1))
        return ino

    def build(self, out_path):
        for _path, ino in self.dirs.items():
            entries = self.dir_entries[ino]
            buf = bytearray()
            for idx, (name, child_ino, ftype) in enumerate(entries):
                raw_name = name.encode('utf-8')
                rec_len = (8 + len(raw_name) + 3) & ~3
                if idx == len(entries) - 1:
                    rec_len = BLOCK_SIZE - len(buf)
                buf.extend(struct.pack('<IHBB', child_ino, rec_len, len(raw_name), ftype))
                buf.extend(raw_name)
                buf.extend(b'\x00' * (rec_len - 8 - len(raw_name)))
            phys, nblocks = self._alloc_blocks(bytes(buf))
            self._write_inode(ino, stat.S_IFDIR | 0o755, BLOCK_SIZE, phys, nblocks)
        with open(out_path, 'wb') as f:
            f.write(self.img)


def make_sample_tree(include_libc=True, ndk_machine=mb.ELF_X86_64):
    files = {
        'system/lib64/libndk_translation.so': make_elf64(ndk_machine, b'ndk-bridge'),
        'system/lib64/libberberis_exec_region.so': make_elf64(mb.ELF_X86_64, b'exec-region'),
        'system/bin/arm64/app_process64': make_elf64(mb.ELF_AARCH64, b'app-proc'),
        'system/bin/arm64/linker64': make_elf64(mb.ELF_AARCH64, b'linker64'),
        'system/bin/ndk_translation_program_runner_binfmt_misc_arm64': make_elf64(mb.ELF_X86_64, b'runner'),
        'system/etc/berberis/cpuinfo.arm64.txt': (
            b'processor\t: 0\nBogoMIPS\t: 1.00\nCPU part\t: 0x802\n'
        ),
        'system/lib64/arm64/libnative_bridge_vdso.so': make_elf64(mb.ELF_AARCH64, b'vdso'),
    }
    if include_libc:
        files['system/lib64/arm64/libc.so'] = make_elf64(mb.ELF_AARCH64, b'libc')
    return files


def build_image(path, files):
    b = MiniExt4Builder()
    for p, data in files.items():
        b.add_file(p, data)
    b.build(path)


def main():
    with tempfile.TemporaryDirectory(prefix='test-berberis17-') as tmp:
        # 1. Valid image via CLI
        img_ok = os.path.join(tmp, 'system_ok.img')
        out_tar = os.path.join(tmp, 'berberis17.tar.gz')
        files = make_sample_tree()
        build_image(img_ok, files)

        res = subprocess.run(
            [sys.executable, os.path.join(HERE, 'make_berberis17.py'),
             '--input', img_ok, '--output', out_tar],
            check=True, capture_output=True, text=True,
        )
        assert 'Wrote ' in res.stdout and 'SHA-256:' in res.stdout, res.stdout

        expected_modes = {
            'lib64/libndk_translation.so': 0o644,
            'lib64/libberberis_exec_region.so': 0o644,
            'lib64_arm64/libc.so': 0o644,
            'lib64_arm64/libnative_bridge_vdso.so': 0o644,
            'bin_arm64/app_process64': 0o755,
            'bin_arm64/linker64': 0o755,
            'bin/ndk_translation_program_runner_binfmt_misc_arm64': 0o755,
            'etc/cpuinfo.arm64.txt': 0o644,
        }
        expected_bytes = {
            'lib64/libndk_translation.so': files['system/lib64/libndk_translation.so'],
            'lib64/libberberis_exec_region.so': files['system/lib64/libberberis_exec_region.so'],
            'lib64_arm64/libc.so': files['system/lib64/arm64/libc.so'],
            'lib64_arm64/libnative_bridge_vdso.so': files['system/lib64/arm64/libnative_bridge_vdso.so'],
            'bin_arm64/app_process64': files['system/bin/arm64/app_process64'],
            'bin_arm64/linker64': files['system/bin/arm64/linker64'],
            'bin/ndk_translation_program_runner_binfmt_misc_arm64': files[
                'system/bin/ndk_translation_program_runner_binfmt_misc_arm64'
            ],
            'etc/cpuinfo.arm64.txt': files['system/etc/berberis/cpuinfo.arm64.txt'],
        }

        with tarfile.open(out_tar, 'r:gz') as tf:
            assert tf.format == tarfile.USTAR_FORMAT or all(
                'PaxHeader' not in m.name and not m.pax_headers for m in tf.getmembers()
            ), 'Unexpected PAX headers in output tarball'
            members = {m.name: m for m in tf.getmembers()}
            assert set(members) == set(expected_modes), f'Unexpected members: {sorted(members)}'
            for name, mode in expected_modes.items():
                m = members[name]
                assert m.isfile() and not m.issym(), f'{name} is not a regular file'
                assert m.mode == mode, f'{name}: mode {oct(m.mode)} != {oct(mode)}'
                assert m.uid == 0 and m.gid == 0, f'{name}: non-root uid/gid'
                got = tf.extractfile(m).read()
                assert got == expected_bytes[name], f'{name}: content mismatch'

        # 2. Wrong ELF arch rejected
        img_bad_arch = os.path.join(tmp, 'system_bad_arch.img')
        build_image(img_bad_arch, make_sample_tree(ndk_machine=mb.ELF_AARCH64))
        try:
            mb.build_from_ext4(img_bad_arch, os.path.join(tmp, 'bad1.tar.gz'))
            raise AssertionError('Expected ValueError for wrong ELF arch')
        except ValueError as e:
            assert 'unexpected ELF machine' in str(e), str(e)

        # 3. Missing libc.so rejected
        img_no_libc = os.path.join(tmp, 'system_no_libc.img')
        build_image(img_no_libc, make_sample_tree(include_libc=False))
        try:
            mb.build_from_ext4(img_no_libc, os.path.join(tmp, 'bad2.tar.gz'))
            raise AssertionError('Expected ValueError for missing libc.so')
        except ValueError as e:
            assert 'libc.so' in str(e), str(e)

        # 4. --dry-run exits 0 and creates no output file
        dry_out = os.path.join(tmp, 'dry.tar.gz')
        res = subprocess.run(
            [sys.executable, os.path.join(HERE, 'make_berberis17.py'),
             '--dry-run', '--output', dry_out],
            check=True, capture_output=True, text=True,
        )
        assert not os.path.exists(dry_out)
        assert 'dry run: nothing changed' in res.stdout

    print('MAKE_BERBERIS17_TEST_PASS')


if __name__ == '__main__':
    main()
